// Cloudflare Worker relay for Prisim website diagnostics uploads -> Discord #diagnostics-drop.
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

function corsHeaders(origin) {
  const allowOrigin = ALLOWED_ORIGINS.has(origin) ? origin : "https://alzaden.github.io";
  return {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Vary": "Origin",
  };
}

function jsonResponse(body, status, origin) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...corsHeaders(origin),
    },
  });
}

export default {
  async fetch(request, env) {
    const origin = request.headers.get("Origin") || "";

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders(origin) });
    }

    if (request.method !== "POST") {
      return jsonResponse({ error: "Method not allowed" }, 405, origin);
    }

    if (!env.DISCORD_WEBHOOK_URL) {
      return jsonResponse({ error: "Server not configured" }, 500, origin);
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

    if (file.size === 0 || file.size > 512 * 1024) {
      return jsonResponse({ error: "File must be between 1 byte and 512 KB" }, 400, origin);
    }

    const text = await file.text();
    if (!text.includes("Prisim Diagnostics Report")) {
      return jsonResponse({ error: "File does not look like a Prisim Diagnostics Report" }, 400, origin);
    }

    const note = String(form.get("note") || "").trim().slice(0, 500);
    const content = note
      ? `**Web Diagnostics Submission**\n> ${note.replace(/\n/g, "\n> ")}`
      : "**Web Diagnostics Submission**";

    const discordForm = new FormData();
    discordForm.append("payload_json", JSON.stringify({ content, allowed_mentions: { parse: [] } }));
    discordForm.append("files[0]", new Blob([text], { type: "text/plain" }), filename);

    const res = await fetch(env.DISCORD_WEBHOOK_URL, {
      method: "POST",
      body: discordForm,
    });

    if (!res.ok) {
      return jsonResponse({ error: "Failed to forward diagnostics" }, 502, origin);
    }

    return jsonResponse({ ok: true }, 200, origin);
  },
};
