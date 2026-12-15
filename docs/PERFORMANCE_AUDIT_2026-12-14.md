# Prisim performance audit — December 14, 2026

Audited the existing, uncommitted 1.0.4 (5) work in `liquid-glass` (`/Users/fares/AGBrowser`, HEAD `63bdfd5`) and `main` (`build/wt-main`, HEAD `e066bf5`). Existing edits were preserved; pre-audit source files and binary Git diffs are in `build/perf106/originals/{LG,Main}`. This pass supplements the earlier audits recorded in `PROJECT_MEMORY.md`.

## Findings ranked by impact and implementation risk

Impact depends on the trigger: a large custom photo, long chat history, an active transfer, or a large library. These are component-level improvements, not an overall FPS claim.

| Rank | Impact / risk | Finding and implemented improvement | Branches / evidence |
|---|---|---|---|
| 1 | High memory and UI latency / Medium | **Spark custom background photos**: the intended 1600-point resize used the screen's default renderer scale. On the 3x simulator, a 6000×4000 source became a **4800×3200** stored bitmap. ImageIO now decodes directly to a maximum **1600 pixels**, applies EXIF orientation, and bounds legacy-image loads too. Reads, decoding, JPEG encoding and writes run on one worker queue. The drawer receives its photo through a cancellable SwiftUI task; theme resolution does no file access. A one-image `NSCache` replaces the permanently retained decoded image. Generation checks and ordered deletion make the newest pick/Remove win. | Both. Actual old/new store tested with UIKit on iOS Simulator: **61,440,000 → 6,828,800 decoded bytes (−88.9%)** for the fixture. Small images, orientation, invalid input, save/remove overlap, legacy files and real drawer rendering passed. |
| 2 | High with large archives / Low | **Spark chat saves**: decoding had already moved off-main, but each save still encoded the entire archive on the caller/main actor. Encoding now joins the existing serial IO queue, using an immutable session snapshot. Save, asynchronous load and delete remain ordered. | Both. Same 200-chat × 30-message fixture: caller median **36.695 → 0.034 ms** over five calls, with the queue drained between calls. Archive roundtrip, successive saves, queued read and save-then-delete checks passed. Total encoding work still happens on the worker. |
| 3 | Medium–high during transfers / Medium | **Download progress**: the existing publication throttle ran *after* allocating one main-actor task per URLSession/KVO callback. A lock-protected gate now applies the same 1% / 250 ms policy before that hop. Transfer registration and cleanup bound its lifetime; late callbacks cannot recreate removed entries. URLSession task identity and WebKit registration checks reject stale queued progress after pause/resume/stop. Completion remains separate. | Both. **10,000 burst updates → 100 eligible actor deliveries** in the fixture; concurrent duplicate delivery, elapsed-time updates, completion, removal and restart passed. Both apps downloaded an actual **8 MiB** local fixture with matching SHA-256. Physical-device background session restoration remains untested. |
| 4 | Medium for large selections / Low | **Bookmark Selected Tabs** repeatedly searched, published and JSON-saved the growing bookmark list for each tab. The overview now uses a batch merge and one mutation, preserving duplicate normalization and the previous newest-first order. The shared merge supports both append and prepend. | The overview action exists on Liquid Glass; the shared helper is present in both branches. **1,000 additions → one publication/save**, with order, duplicates and append behavior verified. |
| 5 | Medium for large HTML imports / Low | **Bookmark file imports** synchronously read and regex-parsed the selected HTML on the UI thread. A worker task now owns the security-scoped read and parsing; the main actor performs the existing single batch merge and presents the result. A newer import cancels the earlier UI result. | Both. Parser validation, entity decoding, unsafe-scheme exclusion, duplicate handling and export/import roundtrip passed; both app builds and library smoke checks passed. The final bookmark merge still uses the existing single UserDefaults save. |
| 6 | Medium for large Reading Lists / Low | **Reading List index saves** encoded the whole list on the main actor before dispatching its file write. The immutable item snapshot is now encoded on the existing serial IO queue, preserving the established order of index writes and Clear All. | Both. A 1,200-item index roundtrip, consecutive read/unread edits, deletion and Clear All after a queued save passed. The portable macOS fixture omits only the iOS file-protection flag because the host denied reads of UnlessOpen-protected files; production protection is unchanged. |
| 7 | Low startup work / Low | **Unused Dark Reader source** was read by the first `userScript()` call even with website dark mode completely disabled, because the library binding preceded the settings check. The settings guard now runs first. Disabling the feature also releases its cached `WKUserScript`. | Both. **Zero library reads when globally/per-site off**; opt-in, script identity reuse and disable/re-enable checks passed. Bundled source size: **111,840 bytes**. The raw library remains cached after it has actually been used. |
| 8 | Low idle battery cost / Low | **Disabled diagnostics** still created a 30-second foreground memory timer whose callback immediately returned. Timer creation now requires logging to be enabled; the existing settings callback starts/stops sampling immediately when toggled. | Both. Lifecycle/settings paths reviewed and both build configurations verified. Removes two nominal idle wake opportunities per minute while logging is off; no measured battery-life claim. |

## Scope and existing protections reviewed

Reviewed launch/lifecycle setup; tab restore, wake/sleep, snapshots and interaction-state persistence; single/split WebView hosting and scrolling; progress/publication subscriptions; downloads, retries and background metadata; history/bookmarks/Reading List/search; blocker setup, consent loading, scriptlet and CSS caches; JavaScript compatibility hooks; extension/userscript loading; diagnostics/network/update cadence; Spark persistence and rendering; theme/photo storage; and the branch-specific glass, tab-group and overview paths.

Existing protections remain effective: deferred WebKit configurations for dormant tabs, capped live tab counts, lazy disk previews, shared pending captures, change-only KVO publications, isolated progress state, unobserved root owners for high-frequency managers, cached scripts/Markdown, batched blocked-resource reporting, background rule conversion, bounded favicon/scriptlet/CSS caches, lazy extension runtime creation, and gated/tolerant tab maintenance. The audit did not establish another app-wide scrolling bottleneck beyond those component costs.

Follow-up profiling candidates, rather than measured regressions from this pass:

- Visited tabs keep their small in-memory captures until a memory warning; a very large session can accumulate preview memory. Tighter regular-preview eviction needs a successful-write acknowledgement and disk-read failure policy. Private previews must stay off disk.
- Tab restoration and live WebKit interaction-state capture still involve the main actor. Sleeping-state deduplication already avoids repeating most work. Large live back/forward histories need separate profiling before changing lifecycle persistence.
- Older iOS WebKit behavior, physical 120 Hz rendering, actual battery usage and background download restoration require hardware testing. Physical device `alhafez1` was not used.

## Verification

- Both **Debug-iphonesimulator** and both unsigned **Release-iphoneos** builds succeeded without Swift/compiler warnings in changed files. The existing AppIntents metadata warning reports that the app does not link AppIntents.
- `scripts/test_ios15_polyfills.sh` passed on **both** worktrees: Node 29/29, macOS JavaScriptCore 22/22, Swift CSS compatibility/sanitizer 46/46. The harness notes that AbortSignal is unavailable in its macOS JavaScriptCore engine.
- `scripts/test_performance_regressions.py` exercises extracted production Swift in isolated fixtures. Portable checks, including the additional 1,200-item Reading List ordering fixture, passed on both worktrees; the UIKit/ImageIO before/after comparison and race/orientation/legacy tests passed on iOS Simulator. The previous source is loaded from the audit backup for comparisons.
- Final app smoke checks passed on iPhone 18 Pro (Liquid Glass) and iPhone Duo inner display (main): **200-tab restore**, normal dormant-tab selection with blocker/scripts assertions, **200-tab overview**, **Split View with both local pages loaded**, and **8 MiB download with an exact file hash**. Each restore kept 200 tabs and wrote two interaction-state files.
- Both custom-photo Spark drawers were visually checked with an oversized legacy JPEG. No AI provider request was needed; the conversation is the existing local demo fixture.
- Final source diffs pass `git diff --check`; shared changed service files and `AgentDrawerView.swift` match between worktrees. Branch-specific UI and icons remain distinct.

Evidence: `build/perf106/regression-tests.json`, `Main-regression-tests.json`, `{LG,Main}-polyfills.log`, `{LG,Main}-smoke.json`, app screenshots, console logs, and build logs. An early fresh-simulator attempt stalled in dyld runtime-cache mapping and exhausted host disk space. Only obsolete generated Xcode caches were removed to recover space; final checks were rerun on the existing warm simulators. The current four branch-specific build directories and source/IPA backups were retained.

## Build outputs and backups

Original development IPAs were copied and SHA-256 checked **after the functional checks passed and before the Release rebuilds**. Backup manifest: `build/perf106/originals/ipas/manifest.json`.

Release build directories are separate:

- Liquid Glass: `build/LGReleaseDerivedData`
- Main: `build/MainReleaseDerivedData`
- Simulator: `build/SimDerivedData_LG` and `build/SimDerivedData_Main`

Final packaging metadata and checksums are recorded in `build/perf106/ipa-manifest.json` after validating the rebuilt archives. The only Desktop IPA outputs are `Prism Development.ipa` (main) and `Prism Development (LiquidGlass).ipa` (Liquid Glass). GitHub releases, `~/Desktop/Prisim.ipa`, `~/Desktop/faresprisim.ipa`, and physical device `alhafez1` were not touched. Existing Simulator app/data backups are in `build/perf106/simulator-originals`.

### Verified final archives

| Branch | Desktop output | Bytes | SHA-256 |
|---|---|---:|---|
| main | `/Users/fares/Desktop/Prism Development.ipa` | 5,805,206 | `658f71bcab97c0cf402f13bf490d14524dd0dceb611524a85965ab1a6c3b8305` |
| Liquid Glass | `/Users/fares/Desktop/Prism Development (LiquidGlass).ipa` | 6,520,904 | `f04de4f0ff048e8c8897f00751dc4d43788388be9be353a131112472e067c284` |

Both archives passed ZIP integrity, `com.alzaden.prisim` / `1.0.4 (5)`, arm64 iPhoneOS / minimum iOS 15.0, absence of app signatures/provisioning, and absence of benchmark/debug markers. The Liquid Glass binary contains the expected branch-specific favicon type; the classic binary does not. Packaging used `zip -qry -9 -X`.

The original Simulator app bundles and Documents/Library/tmp contents were restored after verification; preferences were re-imported to avoid retaining cached test settings. Test apps were left terminated. Restoration record: `build/perf106/simulator-restoration.json`.
