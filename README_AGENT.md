# AGBrowser Mac Bridge Setup

`ag_bridge.py` is a zero-dependency Python 3 HTTP bridge that connects the AGBrowser iOS app to your local `antigravity` CLI on macOS using your signed-in Google AI Pro subscription.

## Prerequisites

1. **Antigravity CLI** installed and signed in on your Mac (`antigravity -p "hello"` works in Terminal).
2. **Python 3** (built into macOS).
3. **Tailscale** installed and signed in on both your Mac and iPhone.

## 1. Start the Local Bridge Server

From the repository root, run:

```bash
python3 ag_bridge.py
```

By default, it listens on `0.0.0.0:8765` and exposes:
- `GET /health` — health check (`{"status": "ok", "service": "ag_bridge"}`)
- `POST /step` — accepts a DOM snapshot (`goal`, `url`, `title`, `text`, `elements`, `step`) and returns a single-line JSON action (`click`, `type`, `scroll`, `wait`, or `done`).

## 2. Expose Over HTTPS with Tailscale Serve

In a separate terminal window (or after starting `ag_bridge.py`), run:

```bash
tailscale serve --bg 8765
```

Tailscale will output your HTTPS URL, for example:
`https://macbook.tailnet.ts.net`

To check or stop Tailscale Serve later:

```bash
tailscale serve status
tailscale serve off
```

## 3. Configure the iOS App

1. Open **AGBrowser** on your iPhone (sideloaded via Xcode or Feather).
2. Tap the **Sparkles (✨)** button in the top URL bar.
3. Tap the **Settings (⚙️)** toggle inside the drawer.
4. Enter your Tailscale HTTPS URL (e.g., `https://macbook.tailnet.ts.net`).
5. Type or speak a command (via the microphone button) and tap **Run**.

## Troubleshooting

- **ATS / HTTP vs HTTPS**: Use the `https://...ts.net` URL from `tailscale serve` so iOS App Transport Security (ATS) allows the connection without custom exceptions.
- **CLI not found**: Ensure `antigravity` is on your `PATH` in the terminal session where you start `python3 ag_bridge.py`.
