# Prisim

> **Safari looks. Real privacy. An AI that actually browses for you—or turns off completely.**

[![Website](https://img.shields.io/badge/Website-prisimbrowser.online-0A84FF)](https://prisimbrowser.online/)
[![Discord](https://img.shields.io/badge/Discord-Join%20Prisim%20Server-5865F2?logo=discord&logoColor=white)](https://discord.gg/8jyZ5fVtjF)

**Prisim** is a Mobile Safari–styled iOS browser (**iOS 15.0+** — *iOS 15 support is Beta; iOS 16+ is stable*) built with SwiftUI and `WKWebView`, packed with Ad & Tracker Blocker v2, Custom Blocklists, SponsorBlock, offline `.webarchive`/PDF saving, userscripts, and **Spark AI** with real **Browser Use** (or toggle AI off completely).

> **Two builds available in [Releases](https://github.com/Alzaden/PrisimBrowser/releases/latest):** **`Liquid Glass`** (iOS 26 Safari Liquid Glass + Frosted Glass fallback, Start Page & Tab Groups) and **`Old UI`** (classic layout).

---

## 🎬 Launch Video

[![Prisim v1.0.4 Launch Video](docs/assets/brag-v104.jpg)](https://prisimbrowser.online/)

---

## 🛡️ Privacy & Security

> **All privacy features below are optional and can be toggled on or off anytime** (globally in Settings or per site).

- **Ad & Tracker Blocker v2** — Lean, fast split filter lists (ads, trackers, cosmetic, annoyances) with **Basic**, **Optimal**, and **Complete** modes, Google Sponsored card hiding, YouTube SPA ad blocking, per-site toggles, and a live blocked-tracker count.
- **Custom Blocklists & Stronger Lists** — Subscribe to URL blocklists (with 48h auto-updates), paste custom rules, import `.txt`/`.json` files, or enable 1-tap **Recommended Stronger Lists** (AdGuard Mobile Ads, AdGuard Tracking Protection, uBO Filters, OISD Small).
- **Anti-Anti-Adblock (Experimental)** & **System DNS Protection** — Per-site anti-adblock wall bypass in Page Tools and quick links to AdGuard DNS, Mullvad, NextDNS, and Quad9.
- **Anti-Fingerprinting** — Adds per-site noise to Canvas & Audio readbacks (exempting CAPTCHA/challenge hosts), synchronous `about:blank` iframe WebRTC stubbing, and standard Safari User-Agent.
- **Mask Screen Size** *(optional)* & **Mask Timezone (UTC)** — Report a common iPhone screen size or hide your local timezone.
- **Auto-Reject Cookie Banners** — 2-stage lazy loader supporting DuckDuckGo Autoconsent (default), Consent-O-Matic, or Off.
- **Easy Cookie Control** — Built-in **Cookie Manager** and **Site Settings** to inspect, manage, or wipe cookies and site data anytime.
- **Block Popups & App Redirects** — Blocks pop-ups you didn't tap for and asks before a page opens another app.
- **HTTPS-Only Mode** — Upgrades `http://` pages to `https://` (with an option to continue if a site has no secure version), plus automatic tracking-parameter stripping (`utm_*`, `fbclid`, `gclid`, etc.).
- **Block WebRTC** — Prevents WebRTC IP leaks (toggle off anytime for in-browser video calls).
- **Restrict Media Players** — Disables Picture-in-Picture and AirPlay to prevent external `AVPlayer` connections.
- **Lock Prisim with Face ID** — Require Face ID or passcode to open Prisim and when returning to it (covers all tabs).
- **Lock Private Tabs with Face ID** — Require Face ID or passcode to view Private tabs.
- **Disable AI in Private Tabs** — Spark AI and AI translation never read or send Private Browsing pages.
- **Per-Site Privacy & Cleanup (`Site & Privacy` menu)** — **Forget this site**, **Forget this site in History**, **Clear Browsing Data** (Last Hour / Today / All Time), and **Auto-Delete History** (1 / 7 / 30 days).
- **Privacy-Safe Diagnostics** — Optional on-device logging (with first-launch opt-in prompt), redacted `.txt` export, and one-tap Clear Data.
- **Turn Off AI Completely** — Not into AI? Toggle **Enable Spark AI** off in **Settings → AI** to hide Spark and all AI UI completely—zero AI slop if you just want a fast, private browser.

---

## ✨ Spark AI (with Real Browser Use)

Most mobile browsers only give you a basic text chatbox. **Spark AI has real Browser Use**—it can actually see the page and operate the browser for you (reading the semantic tree, clicking buttons and links, filling forms, typing, and scrolling through multi-step tasks), or you can switch to **Chat only** whenever you just want quick Q&A.

### Built-In Free AI (Zero Setup, Free Usage Included)
- **Prisim Free AI** — Works right out of the box with **free usage included**—no API key, account, or setup required. Automatically switches between fast Q&A and Browser Use agent mode.
- **Apple On-Device** — Runs privately on your iPhone via Apple FoundationModels (iOS 26+).
- **Ollama (Local / LAN)** — Connect to your own local models (e.g. `llama3.2`) with zero API keys.
- **OpenRouter `:free`** — Curated free cloud models built right into the model picker.

### Everything Else in Sparkle AI
- **Cloud Providers (keys stored in iOS Keychain):** DeepSeek, OpenAI (GPT), Anthropic (Claude), Google (Gemini), OpenRouter, plus **Local / Custom OpenAI** (with optional Keychain API key for OpenCode Zen, Command Code, or any OpenAI-compatible endpoint).
- **Multi-CLI Local & Cloud Bridge (`ag_bridge.py`):** Connect Sparkle to `agy`, `claude`, `codex`, `opencode`, or `commandcode` (`AG_BRIDGE_BACKEND` / `auto`) over HTTPS with Tailscale.
- **Customizable Spark Drawer:** **Slate** (default), **Frost**, **Deep Ocean**, **Sage**, **Warm Sand**, and **Advanced** (custom colors, opacity, and background image).
- **Prompt Macros, Voice Input & Chat History:** Save reusable prompts, dictate with the mic, search/pin past chats (Private tabs are never saved), and run all AI requests over an ephemeral `URLSession` (no cache, cookies, or credentials).

---

## 🧭 Browsing Tools & Customization

- **Address Bar Layout** — **Bottom (Recommended)** Safari-style Tab Bar or **Top** Single Tab layout.
- **Search Engine Picker** — Choose Google, DuckDuckGo, Bing, Yahoo, Ecosia, or Startpage.
- **Theme** — System, Light, or Dark (Private tabs always use a dark interface).
- **Background Audio Playback** — Turn on **Background Audio Playback** so videos and music keep playing when you switch tabs, leave Prisim, or lock your screen (pause/control from Lock Screen or Control Center).
- **Website Dark Mode** — Global toggle + per-site **Dark Mode for This Site** (plus native Google Dark Theme).
- **Hide Toolbar on Scroll**, **Disable Input Auto-Zoom** (default on), and **Pull to Refresh** (default on).
- **Split View** — View two tabs at once (top/bottom in portrait, side-by-side in landscape / iPad / iPhone Duo) with a draggable divider, Swap Panes, and 50/50 reset.
- **Offline Reading List** — Save pages for later with an automatic offline `.webarchive` copy (Private tabs stay isolated).
- **Browsing & Gesture Controls** — **Low Power Mode**, **Focus Mode**, **Auto-Close Inactive Tabs**, **Shake to Undo Close Tab**, **Pinch for Tabs**, **Edge & Toolbar Swipes**, **Open Links in Background**, **Show Full URLs**, and **Unicode Domains**.
- **Page Tools Menu** — **Fullscreen** (swipe from top or bottom edge to exit), **Page Zoom (50%–200%)**, **Request Desktop Website**, **Hide Distracting Items** (session-only element picker), **Save Page (.webarchive)**, and **Save as PDF**.
- **YouTube SponsorBlock (Opt-In)** — K-anonymous SponsorBlock segment skipping with Undo toast.
- **WebExtensions (iOS 18.4+)** — `WKWebExtensionController` support for regular tabs (Private tabs stay isolated) with `.zip`/`.xpi`/`.crx`/folder import, **Install from Link** (Chrome Web Store, Firefox Add-ons, or direct URL), permission prompts, and **Site & Privacy → Extensions**.
- **Browser Task Manager** — Live app memory (`phys_footprint`), open/sleeping tabs (Sleep, Wake, Switch, Reload, Close, Sleep All Inactive), loaded WebExtensions, active downloads, and background services.
- **Tab Switcher & Launch Options** — Choose **Tab Layout** (`Stacked`, `2-Column Grid`, `4-Column Grid`), horizontal swipe-to-close, **Tab Groups** (Liquid Glass build), and **On App Launch** (`Last Page`, `Last Tab`, `Open to Favorites`, or `New Tab`).
- **Userscripts (Mods)** — Full `@match`, `@include`, and `@exclude` userscript support per site.
- **Essentials & Sleeping Tabs** — Pin favorite tabs to the top of the tab switcher, drag to reorder, and instant `interactionState` tab wake.
- **10-Language Localization** — English, Arabic (RTL), Spanish, Simplified Chinese, Hindi, French, Portuguese (BR), Russian, Japanese, and German.
- **On-Device Translation (iOS 18+)**, **Reader Mode**, **Find on Page**, **Bookmarks**, **History**, and **Background Downloads Manager** (with Pause, Resume, Stop, Retry & PDF/Media download bar).

---

## Working Example: Using Spark AI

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

### Option 2: Manual Sideload (`.ipa`)
Download the unsigned `v1.0.5` build from **[GitHub Releases](https://github.com/Alzaden/PrisimBrowser/releases/latest)** and install via **Feather**, **ESign**, **Scarlet**, **AltStore**, or **SideStore** (**iOS 15+** supported; **iOS 15 is Beta**):
- **[Prisim-v1.0.5-Liquid-Glass.ipa](https://github.com/Alzaden/PrisimBrowser/releases/download/v1.0.5/Prisim-v1.0.5-Liquid-Glass.ipa)** — Liquid Glass UI (with customizable Frosted Glass fallback on iOS 15–25)

> **⚠️ Updating an existing install?** Do **not** delete Prisim first—just sideload the new `.ipa` right over the existing app. iOS updates it in place so all your tabs, bookmarks, cookies, history, extensions, and settings stay intact.

### Option 3: Build from Source
1. Clone this repository and open `Prisim.xcodeproj` in **Xcode**.
2. Select the `Prisim` scheme and build for your iOS device or Simulator (iOS 15.0+).

---

## Local Bridge (`ag_bridge.py`)

To connect Sparkle AI to your local `antigravity` CLI over HTTPS with Tailscale, see [README_AGENT.md](README_AGENT.md).

---

## 💬 Bugs, Support & Community

- **Bug Reports & Feature Requests:** Open an issue directly on **[GitHub Issues](https://github.com/Alzaden/PrisimBrowser/issues/new/choose)** (fastest way to report bugs—no extra account needed).
- **Tickets & Update Drops (Optional):** Join the **[Prisim Discord](https://discord.gg/8jyZ5fVtjF)** for `.ipa` release pings, bug/suggestion tickets, or dropping diagnostics in `#diagnostics-drop`.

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
