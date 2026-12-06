# Prisim

A **Mobile Safari–styled iOS browser** (iOS 16.0+) built with SwiftUI and `WKWebView`, featuring **Sparkle AI**, built-in ad & cookie-banner blocking, anti-fingerprinting, and full userscript support.

---

## Screenshots & Working Example

| Sparkle AI (Browser Use) | Sparkle AI (Winter Snowflakes) | Safari-Style Browsing |
| :---: | :---: | :---: |
| <img src="docs/screenshots/sparkle-browser-use.png" width="230" alt="Sparkle AI Browser Use" /> | <img src="docs/screenshots/sparkle-winter.png" width="230" alt="Sparkle AI Winter Theme" /> | <img src="docs/screenshots/browser-safari-layout.png" width="230" alt="Prisim Browser" /> |

| Tab Switcher | Settings |
| :---: | :---: |
| <img src="docs/screenshots/tab-switcher.png" width="230" alt="Tab Switcher" /> | <img src="docs/screenshots/settings-customization.png" width="230" alt="Settings Customization" /> |

### Example: Using Sparkle AI
1. Tap the **Sparkles (✨)** button in the bottom toolbar to open **Sparkle**.
2. Keep **Browser Use on** (via the `+` menu) and ask:
   > *"Search for the weather in Paris"*
3. Sparkle inspects the active page DOM, executes the search steps (`Used the browser · 2 steps`), and replies inline—then you can follow up in the same thread (e.g., *"Should I bring an umbrella?"*) or switch to **Chat only** for fast Q&A.
4. Works out of the box with **Apple On-Device** (iOS 26+), **Ollama**, **OpenRouter `:free`**, your own API keys (DeepSeek, OpenAI, Claude, Gemini, OpenRouter stored in iOS Keychain), or the **Local Bridge** (`ag_bridge.py`).

---

## Features

### ✨ Sparkle AI Assistant
- **Browser Use & Chat Mode** — Let Sparkle read the current page, click, type, and scroll, or switch to **Chat only** for fast Q&A.
- **Free & Local AI Options** — **Apple On-Device** (iOS 26+ FoundationModels), **Ollama** (local/LAN OpenAI-compatible endpoint), and **OpenRouter `:free`** models.
- **Cloud Providers** — DeepSeek, OpenAI (GPT), Anthropic (Claude), Google (Gemini), OpenRouter, plus **Local / Cloud Bridge** (`ag_bridge.py`).
- **Customizable Drawer** — Presets including **Midnight** (default), **Iridescent**, **Winter Snowflakes**, **Forest**, **Sunset**, and **Advanced** custom colors/background image.
- **Keychain & Private Tab Protection** — API keys are stored in the iOS Keychain, AI networking uses an ephemeral `URLSession`, and AI can be disabled automatically in Private tabs.

### 🛡️ Privacy & Content Blocking
- **Ad & Tracker Blocker** — Bundled uBlock Origin Lite filter rules with per-site allowlisting and a live blocked-tracker badge.
- **Autoconsent** — Automatic cookie-banner opt-out.
- **Popup & Redirect Blocker** — Blocks unrequested script popups and cross-site redirects.
- **Anti-Fingerprinting & Leak Protection** — WebRTC blocking, optional media player restrictions, screen-size/timezone masking, tracking-parameter stripping (`utm_*`, `fbclid`, `gclid`, etc.), and **HTTPS-Only Mode**.
- **App & Private Tab Lock** — **Lock Prisim** and **Lock Private Tabs** with Face ID / passcode, plus auto-delete history and **Forget This Site**.

### 🧭 Safari-Style Browsing
- **Top or Bottom Address Bar** with auto-hide on scroll and **Fullscreen** mode.
- **Essentials & Sleeping Tabs** — Pin favorite tabs to the top of the tab switcher, drag to reorder, and automatically sleep inactive tabs to save memory.
- **Website Dark Mode** — Built-in Dark Reader toggle (global & per-site) plus native Google Dark Theme support.
- **On-Device Translation (iOS 18+)** — Private on-device page translation (plus AI translation).
- **Background Audio Playback**, **Page Zoom (50–200%)**, **Reader Mode**, **Find on Page**, **Pull to Refresh** (opt-in), and **Userscripts** (`@match`, `@include`, `@exclude`).

---

## Installation

### Option 1: Sideload `Prisim.ipa` (Unsigned)
Download the latest unsigned `Prisim.ipa` from **[GitHub Releases](https://github.com/Alzaden/Prisim/releases/latest)** and install it using:
- **Feather** / **ESign** / **Scarlet**
- **AltStore** / **SideStore**

### Option 2: Build from Source
1. Clone this repository and open `AGBrowser.xcodeproj` in **Xcode**.
2. Select the `AGBrowser` / `Prisim` scheme and build for your iOS device or Simulator (iOS 16.0+).

---

## Local Bridge (`ag_bridge.py`)

To connect Sparkle AI to your local `antigravity` CLI over HTTPS with Tailscale, see [README_AGENT.md](README_AGENT.md).

---

## License

Prisim is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
