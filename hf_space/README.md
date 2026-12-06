---
title: AGBrowser Bridge
emoji: ✨
colorFrom: blue
colorTo: purple
sdk: docker
app_port: 7860
pinned: false
---

# AGBrowser Cloud Bridge (Hugging Face Spaces)

Runs `ag_bridge.py` on port `7860` with optional secret token authentication (`AG_BRIDGE_TOKEN`).

## Setup Steps

1. Create a free **Docker Space** on [huggingface.co/new-space](https://huggingface.co/new-space) (set visibility to **Private** or **Public** — if Public, always set `AG_BRIDGE_TOKEN`!).
2. Upload the contents of `hf_space/` (`Dockerfile`, `ag_bridge.py`, `README.md`) to your Space.
3. In your Space **Settings → Variables and secrets**, add a **Secret**:
   - Name: `AG_BRIDGE_TOKEN`
   - Value: any strong random password/token of your choice.
4. Once running, copy your Space's direct URL (`https://<your-username>-<your-space>.hf.space`).
5. In **AGBrowser** on your iPhone:
   - Open **AI Drawer (✨) → Settings (⚙️)** or **Browser Settings (⚙️)**.
   - Switch **Bridge Mode** to **Cloud Server**.
   - Paste your Space URL and your `AG_BRIDGE_TOKEN`.

> **Note**: Make sure the `antigravity` / `agy` CLI binary and auth session are installed in the container (or mounted/installed in `Dockerfile`) if you want the Space to invoke `agy` directly.
