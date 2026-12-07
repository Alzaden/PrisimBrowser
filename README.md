# Prisim

> **Safari looks. Real privacy. An AI that actually browses for you—or turns off completely.**

[![Website](https://img.shields.io/badge/Website-alzaden.github.io%2FPrisimBrowser-0A84FF)](https://alzaden.github.io/PrisimBrowser/)
[![Discord](https://img.shields.io/badge/Discord-Join%20Prisim%20Server-5865F2?logo=discord&logoColor=white)](https://discord.gg/8jyZ5fVtjF)

**Prisim** is a Mobile Safari–styled iOS browser (iOS 16.0+) built with SwiftUI and `WKWebView`—packed with 107,000+ ad & tracker rules, auto-rejected cookie banners, anti-fingerprinting, background audio, userscripts, and **Sparkle AI** with real **Browser Use** (supporting free on-device/local models, or toggle AI off completely).

---

## 🎬 Launch Video

https://github.com/user-attachments/assets/c92c133d-5849-48cd-b511-d16e9f88c831

---

## 🛡️ Privacy & Security

> **All privacy features below are optional and can be toggled on or off anytime** (globally in Settings or per site).

- **Ad & Tracker Blocker** — **107,000+ rules** from community ad & privacy filter lists (EasyList, EasyPrivacy, Peter Lowe) with **Basic**, **Optimal**, and **Complete** (strict 3rd-party beacon & telemetry blocking) modes, plus per-site **Block Ads & Trackers on this site** toggles and a live blocked-tracker count.
- **Anti-Fingerprinting** — Adds per-site noise to Canvas & Audio readbacks and uses a standard Safari User-Agent.
- **Mask Screen Size** — Reports a common iPhone screen size instead of your device's real dimensions.
- **Mask Timezone (UTC)** — Hides your local timezone so sites see times in UTC.
- **Auto-Reject Cookie Banners** — Automatically detects cookie-consent pop-ups and declines all non-essential cookies for you.
- **Easy Cookie Control** — Built-in **Cookie Manager** and **Site Settings** to inspect, manage, or wipe cookies and site data anytime.
- **Block Popups & App Redirects** — Blocks pop-ups you didn't tap for and asks before a page opens another app.
- **HTTPS-Only Mode** — Upgrades `http://` pages to `https://` (with an option to continue if a site has no secure version), plus automatic tracking-parameter stripping (`utm_*`, `fbclid`, `gclid`, etc.).
- **Block WebRTC** — Prevents WebRTC IP leaks (toggle off anytime for in-browser video calls).
- **Restrict Media Players** — Disables Picture-in-Picture and AirPlay to prevent external `AVPlayer` connections.
- **Lock Prisim with Face ID** — Require Face ID or passcode to open Prisim and when returning to it (covers all tabs).
- **Lock Private Tabs with Face ID** — Require Face ID or passcode to view Private tabs.
- **Disable AI in Private Tabs** — Sparkle and AI translation never read or send Private Browsing pages.
- **Per-Site Privacy & Cleanup (`Site & Privacy` menu)** — **Forget this site**, **Forget this site in History**, **Clear Browsing Data** (Last Hour / Today / All Time), and **Auto-Delete History** (1 / 7 / 30 days).
- **Turn Off AI Completely** — Not into AI? Toggle **Enable Sparkle AI** off in **Settings → AI** to hide Sparkle and all AI UI completely—zero AI slop if you just want a fast, private browser.

---

## ✨ Sparkle AI (with Real Browser Use)

Most mobile browsers only give you a basic text chatbox. **Sparkle AI has real Browser Use**—it can actually see the page and operate the browser for you (reading the DOM, clicking buttons and links, filling forms, typing, and scrolling through multi-step tasks), or you can switch to **Chat only** whenever you just want quick Q&A.

### Free & Local Models (No API Key Needed)
- **Apple On-Device** — Runs privately on your iPhone via Apple FoundationModels (iOS 26+).
- **Ollama (Local / LAN)** — Connect to your own local models (e.g. `llama3.2`) with zero API keys.
- **OpenRouter `:free`** — Curated free cloud models built right into the model picker.

### Everything Else in Sparkle AI
- **Cloud Providers (keys stored in iOS Keychain):** DeepSeek, OpenAI (GPT), Anthropic (Claude), Google (Gemini), OpenRouter, plus **Local / Custom OpenAI** (with optional Keychain API key for OpenCode Zen, Command Code, or any OpenAI-compatible endpoint).
- **Multi-CLI Local & Cloud Bridge (`ag_bridge.py`):** Connect Sparkle to `agy`, `claude`, `codex`, `opencode`, or `commandcode` (`AG_BRIDGE_BACKEND` / `auto`) over HTTPS with Tailscale.
- **Customizable Sparkle AI Drawer:** **Midnight** (default), **Iridescent**, **Winter Snowflakes**, **Forest**, **Sunset**, and **Advanced** (custom colors, opacity, and background image).
- **Prompt Macros, Voice Input & Chat History:** Save reusable prompts, dictate with the mic, search/pin past chats (Private tabs are never saved), and run all AI requests over an ephemeral `URLSession` (no cache, cookies, or credentials).

---

## 🧭 Browsing Tools & Customization

- **Address Bar Layout** — **Bottom (Recommended)** Safari-style Tab Bar or **Top** Single Tab layout.
- **Search Engine Picker** — Choose Google, DuckDuckGo, Bing, Yahoo, Ecosia, or Startpage.
- **Theme** — System, Light, or Dark (Private tabs always use a dark interface).
- **Background Audio Playback** — Turn on **Background Audio Playback** so videos and music keep playing when you switch tabs, leave Prisim, or lock your screen (pause/control from Lock Screen or Control Center).
- **Website Dark Mode** — Global toggle + per-site **Dark Mode for This Site** (plus native Google Dark Theme).
- **Hide Toolbar on Scroll** — Bars shrink while you scroll down and come back when you scroll up or tap the address.
- **Pull to Refresh** — Optional pull-down-to-reload toggle.
- **Page Tools Menu** — **Fullscreen** (swipe from top or bottom edge to exit), **Page Zoom (50%–200%)**, and **Request Desktop Website**.
- **WebExtensions (iOS 18.4+)** — `WKWebExtensionController` support for regular tabs (Private tabs stay isolated) with `.zip`/`.xpi`/`.crx`/folder import, **Install from Link** (Chrome Web Store, Firefox Add-ons, or direct URL), permission prompts, and **Site & Privacy → Extensions**.
- **Browser Task Manager** — Live app memory (`phys_footprint`), open/sleeping tabs (Sleep, Wake, Switch, Reload, Close, Sleep All Inactive), loaded WebExtensions, active downloads, and background services.
- **Tab Switcher & Launch Options** — Choose **Tab Layout** (`Stacked`, `2-Column Grid`, `4-Column Grid`), horizontal swipe-to-close, and **On App Launch** (`Last Page`, `Last Tab`, or `New Tab`).
- **Userscripts (Mods)** — Full `@match`, `@include`, and `@exclude` userscript support per site.
- **Essentials & Sleeping Tabs** — Pin favorite tabs to the top of the tab switcher, drag to reorder, and automatically sleep inactive tabs to save memory.
- **10-Language Localization** — English, Arabic (RTL), Spanish, Simplified Chinese, Hindi, French, Portuguese (BR), Russian, Japanese, and German.
- **On-Device Translation (iOS 18+)**, **Reader Mode**, **Find on Page**, **Bookmarks**, **History**, and **Background Downloads Manager**.

---

## 🗺️ Roadmap & Releases

- ✅ **Browser Extension Support (`v1.0.1`)** — Shipped! `WKWebExtensionController` (iOS 18.4+), link & file installer, Task Manager, Multi-CLI AI backends, Tab Switcher layouts + swipe-to-close, and 10-language localization.
- 💡 **Have a feature or extension request?** Open an issue on **[GitHub Issues](https://github.com/Alzaden/PrisimBrowser/issues/new/choose)** or drop it in [Discord](https://discord.gg/8jyZ5fVtjF).

---

## Working Example: Using Sparkle AI

1. Tap the **Sparkles (✨)** button in the bottom toolbar to open **Sparkle**.
2. Keep **Browser Use on** (via the `+` menu) and ask:
   > *"Search for the weather in Paris"*
3. Sparkle inspects the active page DOM, executes the search steps (`Used the browser · 2 steps`), and replies inline—then you can follow up in the same thread (e.g., *"Should I bring an umbrella?"*) or switch to **Chat only** for fast Q&A.

---

## Installation

### Option 1: One-Tap Source (SideStore / AltStore / Feather)
Add the official repo source for one-tap installs and automatic updates:
- **Add to SideStore:** `sidestore://source?url=https://raw.githubusercontent.com/Alzaden/PrisimBrowser/main/source.json`
- **Add to AltStore:** `altstore://source?url=https://raw.githubusercontent.com/Alzaden/PrisimBrowser/main/source.json`
- **Source URL (SideStore / AltStore / Feather):**
  ```
  https://raw.githubusercontent.com/Alzaden/PrisimBrowser/main/source.json
  ```

### Option 2: Manual Sideload (`Prisim.ipa`)
Download the latest unsigned `Prisim.ipa` from **[GitHub Releases](https://github.com/Alzaden/PrisimBrowser/releases/latest)** and install it using **Feather**, **ESign**, **Scarlet**, **AltStore**, or **SideStore**.

### Option 3: Build from Source
1. Clone this repository and open `Prisim.xcodeproj` in **Xcode**.
2. Select the `Prisim` scheme and build for your iOS device or Simulator (iOS 16.0+).

---

## Local Bridge (`ag_bridge.py`)

To connect Sparkle AI to your local `antigravity` CLI over HTTPS with Tailscale, see [README_AGENT.md](README_AGENT.md).

---

## 💬 Bugs, Support & Community

- **Bug Reports & Feature Requests:** Open an issue directly on **[GitHub Issues](https://github.com/Alzaden/PrisimBrowser/issues/new/choose)** (fastest way to report bugs—no extra account needed).
- **Update Drops & Chat (Optional):** Join the **[Prisim Discord](https://discord.gg/8jyZ5fVtjF)** if you want `.ipa` release pings or casual chat.

---

## License

Prisim is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

---

## 📸 Screenshots

| Dark Mode Browsing | Sparkle AI (Gemini 4) | Sparkle AI (DeepSeek) | Tab Switcher |
| :---: | :---: | :---: | :---: |
| <img src="docs/screenshots/browser-dark-google.png" width="190" alt="Dark Mode Browsing" /> | <img src="docs/screenshots/sparkle-ai.png" width="190" alt="Sparkle AI Gemini 4" /> | <img src="docs/screenshots/sparkle-ai-deepseek.png" width="190" alt="Sparkle AI DeepSeek" /> | <img src="docs/screenshots/tab-switcher.png" width="190" alt="Tab Switcher" /> |

| Settings → AI | Privacy & Protection | Face ID & Site Controls | History & Cookies |
| :---: | :---: | :---: | :---: |
| <img src="docs/screenshots/settings-ai.png" width="190" alt="Settings AI" /> | <img src="docs/screenshots/settings-privacy-1.png" width="190" alt="Settings Privacy Protection" /> | <img src="docs/screenshots/settings-privacy-2.png" width="190" alt="Settings Privacy Face ID" /> | <img src="docs/screenshots/settings-privacy-3.png" width="190" alt="Settings Privacy History and Cookies" /> |
