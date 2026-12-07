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
        case .basic: return "Network-level blocking with community ad & privacy filter lists (EasyList, EasyPrivacy, Peter Lowe)."
        case .optimal: return "Network + cosmetic hiding + tracking parameter & 3rd-party beacon protection."
        case .complete: return "Optimal + strict 3rd-party beacon & telemetry blocking."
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

    /// Detects cookie-consent banners (DuckDuckGo autoconsent) and rejects all non-essential cookies. On by default.
    @Published var autoconsentEnabled: Bool {
        didSet {
            guard autoconsentEnabled != oldValue else { return }
            UserDefaults.standard.set(autoconsentEnabled, forKey: Self.autoconsentEnabledKey)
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

    var onSettingsChanged: (() -> Void)?

    static let backgroundPlaybackKey = "ag_backgroundPlayback"
    static let autoconsentEnabledKey = "ag_autoconsentEnabled"
    static let blockPopupsKey = "ag_blockPopups"
    static let blockWebRTCKey = "ag_blockWebRTC"
    static let strictMediaPrivacyKey = "ag_strictMediaPrivacy"
    private static let ubolEnabledKey = "ag_ubolEnabled"
    private static let ubolModeKey = "ag_ubolMode"
    private static let antiFingerprintingKey = "ag_antiFingerprintingEnabled"
    /// Kept under its pre-split name so existing users keep their timezone choice.
    private static let maskTimezoneKey = "ag_maskTimezoneAndScreen"
    private static let maskScreenKey = "ag_maskScreenSize"
    private static let ubolIdentifier = "com.alzaden.prisim.ubol.v3"
    private static let logger = Logger(subsystem: "com.alzaden.prisim", category: "ContentBlocker")

    private var compiledUBOLList: WKContentRuleList?
    private var configuredControllers = Set<ObjectIdentifier>()
    private var configuredWithoutRuleList = Set<ObjectIdentifier>()
    /// Controllers whose rule lists are detached by the per-site switch (see `setRuleListsEnabled`).
    private var rulesDisabledControllers = Set<ObjectIdentifier>()
    private var compileTask: Task<WKContentRuleList?, Never>?
    /// Set when a toggle changes that only takes effect at document start; open pages are reloaded once
    /// the new scripts have been attached.
    private var reloadAfterNextApply = false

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

    /// Cookie-banner auto-reject, wired like Z-Browser's `consentScriptSource`: the bundled build initialises
    /// itself with `isMainWorld: true`, so it runs in the `.page` world (its eval rules need page globals such
    /// as `__tcfapi`). The ~480 KB bundle is injected at document start in the main frame only; frames get the
    /// tiny `AutoconsentFrames.stubScript`, which asks for the bundle only when the frame comes from a known
    /// consent-manager host, and `AutoconsentFrames.Handler` then evaluates it in that frame's `.page` world.
    /// The bundle is wrapped with the sites whose Ad & Tracker Blocker is off (`SiteContentBlocking`), so it does
    /// nothing there; the cached script is rebuilt whenever that list changes.
    private var autoconsentCache: (skip: Set<String>, source: String, script: WKUserScript)?

    /// The wrapped autoconsent source and its main-frame user script for the current per-site exceptions.
    private func autoconsentMainFrame() -> (source: String, script: WKUserScript)? {
        guard let bundle = Self.autoconsentBundle else { return nil }
        let skip = SiteContentBlocking.shared.disabledSites
        if let cache = autoconsentCache, cache.skip == skip { return (cache.source, cache.script) }
        let source = Self.consentScriptSource(bundle: bundle, skip: skip)
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        autoconsentCache = (skip, source, script)
        return (source, script)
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

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.ubolEnabledKey) == nil {
            defaults.set(true, forKey: Self.ubolEnabledKey)
        }
        if defaults.object(forKey: Self.antiFingerprintingKey) == nil {
            defaults.set(true, forKey: Self.antiFingerprintingKey)
        }
        if defaults.object(forKey: Self.maskScreenKey) == nil {
            defaults.set(true, forKey: Self.maskScreenKey)
        }
        self.ubolEnabled = defaults.bool(forKey: Self.ubolEnabledKey)
        self.antiFingerprintingEnabled = defaults.bool(forKey: Self.antiFingerprintingKey)
        self.maskScreenSize = defaults.bool(forKey: Self.maskScreenKey)
        self.maskTimezone = defaults.bool(forKey: Self.maskTimezoneKey)
        self.blockWebRTC = Self.isWebRTCBlocked
        self.strictMediaPrivacy = Self.isStrictMediaPrivacyEnabled
        self.autoconsentEnabled = defaults.object(forKey: Self.autoconsentEnabledKey) as? Bool ?? true
        self.blockPopups = Self.isBlockPopupsEnabled
        self.backgroundPlayback = Self.isBackgroundPlaybackEnabled
        if let raw = defaults.string(forKey: Self.ubolModeKey),
           let mode = UBOLFilteringMode(rawValue: raw) {
            self.ubolMode = mode
        } else {
            self.ubolMode = .optimal
        }
    }

    func invalidateAll() {
        configuredControllers.removeAll()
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
    nonisolated static func applyMediaPolicy(to config: WKWebViewConfiguration) {
        let strict = isStrictMediaPrivacyEnabled
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = !strict
        config.allowsAirPlayForMediaPlayback = !strict
    }

    func prepareAndApply(to tabs: [BrowserTab], userscripts: [WKUserScript] = []) async {
        // The host list behind the per-tab "trackers blocked" count loads lazily on the first report
        // (`BrowserTab.recordUnloadedResources`), so launch doesn't pay for it.
        if ubolEnabled && compiledUBOLList == nil {
            if let pending = compileTask {
                compiledUBOLList = await pending.value
            } else {
                let task: Task<WKContentRuleList?, Never> = Task {
                    await self.loadOrCompileRuleList(identifier: Self.ubolIdentifier, resourceName: "ubol_rules")
                }
                compileTask = task
                compiledUBOLList = await task.value
                compileTask = nil
            }
            // Controllers configured before the list finished compiling must be refreshed to pick it up.
            if compiledUBOLList != nil {
                configuredWithoutRuleList.forEach { configuredControllers.remove($0) }
                configuredWithoutRuleList.removeAll()
            }
        }

        // Drop identifiers of controllers that belonged to closed tabs. ObjectIdentifiers can be reused
        // after deallocation, so a stale entry could make a brand-new tab look "already configured".
        // `webViewConfiguration` shares the content controller with the tab's web view without creating one.
        let liveKeys = Set(tabs.map { ObjectIdentifier($0.webViewConfiguration.userContentController) })
        configuredControllers.formIntersection(liveKeys)
        configuredWithoutRuleList.formIntersection(liveKeys)
        rulesDisabledControllers.formIntersection(liveKeys)

        for tab in tabs {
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
        let controller = tab.webViewConfiguration.userContentController
        let key = ObjectIdentifier(controller)
        lastUserscripts = userscripts
        tab.contentBlocker = self
        SiteContentBlocking.shared.register(tab)
        guard !configuredControllers.contains(key) else { return }
        applyCurrentRules(to: controller, userscripts: userscripts)
        // Per-site switch: a page on a site with blocking off keeps running without the rule lists.
        if !SiteContentBlocking.shared.isBlockingEnabled(forHost: tab.currentPageHost) {
            setRuleListsEnabled(false, on: controller)
        }
        configuredControllers.insert(key)
        if ubolEnabled && compiledUBOLList == nil {
            configuredWithoutRuleList.insert(key)
        }
    }

    func applyCurrentRules(to controller: WKUserContentController, userscripts: [WKUserScript] = []) {
        controller.removeAllContentRuleLists()
        controller.removeAllUserScripts()

        controller.removeScriptMessageHandler(forName: AutoconsentFrames.handlerName, contentWorld: AutoconsentFrames.world)
        if autoconsentEnabled, let consent = autoconsentMainFrame() {
            controller.addUserScript(consent.script)
            controller.addUserScript(autoconsentFrameStubScript)
            controller.add(autoconsentFrameHandler, contentWorld: AutoconsentFrames.world, name: AutoconsentFrames.handlerName)
        }
        if backgroundPlayback {
            controller.addUserScript(backgroundPlaybackUserScript)
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            controller.addUserScript(desktopViewportUserScript)
        }

        rulesDisabledControllers.remove(ObjectIdentifier(controller))
        BlockedResourceReport.installHandler(on: controller)
        if ubolEnabled {
            if let list = compiledUBOLList {
                controller.add(list)
            }
            controller.addUserScript(BlockedResourceReport.userScript)
            if ubolMode == .optimal || ubolMode == .complete {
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
        // Website Dark Mode (Dark Reader, only when some page would get the dark look) and the geolocation pre-prompt.
        if let darkMode = WebsiteDarkMode.shared.userScript() {
            controller.addUserScript(darkMode)
        }
        GeolocationPrePrompt.install(on: controller)
    }

    /// The per-site exceptions (`SiteContentBlocking.disabledSites`) changed. Their list is baked into the autoconsent
    /// main-frame script, so every content controller needs its scripts re-attached: `reloading` tabs (about to
    /// reload) right away, the rest on the next apply pass.
    func siteExceptionsDidChange(reloading tabs: [BrowserTab]) {
        guard autoconsentEnabled, Self.autoconsentBundle != nil else { return }
        configuredControllers.removeAll()
        let userscripts = lastUserscripts
        for tab in tabs { configure(tab, userscripts: userscripts) }
        onSettingsChanged?()
    }

    /// Called by `AutoconsentFrames.Handler` when a frame from a consent-manager host asks for the autoconsent
    /// bundle: evaluates it in that frame's `.page` world (where the full script used to run at document start).
    func injectAutoconsent(into frame: WKFrameInfo, of webView: WKWebView) {
        guard autoconsentEnabled, !frame.isMainFrame,
              SiteContentBlocking.shared.isBlockingEnabled(forHost: webView.url?.host),
              let consent = autoconsentMainFrame() else { return }
        webView.evaluateJavaScript(consent.source, in: frame, in: .page, completionHandler: nil)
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
            if ubolEnabled, let list = compiledUBOLList {
                controller.add(list)
            }
        } else {
            guard !currentlyDisabled else { return }
            rulesDisabledControllers.insert(key)
            controller.removeAllContentRuleLists()
        }
    }

    private func loadOrCompileRuleList(identifier: String, resourceName: String) async -> WKContentRuleList? {
        if let cached = await lookupRuleList(identifier: identifier) {
            return cached
        }
        // The bundled list is large: read it off the main thread.
        let json: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }.value
        guard let json else {
            print("[ContentBlockerManager] Missing bundled resource: \(resourceName).json")
            return nil
        }
        return await compileRuleList(identifier: identifier, json: json)
    }

    private func lookupRuleList(identifier: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: identifier) { ruleList, _ in
                continuation.resume(returning: ruleList)
            }
        }
    }

    private func compileRuleList(identifier: String, json: String) async -> WKContentRuleList? {
        await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { ruleList, error in
                if let error {
                    Self.logger.error("Failed to compile \(identifier): \(error.localizedDescription)")
                } else {
                    Self.logger.info("Compiled \(identifier) successfully")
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
        for (const name of names) {
            try {
                const original = window[name];
                if (typeof original === 'undefined') continue;
                const stub = function() {
                    throw new DOMException('WebRTC is disabled', 'NotSupportedError');
                };
                if (original && original.prototype) {
                    stub.prototype = original.prototype;
                }
                Object.defineProperty(stub, 'name', { value: name });
                Object.defineProperty(stub, 'toString', {
                    value: function() { return 'function ' + name + '() { [native code] }'; }
                });
                // Non-configurable so page scripts can't restore the original constructor.
                Object.defineProperty(window, name, { value: stub, writable: false, configurable: false, enumerable: false });
            } catch (e) {}
        }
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
    private static let ubolPrivacyScript: String = #"""
    (function() {
        try {
            if (window === window.top && window.location.search) {
                const trackingParams = new Set([
                    'fbclid', 'gclid', 'dclid', 'gbraid', 'wbraid', 'msclkid', 'yclid',
                    'igshid', 'mc_cid', 'mc_eid', 'utm_source', 'utm_medium', 'utm_campaign',
                    'utm_term', 'utm_content', '_hsenc', '_hsmi', 'mkt_tok', 'vero_id', 'ref_src'
                ]);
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

    /// The bundled DuckDuckGo autoconsent build (Z-Browser's `autoconsent-entry.js`). It constructs and
    /// initialises AutoConsent itself (`autoAction: 'optOut'`, `isMainWorld: true`, heuristic detection on) and
    /// sends no messages anywhere, so nothing leaves the device.
    /// The raw bundle; `autoconsentMainFrame()` wraps it with the current per-site exceptions.
    nonisolated private static let autoconsentBundle: String? = {
        guard let url = Bundle.main.url(forResource: "autoconsent", withExtension: "js"),
              let bundle = try? String(contentsOf: url, encoding: .utf8) else {
            print("[ContentBlockerManager] Missing bundled resource: autoconsent.js")
            return nil
        }
        return bundle
    }()

    /// Wraps the autoconsent bundle so it does nothing on the sites in `skip` (ported from Z-Browser's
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

            // 1. Canvas Noise: a fixed +/-1 nudge on one channel of each pixel in the top-left 16x16 block,
            // derived from (session seed, origin, pixel position). Identical content always reads back
            // identically within an origin/session; the source canvas is never modified.
            try {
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
            try {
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
        stop()
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled, !webViews.isEmpty else { return }
        webViews.forEach { mediaWebViews.add($0) }
        monitorTask = Task { [weak self] in
            var quietChecks = 0
            var waited: UInt64 = 0
            while !Task.isCancelled {
                guard let self else { return }
                let playing = await self.isAnyMediaPlaying()
                if Task.isCancelled { return }
                if playing {
                    quietChecks = 0
                    self.start()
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
