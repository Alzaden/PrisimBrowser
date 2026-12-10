// Cloudflare Worker relay for Prisim diagnostics -> Discord #diagnostics-drop.
//
// Routes:
//   GET  /update  -> { latestVersion, title, message, downloadURL } for the in-app update ping
//                    (vars: UPDATE_LATEST_VERSION, UPDATE_TITLE, UPDATE_MESSAGE, UPDATE_DOWNLOAD_URL).
//   POST /        -> application/json: { type: "diagnostics_status" | "update_action", ... } status pings
//                    multipart/form-data: `file` (.txt "Prisim Diagnostics Report") + optional `note`
//                    (website submissions and the app's opt-in 24-hour auto-reports).
//
// Native iOS requests carry no Origin header and are accepted; browser requests must come from ALLOWED_ORIGINS.
//
// Deploy:
//   cd scripts/diagnostics-worker
//   npx wrangler login
//   npx wrangler secret put DISCORD_WEBHOOK_URL
//   npx wrangler deploy

const ALLOWED_ORIGINS = new Set([
  "https://alzaden.github.io",
  "http://localhost:8000",
  "http://127.0.0.1:8000",
]);

const MAX_REPORT_BYTES = 512 * 1024;
const MAX_JSON_BYTES = 4 * 1024;

const STATUS_LABELS = { accepted: "Accepted", declined: "Declined" };
const UPDATE_ACTION_LABELS = {
  update_now: "Update Now",
  remind_later: "Remind Me Later",
  dont_show_again: "Don't Show Again",
};

function corsHeaders(origin) {
  const allowOrigin = ALLOWED_ORIGINS.has(origin) ? origin : "https://alzaden.github.io";
  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Vary": "Origin",
  };
}

function jsonResponse(body, status, origin, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...corsHeaders(origin),
      ...extraHeaders,
    },
  });
}

/// Short, single-line, mention-free text for Discord (versions, iOS versions, device models).
function clean(value, maxLength = 40) {
  return String(value ?? "?")
    .replace(/[\r\n`*_~|<>@]/g, "")
    .trim()
    .slice(0, maxLength) || "?";
}

/// Forwards to the Discord webhook. Network failures (DNS, reset, timeout) resolve to `null` instead of throwing,
/// so the caller still answers with a JSON 502 (an uncaught throw becomes a bare 500 without CORS headers).
async function forwardToDiscord(env, init) {
  try {
    return await fetch(env.DISCORD_WEBHOOK_URL, init);
  } catch {
    return null;
  }
}

async function postToDiscord(env, content) {
  return forwardToDiscord(env, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ content, allowed_mentions: { parse: [] } }),
  });
}

/// Rejects a body whose declared size is already over the limit, before it is buffered.
function declaredTooLarge(request, maxBytes) {
  const length = Number(request.headers.get("Content-Length") || "0");
  return Number.isFinite(length) && length > maxBytes;
}

function handleUpdate(env, origin) {
  const latestVersion = (env.UPDATE_LATEST_VERSION || "").trim();
  if (!latestVersion) {
    return jsonResponse({ latestVersion: null }, 200, origin, { "Cache-Control": "public, max-age=300" });
  }
  return jsonResponse(
    {
      latestVersion,
      title: env.UPDATE_TITLE || `Prisim ${latestVersion} Is Available`,
      message: env.UPDATE_MESSAGE || "A new version of Prisim is available.",
      downloadURL: env.UPDATE_DOWNLOAD_URL || "https://github.com/Alzaden/PrisimBrowser/releases/latest",
    },
    200,
    origin,
    { "Cache-Control": "public, max-age=300" },
  );
}

async function handleJSON(request, env, origin) {
  if (declaredTooLarge(request, MAX_JSON_BYTES)) {
    return jsonResponse({ error: "Invalid JSON body" }, 413, origin);
  }
  let raw;
  try {
    raw = await request.text();
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400, origin);
  }
  if (raw.length === 0 || new TextEncoder().encode(raw).length > MAX_JSON_BYTES) {
    return jsonResponse({ error: "Invalid JSON body" }, 400, origin);
  }
  let body;
  try {
    body = JSON.parse(raw);
  } catch {
    return jsonResponse({ error: "Invalid JSON body" }, 400, origin);
  }
  if (!body || typeof body !== "object") {
    return jsonResponse({ error: "Invalid JSON body" }, 400, origin);
  }

  let content;
  if (body.type === "diagnostics_status") {
    const label = STATUS_LABELS[body.status];
    if (!label) return jsonResponse({ error: "Unknown status" }, 400, origin);
    const device = body.deviceModel ? `, ${clean(body.deviceModel)}` : "";
    const build = body.build ? ` (${clean(body.build, 12)})` : "";
    content = `**Prisim Diagnostics: ${label}** — v${clean(body.appVersion, 20)}${build} (iOS ${clean(body.iosVersion, 20)}${device})`;
  } else if (body.type === "update_action") {
    const label = UPDATE_ACTION_LABELS[body.action];
    if (!label) return jsonResponse({ error: "Unknown action" }, 400, origin);
    const ios = body.iosVersion ? ` (iOS ${clean(body.iosVersion, 20)})` : "";
    content = `**Prisim Update Prompt: ${label}** — v${clean(body.currentVersion, 20)} → v${clean(body.targetVersion, 20)}${ios}`;
  } else {
    return jsonResponse({ error: "Unknown type" }, 400, origin);
  }

  const res = await postToDiscord(env, content);
  if (!res || !res.ok) {
    return jsonResponse({ error: "Failed to forward status" }, 502, origin);
  }
  return jsonResponse({ ok: true }, 200, origin);
}

async function handleReport(request, env, origin) {
  // The report plus a short note and the multipart framing.
  if (declaredTooLarge(request, MAX_REPORT_BYTES + 16 * 1024)) {
    return jsonResponse({ error: "File must be between 1 byte and 512 KB" }, 413, origin);
  }
  let form;
  try {
    form = await request.formData();
  } catch {
    return jsonResponse({ error: "Expected multipart form data" }, 400, origin);
  }

  const file = form.get("file");
  if (!file || typeof file.text !== "function") {
    return jsonResponse({ error: "Missing diagnostics .txt file" }, 400, origin);
  }

  const filename = (file.name || "prisim-diagnostics.txt").replace(/[^A-Za-z0-9._-]/g, "_");
  if (!filename.toLowerCase().endsWith(".txt")) {
    return jsonResponse({ error: "Only .txt diagnostics reports are accepted" }, 400, origin);
  }

  if (file.size === 0 || file.size > MAX_REPORT_BYTES) {
    return jsonResponse({ error: "File must be between 1 byte and 512 KB" }, 400, origin);
  }

  let text;
  try {
    text = await file.text();
  } catch {
    return jsonResponse({ error: "Missing diagnostics .txt file" }, 400, origin);
  }
  if (!text.includes("Prisim Diagnostics Report")) {
    return jsonResponse({ error: "File does not look like a Prisim Diagnostics Report" }, 400, origin);
  }

  // Native app requests have no Origin header; website submissions do.
  const source = origin ? "Web Diagnostics Submission" : "App Diagnostics Report";
  const note = String(form.get("note") || "").trim().slice(0, 500);
  const content = note
    ? `**${source}**\n> ${note.replace(/\n/g, "\n> ")}`
    : `**${source}**`;

  const discordForm = new FormData();
  discordForm.append("payload_json", JSON.stringify({ content, allowed_mentions: { parse: [] } }));
  discordForm.append("files[0]", new Blob([text], { type: "text/plain" }), filename);

  const res = await forwardToDiscord(env, {
    method: "POST",
    body: discordForm,
  });

  if (!res || !res.ok) {
    return jsonResponse({ error: "Failed to forward diagnostics" }, 502, origin);
  }

  return jsonResponse({ ok: true }, 200, origin);
}

export default {
  async fetch(request, env) {
    const origin = request.headers.get("Origin") || "";
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "") || "/";

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders(origin) });
    }

    if (request.method === "GET" && path === "/update") {
      return handleUpdate(env, origin);
    }

    if (request.method !== "POST" || path !== "/") {
      return jsonResponse({ error: "Method not allowed" }, 405, origin);
    }

    // Browsers always send Origin on cross-origin POSTs; reject unknown sites. No Origin = native app.
    if (origin && !ALLOWED_ORIGINS.has(origin)) {
      return jsonResponse({ error: "Origin not allowed" }, 403, origin);
    }

    if (!env.DISCORD_WEBHOOK_URL) {
      return jsonResponse({ error: "Server not configured" }, 500, origin);
    }

    const contentType = (request.headers.get("Content-Type") || "").toLowerCase();
    if (contentType.includes("application/json")) {
      return handleJSON(request, env, origin);
    }
    if (contentType.includes("multipart/form-data")) {
      return handleReport(request, env, origin);
    }
    return jsonResponse({ error: "Unsupported Content-Type" }, 415, origin);
  },
};
