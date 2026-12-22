#!/usr/bin/env python3
"""
Zero-dependency Mac bridge server for AGBrowser.
Receives DOM snapshots from the iOS app on POST /step,
queries a local AI CLI, and returns a single-line JSON action.

Backends (select with AG_BRIDGE_BACKEND=agy|claude|codex|opencode|commandcode|cmd|auto):
  agy          Antigravity CLI (`antigravity` / `agy`)        -- default when installed
  claude       Claude Code (`claude -p`)
  codex        OpenAI Codex CLI (`codex exec`)
  opencode     OpenCode (`opencode run`)
  commandcode  Command Code CLI (`cmd -p`, alias: cmd)
  auto         first installed of agy -> claude -> codex -> opencode -> cmd (the default)
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import shutil
import subprocess
import sys
from typing import Any, Dict, List, Optional, Tuple

HOST = os.environ.get("AG_BRIDGE_HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT", os.environ.get("AG_BRIDGE_PORT", "8765")))
BRIDGE_TOKEN = os.environ.get("AG_BRIDGE_TOKEN", "").strip()
CLI_TIMEOUT_SECONDS = 45

# --- Backend selection -------------------------------------------------------

BACKEND_ALIASES = {
    "": "auto",
    "auto": "auto",
    "agy": "agy",
    "antigravity": "agy",
    "claude": "claude",
    "claude-code": "claude",
    "codex": "codex",
    "opencode": "opencode",
    "commandcode": "cmd",
    "command-code": "cmd",
    "cmd": "cmd",
}
AUTO_BACKEND_ORDER = ("agy", "claude", "codex", "opencode", "cmd")
BACKEND_BINARIES: Dict[str, Tuple[str, ...]] = {
    "agy": ("antigravity", "agy"),
    "claude": ("claude",),
    "codex": ("codex",),
    "opencode": ("opencode",),
    "cmd": ("cmd",),
}
BACKEND_LABELS = {
    "agy": "Antigravity CLI",
    "claude": "Claude Code CLI",
    "codex": "Codex CLI",
    "opencode": "OpenCode CLI",
    "cmd": "Command Code CLI",
}

# Model used for /translate per backend (None = the CLI's own default).
TRANSLATE_MODELS: Dict[str, Optional[str]] = {
    "agy": "gemini-4-hydrogen-low",
    "claude": "haiku",
    "codex": None,
    "opencode": None,
    "cmd": None,
}

# Model IDs are passed to the CLI as a separate argv entry (never through a shell),
# but must still not look like a flag. Allow only plain identifiers such as
# "sonnet", "gpt-5.4", "claude-opus-5-5-medium" or "anthropic/claude-sonnet-5-5".
MODEL_ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/@-]{0,127}$")

DEFAULT_MODELS = [
    {"id": "auto", "name": "Auto (Default)"},
    {"id": "gemini-4-hydrogen-medium", "name": "Gemini 4 Hydrogen (Medium)"},
    {"id": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)"},
    {"id": "gemini-4-neon-medium", "name": "Gemini 4 Neon (Medium)"},
    {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
    {"id": "gemini-4-carbon-medium", "name": "Gemini 4 Carbon (Medium)"},
    {"id": "claude-sonnet-5-5-medium", "name": "Claude Sonnet 5.5 (Medium)"},
    {"id": "claude-opus-5-5-medium", "name": "Claude Opus 5.5 (Medium)"},
]


SYSTEM_PROMPT = """You are an intelligent browser assistant (like Gemini in Chrome) controlling a mobile WKWebView.
You can either take browser actions to complete a task OR answer questions / summarize the current page in detail.

Respond with ONLY a single-line raw JSON object (no markdown, no code fences, no explanation outside JSON) matching ONE of these exact schemas:
1. {"action": "click", "id": <int>, "reasoning": "<brief explanation>"}
2. {"action": "type", "id": <int>, "text": "<string>", "submit": <true|false>, "reasoning": "<brief explanation>"}
3. {"action": "scroll", "direction": "down" | "up", "reasoning": "<brief explanation>"}
4. {"action": "wait", "ms": <int>, "reasoning": "<brief explanation>"}
5. {"action": "done", "message": "<detailed answer, summary, or completion report>", "reasoning": "<brief explanation>"}

Rules:
- Only use element `id` integers that appear in the provided `elements` list.
- Prefer `type` with `submit: true` when filling a search box or single-field form.
- Use `scroll` if the target element or needed information is likely below or above the current viewport.
- Use `wait` (e.g. 1500 ms) if the page appears to still be loading.
- If the user asks a question, wants a summary, or wants information extracted from the visible page, return `done` with a clear, detailed, well-structured `message`.
- Always include a concise `reasoning` string explaining what you observed and why you chose this step.
"""


CURATED_MODELS: Dict[str, List[Dict[str, str]]] = {
    "claude": [
        {"id": "auto", "name": "Auto (Claude Code Default)"},
        {"id": "sonnet", "name": "Claude Sonnet (Latest)"},
        {"id": "opus", "name": "Claude Opus (Latest)"},
        {"id": "haiku", "name": "Claude Haiku (Latest)"},
    ],
    "codex": [
        {"id": "auto", "name": "Auto (Codex Default)"},
        {"id": "gpt-5.3-codex", "name": "GPT-5.3 Codex"},
        {"id": "gpt-5.4", "name": "GPT-5.4"},
        {"id": "o3", "name": "o3"},
    ],
    "opencode": [
        {"id": "auto", "name": "Auto (OpenCode Default)"},
    ],
    "cmd": [
        {"id": "auto", "name": "Auto (Command Code Default)"},
    ],
}


def _find_backend_bin(backend: str) -> Optional[str]:
    for name in BACKEND_BINARIES.get(backend, ()):
        path = shutil.which(name)
        if path:
            return path
    return None


def resolve_backend() -> str:
    """Return the active backend: agy, claude, codex, opencode or cmd."""
    requested = os.environ.get("AG_BRIDGE_BACKEND", "auto").strip().lower()
    backend = BACKEND_ALIASES.get(requested)
    if backend is None:
        sys.stderr.write(f"[ag_bridge] Unknown AG_BRIDGE_BACKEND={requested!r}; falling back to auto.\n")
        backend = "auto"
    if backend != "auto":
        return backend
    for candidate in AUTO_BACKEND_ORDER:
        if _find_backend_bin(candidate):
            return candidate
    return "agy"


def resolve_cli_bin(backend: Optional[str] = None) -> str:
    backend = backend or resolve_backend()
    found = _find_backend_bin(backend)
    if found:
        return found
    # Not on PATH: return the canonical name so subprocess raises FileNotFoundError.
    return BACKEND_BINARIES.get(backend, ("antigravity",))[0]


def normalize_model(raw: Any) -> Tuple[Optional[str], bool]:
    """Return (model_or_None, is_valid). Empty / "auto" means the CLI default."""
    model = str(raw or "").strip()
    if not model or model.lower() == "auto":
        return None, True
    if not MODEL_ID_PATTERN.match(model):
        return None, False
    return model, True


def build_backend_command(
    backend: str, cli_bin: str, prompt: str, model: Optional[str]
) -> Tuple[List[str], Optional[str]]:
    """Build argv (no shell) and optional stdin text for one prompt on the given backend."""
    if backend == "claude":
        # Prompt goes over stdin, so it is never parsed as arguments.
        cmd = [cli_bin, "-p", "--output-format", "text"]
        if model:
            cmd.extend(["--model", model])
        return cmd, prompt
    if backend == "codex":
        # "-" tells `codex exec` to read the prompt from stdin.
        cmd = [cli_bin, "exec", "--skip-git-repo-check"]
        if model:
            cmd.extend(["-m", model])
        cmd.append("-")
        return cmd, prompt
    if backend == "opencode":
        cmd = [cli_bin, "run"]
        if model:
            cmd.extend(["-m", model])
        cmd.append(prompt)
        # Empty stdin so `opencode run` never blocks waiting for piped input.
        return cmd, ""
    if backend == "cmd":
        # Command Code headless mode; the prompt goes over stdin, so it is never parsed as arguments.
        cmd = [cli_bin, "-p"]
        if model:
            cmd.extend(["--model", model])
        return cmd, prompt
    # agy / antigravity: existing behavior.
    cmd = [cli_bin]
    if model:
        cmd.extend(["--model", model])
    cmd.extend(["-p", prompt])
    return cmd, None


def run_backend(prompt: str, model: Optional[str], backend: Optional[str] = None) -> subprocess.CompletedProcess:
    """Run a prompt through the active backend. Raises FileNotFoundError / TimeoutExpired."""
    backend = backend or resolve_backend()
    cmd, stdin_text = build_backend_command(backend, resolve_cli_bin(backend), prompt, model)
    return subprocess.run(
        cmd,
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=CLI_TIMEOUT_SECONDS,
    )


def _fetch_opencode_models(cli_bin: str) -> List[Dict[str, str]]:
    models = list(CURATED_MODELS["opencode"])
    try:
        res = subprocess.run([cli_bin, "models"], capture_output=True, text=True, timeout=10, input="")
        if res.returncode == 0:
            seen = set()
            for line in res.stdout.splitlines():
                mid = line.strip()
                if "/" in mid and MODEL_ID_PATTERN.match(mid) and mid not in seen:
                    seen.add(mid)
                    models.append({"id": mid, "name": mid})
                if len(models) > 60:
                    break
    except Exception:
        pass
    return models


def fetch_models() -> List[Dict[str, str]]:
    backend = resolve_backend()
    if backend == "opencode":
        return _fetch_opencode_models(resolve_cli_bin(backend))
    if backend in CURATED_MODELS:
        return list(CURATED_MODELS[backend])

    cli_bin = resolve_cli_bin(backend)
    try:
        res = subprocess.run([cli_bin, "models"], capture_output=True, text=True, timeout=10)
        if res.returncode == 0:
            models: List[Dict[str, str]] = [{"id": "auto", "name": "Auto (Default)"}]
            for line in res.stdout.splitlines():
                line = line.strip()
                if "\t" in line:
                    mid, mname = line.split("\t", 1)
                    models.append({"id": mid.strip(), "name": mname.strip()})
            if len(models) > 1:
                return models
    except Exception:
        pass
    return DEFAULT_MODELS


def fetch_usage() -> Dict[str, Any]:
    backend = resolve_backend()
    if backend != "agy":
        # Quota reporting is only available from the Antigravity CLI.
        return {"backend": backend, "supported": False, "quotas": [], "ok": True}

    cli_bin = resolve_cli_bin(backend)
    try:
        res = subprocess.run([cli_bin, "usage"], capture_output=True, text=True, timeout=15)
        raw = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", (res.stdout or "") + "\n" + (res.stderr or ""))
        quotas: List[Dict[str, Any]] = []
        pattern = re.compile(
            r"(Gemini Models|Claude and GPT models)\s+(Weekly Limit Remaining|Five Hour Limit Remaining)\s+(\d+)%\s+(.+)$"
        )
        for line in re.split(r"[\r\n]+", raw):
            cleaned = line.strip()
            m = pattern.search(cleaned)
            if m:
                quotas.append({
                    "group": m.group(1).strip(),
                    "window": m.group(2).strip(),
                    "remaining": int(m.group(3)),
                    "resets_at": m.group(4).strip(),
                })
        return {"backend": backend, "supported": True, "quotas": quotas, "ok": res.returncode == 0}
    except Exception as exc:
        return {"backend": backend, "supported": True, "quotas": [], "ok": False, "error": str(exc)}


def build_prompt(payload: Dict[str, Any]) -> str:
    goal = str(payload.get("goal", "")).strip()
    conversation = str(payload.get("conversation", "")).strip()
    url = str(payload.get("url", "")).strip()
    title = str(payload.get("title", "")).strip()
    text = str(payload.get("text", ""))[:4000]
    elements = payload.get("elements", [])
    step = payload.get("step", 1)
    history = payload.get("history", [])

    elements_json = json.dumps(elements, ensure_ascii=False)
    history_block = ""
    if isinstance(history, list) and history:
        history_lines = "\n".join(f"- {item}" for item in history[-6:])
        history_block = f"Previous Steps:\n{history_lines}\n\n"

    conversation_block = f"Earlier conversation (context only):\n{conversation}\n\n" if conversation else ""
    return (
        f"{SYSTEM_PROMPT}\n"
        f"{conversation_block}"
        f"--- CURRENT STATE (Step {step}) ---\n"
        f"Goal: {goal}\n"
        f"URL: {url}\n"
        f"Title: {title}\n"
        f"{history_block}"
        f"Visible Text:\n{text}\n\n"
        f"Interactive Elements:\n{elements_json}\n\n"
        f"Next action JSON:"
    )


def extract_json_object(raw_output: str) -> Optional[Dict[str, Any]]:
    """Extract the first valid JSON object from CLI stdout."""
    cleaned = raw_output.strip()

    fence_match = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", cleaned, re.DOTALL)
    if fence_match:
        cleaned = fence_match.group(1).strip()

    try:
        parsed = json.loads(cleaned)
        if isinstance(parsed, dict) and "action" in parsed:
            return parsed
    except json.JSONDecodeError:
        pass

    decoder = json.JSONDecoder()
    for idx, ch in enumerate(cleaned):
        if ch == "{":
            try:
                obj, _ = decoder.raw_decode(cleaned[idx:])
                if isinstance(obj, dict) and "action" in obj:
                    return obj
            except json.JSONDecodeError:
                continue
    return None


def extract_json_array(raw_output: str) -> Optional[List[str]]:
    """Extract the first valid JSON array of strings from CLI stdout."""
    cleaned = raw_output.strip()

    fence_match = re.search(r"```(?:json)?\s*(\[.*?\])\s*```", cleaned, re.DOTALL)
    if fence_match:
        cleaned = fence_match.group(1).strip()

    try:
        parsed = json.loads(cleaned)
        if isinstance(parsed, list):
            return [str(x) for x in parsed]
    except json.JSONDecodeError:
        pass

    decoder = json.JSONDecoder()
    for idx, ch in enumerate(cleaned):
        if ch == "[":
            try:
                arr, _ = decoder.raw_decode(cleaned[idx:])
                if isinstance(arr, list):
                    return [str(x) for x in arr]
            except json.JSONDecodeError:
                continue
    return None


class BridgeHandler(BaseHTTPRequestHandler):
    server_version = "AGBridge/1.1"

    def _send_cors_headers(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization, X-AG-Token")

    def _is_authorized(self) -> bool:
        if not BRIDGE_TOKEN:
            return True
        header_token = (self.headers.get("X-AG-Token") or "").strip()
        auth_header = (self.headers.get("Authorization") or "").strip()
        bearer_token = auth_header[7:].strip() if auth_header.lower().startswith("bearer ") else ""
        return header_token == BRIDGE_TOKEN or bearer_token == BRIDGE_TOKEN

    def _send_json(self, status_code: int, body: Any) -> None:
        encoded = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self._send_cors_headers()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def do_OPTIONS(self) -> None:
        self.send_response(204)
        self._send_cors_headers()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self) -> None:
        path = self.path.rstrip("/")
        if path in ("", "/health"):
            self._send_json(200, {"status": "ok", "service": "ag_bridge", "backend": resolve_backend(), "auth_required": bool(BRIDGE_TOKEN)})
            return
        if not self._is_authorized():
            self._send_json(401, {"error": "Unauthorized: invalid or missing bridge token"})
            return
        if path == "/models":
            self._send_json(200, {"models": fetch_models()})
            return
        if path == "/usage":
            self._send_json(200, fetch_usage())
            return
        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if not self._is_authorized():
            self._send_json(401, {"error": "Unauthorized: invalid or missing bridge token", "action": "done", "message": "Unauthorized: check your Cloud Server Token in Browser Settings."})
            return
        path = self.path.rstrip("/")
        if path == "/translate":
            self._handle_translate()
            return
        if path != "/step":
            self._send_json(404, {"error": "Not found"})
            return

        content_length = int(self.headers.get("Content-Length", "0"))
        if content_length <= 0:
            self._send_json(400, {"error": "Empty request body"})
            return

        try:
            raw_body = self.rfile.read(content_length).decode("utf-8")
            payload = json.loads(raw_body)
            if not isinstance(payload, dict):
                raise ValueError("Payload must be a JSON object")
        except Exception as exc:
            self._send_json(400, {"error": f"Invalid JSON payload: {exc}"})
            return

        if not str(payload.get("goal", "")).strip():
            self._send_json(400, {"error": "Missing 'goal' field"})
            return

        model, model_ok = normalize_model(payload.get("model"))
        if not model_ok:
            self._send_json(400, {"error": "Invalid model name", "action": "done", "message": "Error: invalid model name."})
            return

        prompt = build_prompt(payload)
        backend = resolve_backend()
        label = BACKEND_LABELS.get(backend, "CLI")

        try:
            result = run_backend(prompt, model, backend)
        except FileNotFoundError:
            bins = " / ".join(f"'{b}'" for b in BACKEND_BINARIES.get(backend, ()))
            self._send_json(
                500,
                {
                    "action": "done",
                    "message": f"Error: {label} ({bins}) not found in PATH on the bridge host.",
                },
            )
            return
        except subprocess.TimeoutExpired:
            self._send_json(
                504,
                {
                    "action": "done",
                    "message": f"{label} timed out after {CLI_TIMEOUT_SECONDS}s.",
                },
            )
            return
        except Exception as exc:
            self._send_json(500, {"error": f"Subprocess failed: {exc}"})
            return

        if result.returncode != 0:
            err_msg = (result.stderr or result.stdout or "Unknown CLI error").strip()
            self._send_json(
                502,
                {
                    "action": "done",
                    "message": f"{label} error (exit {result.returncode}): {err_msg[:300]}",
                },
            )
            return

        action_obj = extract_json_object(result.stdout)
        if not action_obj:
            snippet = result.stdout.strip()[:250]
            self._send_json(
                502,
                {
                    "action": "done",
                    "message": f"Could not parse JSON action from CLI output: {snippet}",
                },
            )
            return

        self._send_json(200, action_obj)

    def _handle_translate(self) -> None:
        content_length = int(self.headers.get("Content-Length", "0"))
        if content_length <= 0:
            self._send_json(400, {"error": "Empty request body"})
            return

        try:
            raw_body = self.rfile.read(content_length).decode("utf-8")
            payload = json.loads(raw_body)
            target_lang = str(payload.get("target_language", "English")).strip()
            texts = payload.get("texts", [])
            if not isinstance(texts, list) or not texts:
                self._send_json(400, {"error": "Missing 'texts' array"})
                return
        except Exception as exc:
            self._send_json(400, {"error": f"Invalid JSON payload: {exc}"})
            return

        texts_json = json.dumps([str(t) for t in texts[:150]], ensure_ascii=False)
        prompt = (
            f"Translate each string in the following JSON array into {target_lang}. "
            f"Preserve numbers, proper nouns, and formatting. "
            f"Respond with ONLY a raw JSON array of translated strings in the exact same order and length "
            f"(no markdown, no code fences, no explanation):\n{texts_json}"
        )

        backend = resolve_backend()
        try:
            result = run_backend(prompt, TRANSLATE_MODELS.get(backend), backend)
        except FileNotFoundError:
            self._send_json(500, {"error": f"{BACKEND_LABELS.get(backend, 'CLI')} not found in PATH"})
            return
        except subprocess.TimeoutExpired:
            self._send_json(504, {"error": f"Translation timed out after {CLI_TIMEOUT_SECONDS}s"})
            return
        except Exception as exc:
            self._send_json(500, {"error": f"Translation CLI failed: {exc}"})
            return

        if result.returncode != 0:
            err_msg = (result.stderr or result.stdout or "Unknown CLI error").strip()
            self._send_json(502, {"error": f"CLI error: {err_msg[:250]}"})
            return

        translations = extract_json_array(result.stdout)
        if not translations:
            self._send_json(502, {"error": "Could not parse translation JSON array"})
            return

        self._send_json(200, {"translations": translations})

    def log_message(self, format: str, *args: Any) -> None:
        sys.stderr.write(f"[ag_bridge] {self.address_string()} - {format % args}\n")


def main() -> None:
    server = ThreadingHTTPServer((HOST, PORT), BridgeHandler)
    backend = resolve_backend()
    print(
        f"AGBridge listening on http://{HOST}:{PORT} (POST /step, GET /models, GET /health) "
        f"using backend '{backend}' ({resolve_cli_bin(backend)})"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down AGBridge...")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
