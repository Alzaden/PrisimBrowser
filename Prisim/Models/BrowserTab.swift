import Combine
import Foundation
import NaturalLanguage
import QuartzCore
import Translation
import UIKit
import WebKit

/// A `WKWebView` that remembers when a finger last came down on it (Z-Browser's `MiniBrowserWebView`), so
/// redirects and app launches can be limited to ones that answer a real touch instead of page script.
final class TouchTrackingWebView: WKWebView {
    /// When a finger last came down on the page (`CACurrentMediaTime`).
    private(set) var lastTouchAt: CFTimeInterval = 0

    var hasRecentUserGesture: Bool {
        CACurrentMediaTime() - lastTouchAt < PopupBlocking.touchWindow
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches { lastTouchAt = CACurrentMediaTime() }
        return super.hitTest(point, with: event)
    }
}

/// Pop-ups and redirects a page makes on its own, without a tap (ported from Z-Browser's `PopupBlocking`).
/// WebKit already refuses `window.open` without any touch (`javaScriptCanOpenWindowsAutomatically = false`).
/// What gets through is a script that rides on a tap to open another site, and a page that sends you to another
/// site later with no tap at all. Both are stopped here.
enum PopupBlocking {
    /// A touch this recent is what the page is answering. Generous: a sign-in button may wait on the network.
    static let touchWindow: CFTimeInterval = 5
    /// A page just loaded may still be finishing its own redirect (a link shortener, a sign-in hand-off).
    static let settleTime: CFTimeInterval = 3

    /// A new window from a script, to another site, that isn't sized like a sign-in or payment window.
    /// A tapped `target=_blank` link, a window on the page's own site, a sized window and a blank window all open.
    static func blocksPopup(linkTapped: Bool, from page: URL?, to target: URL, sized: Bool) -> Bool {
        guard !linkTapped, !sized,
              let targetHost = target.host, !targetHost.isEmpty,
              let pageHost = page?.host, !pageHost.isEmpty
        else { return false }
        return !isSameSite(pageHost, targetHost)
    }

    /// A page that, once loaded and with no touch, sends the tab to another site. Loading, the app's own loads,
    /// a recent touch and the same site all go through.
    static func blocksRedirect(
        from page: URL?,
        to target: URL,
        navigationInFlight: Bool,
        pageFinishedAt: CFTimeInterval,
        lastTouchAt: CFTimeInterval,
        appLoadAt: CFTimeInterval
    ) -> Bool {
        let now = CACurrentMediaTime()
        guard !navigationInFlight,
              pageFinishedAt > 0, now - pageFinishedAt > settleTime,
              now - lastTouchAt > touchWindow,
              now - appLoadAt > touchWindow,
              let targetHost = target.host, !targetHost.isEmpty,
              let pageHost = page?.host, !pageHost.isEmpty
        else { return false }
        return !isSameSite(pageHost, targetHost)
    }

    static func isSameSite(_ a: String, _ b: String) -> Bool {
        siteKey(a) == siteKey(b)
    }

    /// Approximate registrable domain (`m.youtube.com` → `youtube.com`, `news.bbc.co.uk` → `bbc.co.uk`).
    static func siteKey(_ host: String) -> String {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        // IP addresses and short hosts are compared whole.
        if labels.count <= 2 || labels.allSatisfy({ Int($0) != nil }) { return labels.joined(separator: ".") }
        let tld = labels[labels.count - 1]
        let second = labels[labels.count - 2]
        let countryStyle = tld.count == 2 && ["co", "com", "net", "org", "gov", "ac", "edu", "ne", "or", "go", "gob"].contains(second)
        return labels.suffix(countryStyle ? 3 : 2).joined(separator: ".")
    }
}

/// A pending `alert()` / `confirm()` / `prompt()` from a page, presented natively by `BrowserView`.
struct JSDialogRequest: Identifiable {
    enum Kind {
        case alert
        case confirm
        case prompt(defaultText: String)
    }

    let id: UUID
    let kind: Kind
    let title: String
    let message: String
    /// Finishes the dialog (safe to call more than once; only the first call is delivered to WebKit).
    let respond: (_ confirmed: Bool, _ text: String?) -> Void

    var defaultText: String {
        if case .prompt(let text) = kind { return text }
        return ""
    }
}

/// Search engine used for address-bar queries, persisted as `ag_searchEngine`.
enum SearchEngine: String, CaseIterable, Identifiable {
    case google, duckDuckGo, bing, yahoo, ecosia, startpage, kagi

    static let storageKey = "ag_searchEngine"
    static let defaultEngine: SearchEngine = .google

    /// The engine currently selected in Settings (falls back to Google).
    static var current: SearchEngine {
        UserDefaults.standard.string(forKey: storageKey).flatMap(SearchEngine.init(rawValue:)) ?? defaultEngine
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .google: return "Google"
        case .duckDuckGo: return "DuckDuckGo"
        case .bing: return "Bing"
        case .yahoo: return "Yahoo"
        case .ecosia: return "Ecosia"
        case .startpage: return "Startpage"
        case .kagi: return "Kagi"
        }
    }

    private var searchBase: String {
        switch self {
        case .google: return "https://www.google.com/search?q="
        case .duckDuckGo: return "https://duckduckgo.com/?q="
        case .bing: return "https://www.bing.com/search?q="
        case .yahoo: return "https://search.yahoo.com/search?p="
        case .ecosia: return "https://www.ecosia.org/search?q="
        case .startpage: return "https://www.startpage.com/sp/search?query="
        case .kagi: return "https://kagi.com/search?q="
        }
    }

    /// Query-value-safe characters: `.urlQueryAllowed` minus the separators that would split or alter the query.
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?#")
        return set
    }()

    func searchURL(for query: String) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? query
        return URL(string: searchBase + encoded)
    }
}

extension SearchEngine {
    /// The engine's origin (`https://www.google.com`), used to pre-warm its connection.
    var origin: URL? {
        guard let url = searchURL(for: "x"), let scheme = url.scheme, let host = url.host else { return nil }
        return URL(string: "\(scheme)://\(host)")
    }
}

/// Instant address-bar lookups: when the address field gains focus, the default search engine's DNS and TLS
/// connection are warmed up so the search that follows starts without the handshake.
///
/// Two paths, because the app and WebKit's network process don't share sockets: the visible page (when it is a
/// regular http(s) document) gets a `<link rel="preconnect">` in an isolated content world, so WebKit opens the
/// connection the tab will actually use; and an ephemeral, cookie-less `HEAD` warms the system DNS cache. Each runs at
/// most once every 45 seconds per engine; Private tabs skip the app-side request.
@MainActor
enum SearchPrewarmer {
    private static var lastWarm: [String: CFTimeInterval] = [:]
    private static var world: WKContentWorld { PrisimContentWorld.helpers }

    static func warm(for tab: BrowserTab) {
        guard let origin = SearchEngine.current(isPrivate: tab.isPrivate).origin else { return }
        let key = origin.absoluteString
        let now = CACurrentMediaTime()
        if let last = lastWarm[key], now - last < 45 { return }
        lastWarm[key] = now

        if let webView = tab.liveWebView, let scheme = webView.url?.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            let js = """
            (function(o){var h=document.head||document.documentElement;if(!h)return 0;
            ['preconnect','dns-prefetch'].forEach(function(r){var l=document.createElement('link');l.rel=r;l.href=o;
            if(r==='preconnect')l.crossOrigin='anonymous';h.appendChild(l);setTimeout(function(){l.remove();},20000);});
            return 1;})(\(jsStringLiteral(key)))
            """
            webView.evaluateJavaScript(js, in: nil, in: world, completionHandler: nil)
        }
        // Private tabs only get the in-page preconnect (inside their own non-persistent data store).
        guard !tab.isPrivate else { return }
        // The shared ephemeral, cookie-less session; a short timeout, and failures are simply ignored.
        var request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "HEAD"
        PrivacyNetwork.session.dataTask(with: request).resume()
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8) else { return "''" }
        return String(json.dropFirst().dropLast())
    }
}

/// A tab's page-loading progress, published separately from `BrowserTab` so progress ticks only re-render the
/// progress bar. Small steps are coalesced: a change is published when it moves by at least 0.02, or when it
/// reaches the start (0) or end (1) of a load, which always publish.
@MainActor
final class TabProgressState: ObservableObject {
    @Published var progress: Double = 0
    /// Mirrors `BrowserTab.isLoading`, so the progress bar can finish and fade out on its own when a load ends
    /// (`didFinish`, stop, failure) instead of being removed mid-animation.
    @Published private(set) var isLoading = false

    func setLoading(_ loading: Bool) {
        guard loading != isLoading else { return }
        isLoading = loading
    }

    static let minimumStep: Double = 0.02

    func update(_ value: Double, force: Bool = false) {
        let clamped = min(1, max(0, value))
        guard clamped != progress else { return }
        if force || clamped <= 0 || clamped >= 1 || abs(clamped - progress) >= Self.minimumStep {
            progress = clamped
        }
    }
}

/// Represents a single browser tab with its own WKWebView instance (persistent or private/non-persistent).
@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id: UUID
    let isPrivate: Bool
    /// The tab's web view. Created on first access (with its delegates and KVO observers, see `makeWebView()`), so
    /// restored sleeping tabs cost no WKWebView until they're woken; dropped again by `sleep()`. Reading this always
    /// yields a web view; use `liveWebView` to look without creating one (title / URL reads never need it).
    var webView: TouchTrackingWebView {
        if let loadedWebView { return loadedWebView }
        return makeWebView()
    }
    /// The web view if one exists right now; never creates it.
    var liveWebView: TouchTrackingWebView? { loadedWebView }
    /// Backing storage for `webView`; nil while the tab has no web view (restored, or asleep).
    private var loadedWebView: TouchTrackingWebView?
    /// The configuration every web view of this tab is built from. Its content controller, preferences and website
    /// data store are the same objects the live web view uses, so rules/scripts can be attached without a web view.
    private var storedConfiguration: WKWebViewConfiguration?
    var hasWebConfiguration: Bool { storedConfiguration != nil }
    var webViewConfiguration: WKWebViewConfiguration {
        if let storedConfiguration { return storedConfiguration }
        let config = Self.makeConfiguration(isPrivate: isPrivate)
        storedConfiguration = config
        return config
    }

    private static func makeConfiguration(isPrivate: Bool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = Self.safariApplicationName
        // Loads known HSTS-preload hosts over HTTPS even when a link says http:// (iOS 14.5+).
        config.upgradeKnownHostsToHTTPS = true
        // Private tabs share one non-persistent store (dropped when the last Private tab closes), so WebKit
        // keeps one network-process session and one memory cache for Private Browsing instead of one per tab.
        config.websiteDataStore = isPrivate ? Self.sharedPrivateDataStore() : .default()
        // Proxy / Tor Relay (iOS 17+): set on the stores before the first request goes out.
        ProxyRelayManager.shared.ensureApplied()
        // Inline playback always on; PiP/AirPlay follow "Restrict Media Players" (read once — WebKit copies these at creation).
        ContentBlockerManager.applyMediaPolicy(to: config)
        // Like Safari: pinch-to-zoom works even where a page caps or disables scaling. This is also what lets
        // "Disable Input Auto-Zoom" cap the viewport at 1x (no zoom on focus) without blocking pinch.
        config.ignoresViewportScaleLimits = true
        // With pop-up blocking on, WebKit itself refuses `window.open()` calls made without a user gesture.
        config.preferences.javaScriptCanOpenWindowsAutomatically = !ContentBlockerManager.isBlockPopupsEnabled
        // WebExtensions (iOS 18.4+): one shared controller, so enabling/disabling applies to every open tab.
        // Private tabs are kept out of extensions' reach unless "Allow Extensions in Private Mode" is on. With
        // no extension switched on, the controller is left off entirely (it adds per-page work); tabs opened
        // after one is enabled get it.
        if #available(iOS 18.4, *), !isPrivate || WebExtensionManager.allowsPrivateAccess,
           WebExtensionManager.shared.hasEnabledExtensions {
            config.webExtensionController = WebExtensionManager.shared.controller
        }
        return config
    }
    /// Pinned to the Essentials bar in the tab overview (persisted for regular tabs).
    @Published var isEssential: Bool = false
    /// The Tab Group this regular tab belongs to (nil: the ungrouped "N Tabs" space). Always nil for Private tabs.
    @Published var groupID: UUID? {
        didSet { if isPrivate && groupID != nil { groupID = nil } }
    }
    /// The tab overview space (Private, the ungrouped tabs, or a Tab Group) this tab lives in.
    var space: TabSpace {
        if isPrivate { return .privateTabs }
        if let groupID { return .group(groupID) }
        return .regular
    }
    /// Hide Distracting Items: true while the user is picking page elements to hide (session-only, never saved).
    @Published var isHidingDistractions: Bool = false
    /// Elements hidden on the current page with Hide Distracting Items (reset by a reload or navigation).
    @Published var hiddenDistractionCount: Int = 0
    /// True while the tab has no loaded page (and usually no web view at all); selecting the tab wakes it.
    @Published var isSleeping: Bool = false
    /// When the tab was last shown (used to decide which tabs go to sleep).
    var lastSelectedAt: Date = Date()
    /// When the user last had this tab on screen: set when it's shown and again when it's left. Low Power Mode sleeps
    /// background tabs idle for 30 minutes; Auto-Close Tabs closes ones not visited for a day / week / month
    /// (persisted as `lastVisitedAt` by `TabSessionStore`).
    var lastActiveAt: Date = Date()
    /// App Links set to Ask: a tapped link to another site loaded in this tab, and the user may open it in its app
    /// instead (`BrowserView` shows a short-lived "Open in App" bar).
    @Published var appLinkOffer: URL?

    @Published var title: String = "New Tab"
    @Published var urlString: String = ""
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false {
        didSet { progressState.setLoading(isLoading) }
    }
    /// Loading progress lives in its own observable object so only the progress bar re-renders while a page
    /// loads (not every view observing the tab). See `TabProgressState`.
    let progressState = TabProgressState()
    /// Non-published accessor kept for existing callers; reads/writes go through `progressState`.
    /// A direct assignment always publishes (used for resets).
    var estimatedProgress: Double {
        get { progressState.progress }
        set { progressState.update(newValue, force: true) }
    }
    @Published var isDesktopMode: Bool = false
    @Published var isTranslating: Bool = false
    @Published var translatedLanguage: String?
    @Published var translateError: String?
    @Published var translationState: PageTranslationState = .idle
    @Published var isShowingOriginalTranslation: Bool = false
    @Published var isTranslationBannerDismissed: Bool = false
    @Published var detectedForeignLanguage: DetectedPageLanguage?
    private var translationSessionID: String?
    private var translationTargetCode: String?
    private var translationTargetName: String?
    private var translationSourceCode: String?
    private var translationTasks: [Task<Void, Never>] = []
    private var jsCompletedTranslationBatches = false
    private var inFlightTranslationBatches = 0
    private var translationPageHost: String?
    private var userOptedOutOfAutoTranslateURL: String?
    @Published var isLightPageBackground: Bool = false
    /// The page's sampled background; fills side safe-area strips (status column, landscape notch) beside the page.
    @Published var pageBackgroundColor: UIColor?
    /// Last captured page preview, shown in the tab overview. May be dropped on a memory warning (regular tabs
    /// reload it from disk, see `diskPreview()`).
    @Published var snapshot: UIImage?
    private var previewRead: Task<UIImage?, Never>?
    private var missingVersion: Int?

    // Only visible cards own decoded disk images. Never publish a disk read as a new capture.
    func diskPreview() async -> UIImage? {
        guard !isPrivate, snapshot == nil, missingVersion != snapshotVersion else { return nil }
        if let previewRead { return await previewRead.value }
        let version = snapshotVersion
        let read = Task { [id] in
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                TabSessionStore.loadSnapshots(for: [id]) { continuation.resume(returning: $0[id]) }
            }
        }
        previewRead = read
        let image = await read.value
        previewRead = nil
        if image == nil { missingVersion = version }
        return image
    }
    /// Bumped by `captureSnapshot` for every new preview (not when one is restored, dropped or reloaded), so
    /// `TabSessionStore` only re-encodes previews that actually changed.
    private(set) var snapshotVersion = 0
    /// HTTPS-Only Mode: the original `http://` URL whose automatic HTTPS upgrade failed to load.
    /// The browser offers to continue over HTTP (or go back) when this is set.
    @Published var httpsUpgradeFailedURL: URL?
    /// Hosts the user chose to load over plain HTTP despite HTTPS-Only Mode (this tab only, never saved).
    private var httpAllowedHosts = Set<String>()
    /// Hosts whose navigation was just upgraded to HTTPS, so a failure can offer the HTTP fallback.
    private var pendingUpgradeHosts = Set<String>()
    /// URLs recently requested with POST (or another non-GET method); see `rememberRequestMethod(of:)`.
    private var nonGETRequestURLs = Set<URL>()
    /// Page dialog (`alert` / `confirm` / `prompt`) waiting for the user. Only the frontmost tab shows one.
    @Published var pendingDialog: JSDialogRequest?
    /// A page asked to open another app (`tel:`, `mailto:`, `itms-apps:`, custom schemes); needs confirmation.
    @Published var pendingExternalURL: URL?
    /// A cross-site redirect the page attempted on its own (no recent touch); the user can open it anyway.
    @Published var blockedRedirectURL: URL?
    /// The page showing is a standalone PDF / video / audio file WebKit displays itself: `BrowserView` offers to
    /// download it (non-blocking bar). Set when that document commits, cleared by the next commit.
    @Published var mediaDownloadOffer: MediaDownloadOffer?
    /// Offer for the main-frame response being loaded; becomes `mediaDownloadOffer` once it commits.
    private var pendingMediaOffer: MediaDownloadOffer?
    /// URLs that turned out to be downloads (not pages) in this tab. They are never shown as the tab's address,
    /// saved by `TabSessionStore`, or reloaded when the tab wakes, so relaunching never starts them again.
    private var downloadOnlyURLs = Set<URL>()
    /// The address of the last document that actually committed in this tab.
    private var lastCommittedURL: URL?
    /// Set on tabs restored at launch (and by `sleep()`): their next initial load replays a saved address.
    var replaysSavedAddress = false
    /// `WKWebView.interactionState` (back/forward list + scroll position) saved when the tab's web view was
    /// released by `sleep()`; restored on wake instead of a plain reload of the saved address.
    var savedInteractionState: Any? {
        didSet { savedInteractionStateVersion &+= 1 }
    }
    /// Bumped whenever `savedInteractionState` is replaced, so `TabSessionStore` can skip re-serializing a sleeping
    /// tab's unchanged state on every save.
    private(set) var savedInteractionStateVersion = 0
    /// A restored tab whose interaction state is on disk (`TabSessionStore`), read lazily when the tab wakes.
    var hasPersistedInteractionState = false
    /// True while this background tab's media is suspended by `suspendMediaInBackground`.
    private var mediaSuspended = false
    /// True while that replayed load is in flight: if it turns out to be a download, it is dropped, not re-downloaded.
    private var isReplayingSavedAddress = false
    /// The last main-frame load failed (offline, host not found, ...): `BrowserView` shows an error panel over the
    /// page. Cleared when a page commits. See `BrowserPageError`.
    @Published var pageError: BrowserPageError?
    /// The tab shows the Favorites start page (On App Launch > Open to Favorites) until something loads in it.
    @Published var showsFavoritesPage = false
    /// CSS page zoom for this tab (1.0 = 100%). Kept across navigations in the tab, never saved.
    @Published private(set) var pageZoom: Double = 1.0
    /// Ad & Tracker Blocker: ads/trackers blocked on the current page (see `BlockedResourceReport`). Reset per document.
    @Published var blockedCount: Int = 0
    /// Hosts of the ads/trackers blocked on the current page, in the order they were first seen.
    @Published var blockedHosts: [String] = []
    /// Blocked resource URLs already counted on the current page (backs `blockedCount`).
    var blockedResourceURLs = Set<String>()
    /// Set by `ContentBlockerManager.configure`; used for the per-site Ad & Tracker Blocker switch.
    weak var contentBlocker: ContentBlockerManager?

    // Redirect blocking (see `PopupBlocking.blocksRedirect`).
    private var navigationInFlight = false
    private var pageFinishedAt: CFTimeInterval = 0
    /// When the app itself (address bar, bookmarks, fallbacks) last started a load.
    private var appLoadAt: CFTimeInterval = 0
    private var loadGeneration: UInt64 = 0
    /// Whether this is the tab currently shown on screen (maintained by `BrowserTabManager`).
    var isFrontmost: Bool = false {
        didSet {
            guard isFrontmost, !oldValue else { return }
            if needsReloadAfterCrash {
                reloadAfterCrash()
            } else if let webView = loadedWebView, webView.url != nil {
                if needsPageBackgroundSampling { syncPageBackgroundColor(webView) }
                if translationState == .idle { detectPageLanguageIfNeeded(webView) }
            }
        }
    }
    /// Set when the web content process died while the tab was in the background; reloaded once it's shown.
    private var needsReloadAfterCrash = false

    /// Page-color sampling is used for bottom-bar status styling, visible Split View pane fills and Duo safe areas.
    private var needsPageBackgroundSampling: Bool {
        let bottomBar = UserDefaults.standard.object(forKey: AppDefaults.bottomBarEnabledKey) as? Bool
            ?? AppDefaults.bottomBarEnabled
        return bottomBar || BrowsingPrefs.isIPhoneDuo || tabManager?.isSplitViewActive == true
            || BrowserChromeState.shared.isFullscreen
    }
    /// Recent web content process crashes, used to stop auto-reloading a page that keeps crashing.
    private var recentCrashes: [Date] = []
    /// When the visible tab last reloaded itself after a web content process crash (`CACurrentMediaTime`).
    private var lastCrashReloadAt: CFTimeInterval = -.infinity
    private static let crashReloadInterval: CFTimeInterval = 10

    /// Owning manager, used to open links / pop-ups in new tabs and to close the tab on `window.close()`.
    weak var tabManager: BrowserTabManager?

    /// Settings > Customization > Link Previews (touch-and-hold link previews). On by default.
    static let allowsLinkPreviewKey = "ag_allowsLinkPreview"
    static var allowsLinkPreview: Bool {
        UserDefaults.standard.object(forKey: allowsLinkPreviewKey) as? Bool ?? true
    }
    var onPageVisited: ((String, String, Bool) -> Void)?
    /// (title, url, isPrivate): the page's title arrived or changed after it finished loading.
    var onPageTitleChanged: ((String, String, Bool) -> Void)?
    weak var downloadManager: DownloadManager?
    weak var siteSettingsManager: SiteSettingsManager?

    /// Safari's version tracks the OS version, so report the same one real Safari on this device would.
    /// Matching Safari exactly keeps the browser in Safari's anonymity set; a different version would stand out.
    private static let safariVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }()
    private static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Safari/605.1.15"
    /// Appended to WebKit's own (OS-accurate) user agent so sites see the same string as Mobile Safari.
    private static let safariApplicationName = "Version/\(safariVersion) Mobile/15E148 Safari/604.1"

    private var observations: [NSKeyValueObservation] = []
    private var pendingInitialURL: URL?

    /// - Parameter deferInitialLoad: when true, the initial URL is not requested until `startInitialLoadIfNeeded()`
    ///   is called, so content blockers and userscripts can be attached before the first request goes out.
    /// - Parameter popupConfiguration: the configuration WebKit hands to `createWebViewWith` for a pop-up / `target=_blank`
    ///   link. It already carries the opener's data store, scripts and rules and must be used unchanged; WebKit then
    ///   loads the request into the returned web view itself (so `initialURL` should be nil).
    init(
        initialURL: URL? = URL(string: "https://www.google.com"),
        isPrivate: Bool = false,
        deferInitialLoad: Bool = false,
        popupConfiguration: WKWebViewConfiguration? = nil,
        id: UUID = UUID(),
        deferConfiguration: Bool = false
    ) {
        self.id = id
        self.isPrivate = isPrivate

        storedConfiguration = popupConfiguration
        if !deferConfiguration && popupConfiguration == nil {
            storedConfiguration = Self.makeConfiguration(isPrivate: isPrivate)
        }

        super.init()

        self.title = isPrivate ? "Private Tab" : "New Tab"
        // WebKit loads a pop-up into the web view returned from `createWebViewWith` right away: create it now.
        if popupConfiguration != nil { makeWebView() }
        // Lets script message handlers (geolocation pre-prompt) find the tab from its web view.
        BrowserTabRegistry.register(self)

        if let initialURL {
            self.urlString = initialURL.absoluteString
            if deferInitialLoad {
                pendingInitialURL = initialURL
            } else {
                loadPage(initialURL)
            }
        }
    }

    /// The one `WKWebsiteDataStore.nonPersistent()` every open Private tab uses (like Safari). Created on the first
    /// Private tab; `BrowserTabManager` drops it once the last Private tab closes, so the next Private session starts
    /// with no cookies, storage or cache.
    private static var privateDataStore: WKWebsiteDataStore?

    static func sharedPrivateDataStore() -> WKWebsiteDataStore {
        if let store = privateDataStore { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        privateDataStore = store
        ProxyRelayManager.shared.configure(store, isPrivate: true)
        return store
    }

    /// The shared Private store if Private Browsing is in progress (never creates one).
    static var existingSharedPrivateDataStore: WKWebsiteDataStore? { privateDataStore }

    /// Called when Private Browsing ends (no Private tab left).
    static func dropSharedPrivateDataStore() {
        if let store = privateDataStore {
            GoogleDarkTheme.clearCache(for: store)
        }
        privateDataStore = nil
    }

    /// Starts the deferred initial navigation (no-op if already started or the user navigated elsewhere).
    func startInitialLoadIfNeeded() {
        guard let url = pendingInitialURL else { return }
        pendingInitialURL = nil
        let replaying = replaysSavedAddress
        replaysSavedAddress = false
        if webView.url == nil && !webView.isLoading {
            isReplayingSavedAddress = replaying
            if restoreInteractionState(for: url) { return }
            // A saved offline page comes back from its file, not as a plain file:// request.
            if url.isFileURL, OfflinePageSaver.isWebArchive(url) {
                openOfflineArchive(url)
                return
            }
            appLoad(url)
        }
    }

    /// Instant tab wake: puts back the back/forward list and scroll position saved when the tab went to sleep (or
    /// at the last app suspension) instead of loading the address fresh. True when WebKit took the state.
    private func restoreInteractionState(for url: URL) -> Bool {
        var state = savedInteractionState
        savedInteractionState = nil
        if state == nil, hasPersistedInteractionState, !isPrivate {
            state = TabSessionStore.loadInteractionState(for: id, matching: url)
        }
        hasPersistedInteractionState = false
        guard let state else { return false }
        if showsFavoritesPage { showsFavoritesPage = false }
        appLoadAt = CACurrentMediaTime()
        webView.interactionState = state
        let restored = webView.backForwardList.currentItem != nil || webView.isLoading || webView.url != nil
        if restored {
            DiagnosticsManager.shared.record("Tab woke from saved interaction state", category: "Tabs")
        }
        return restored
    }

    /// The live web view's interaction state (for `TabSessionStore`), else the one saved when the tab slept.
    var currentInteractionState: Any? {
        if let live = loadedWebView, live.url != nil { return live.interactionState }
        return savedInteractionState
    }

    /// True when `currentInteractionState` comes from a live web view (it can change between saves).
    var hasLiveInteractionState: Bool { loadedWebView?.url != nil }

    /// The tab left the screen: suspends its media (and keeps it from starting) unless Background Audio is on and
    /// something is actually playing, which then keeps playing.
    func suspendMediaInBackground() {
        guard let wv = loadedWebView, !mediaSuspended, wv.url != nil else { return }
        let allowBackgroundAudio = contentBlocker?.backgroundPlayback ?? false
        wv.requestMediaPlaybackState { [weak self, weak wv] state in
            guard let self, let wv, !self.isFrontmost, self.loadedWebView === wv else { return }
            if allowBackgroundAudio && state == .playing { return }
            self.mediaSuspended = true
            wv.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    /// The tab is shown again: lifts the suspension from `suspendMediaInBackground`.
    func resumeMediaIfSuspended() {
        guard mediaSuspended else { return }
        mediaSuspended = false
        loadedWebView?.setAllMediaPlaybackSuspended(false, completionHandler: nil)
    }

    private func setupObservations() {
        observations = [
            // WKWebView posts KVO on the main thread, so these run synchronously on the main actor (no Task hop),
            // and each property is only assigned when it actually changed (no spurious objectWillChange).
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let t = wv.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let newTitle = t.isEmpty ? (wv.url?.host ?? (self.isPrivate ? "Private Tab" : "New Tab")) : t
                    if self.title != newTitle { self.title = newTitle }
                    // `didFinish` records the visit with whatever title WebKit had then, often none yet (the
                    // History entry fell back to the host name); a title set later updates that entry.
                    if !t.isEmpty, !self.navigationInFlight, let url = wv.url?.absoluteString {
                        self.onPageTitleChanged?(t, url, self.isPrivate)
                    }
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A URL that turned out to be a download never becomes the tab's address (or saved session).
                    if let current = wv.url, !self.isDownloadOnly(current), current.absoluteString != self.urlString {
                        let newURLString = current.absoluteString
                        self.urlString = newURLString
                        if self.navigationInFlight {
                            if self.translatedLanguage != nil { self.translatedLanguage = nil }
                            if self.translateError != nil { self.translateError = nil }
                        } else {
                            if self.userOptedOutOfAutoTranslateURL != newURLString {
                                self.userOptedOutOfAutoTranslateURL = nil
                            }
                            Task { @MainActor [weak self, weak wv] in
                                try? await Task.sleep(nanoseconds: 350_000_000)
                                guard let self, let wv,
                                      self.loadedWebView === wv,
                                      wv.url?.absoluteString == newURLString,
                                      !self.navigationInFlight else { return }
                                if self.translationSessionID != nil, !self.isShowingOriginalTranslation {
                                    wv.evaluateJavaScript(
                                        "window.__prisimTranslator && window.__prisimTranslator.rescan();",
                                        in: nil,
                                        in: PageTranslationBridge.world
                                    )
                                } else if self.translationState == .idle {
                                    self.detectPageLanguageIfNeeded(wv)
                                }
                            }
                        }
                        // YouTube changes videos in-page (no new document): pick up the new video's segments.
                        if SponsorBlock.isEnabled { SponsorBlock.refresh(in: self) }
                    }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let value = wv.canGoBack
                    if self.canGoBack != value { self.canGoBack = value }
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let value = wv.canGoForward
                    if self.canGoForward != value { self.canGoForward = value }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let value = wv.isLoading
                    if self.isLoading != value { self.isLoading = value }
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    // Coalesced: only steps >= 0.02, or the start/end of a load, are published.
                    self?.progressState.update(wv.estimatedProgress)
                }
            }
        ]
    }

    func navigate(to input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetURL: URL?
        if let shortcut = SearchShortcuts.shared.resolve(trimmed) {
            // `!bang` / custom search engine (`!w swift`, `yt cats`).
            targetURL = shortcut
        } else if let hostWithPort = Self.schemelessHostURL(trimmed) {
            // `localhost:8080/x`, `example.com:8443`: `URL(string:)` reads the host as a scheme ("localhost:").
            targetURL = hostWithPort
        } else if let direct = URL(string: trimmed), let scheme = direct.scheme, !scheme.isEmpty {
            targetURL = direct
        } else if trimmed.contains("."), !trimmed.contains(" ") {
            targetURL = URL(string: "https://\(trimmed)")
        } else {
            // Private tabs use their own engine (Settings → Search & Autocomplete → Private Search Engine).
            targetURL = SearchEngine.current(isPrivate: isPrivate).searchURL(for: trimmed)
        }

        if let targetURL {
            pendingInitialURL = nil
            isReplayingSavedAddress = false
            appLoad(targetURL)
        }
    }

    /// `host:port[/path]` or a bare `localhost[/path]` typed without a scheme → a web URL (plain HTTP for
    /// `localhost` / `*.local`, HTTPS otherwise, like other scheme-less input). `nil` for anything else.
    nonisolated static func schemelessHostURL(_ input: String) -> URL? {
        guard !input.contains(" "), !input.contains("://") else { return nil }
        let pattern = #"^([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*)(:[0-9]{1,5})?([/?#].*)?$"#
        guard let match = input.range(of: pattern, options: .regularExpression), match == input.startIndex..<input.endIndex
        else { return nil }
        let host = input.split(whereSeparator: { ":/?#".contains($0) }).first.map(String.init)?.lowercased() ?? ""
        let hasPort = input.dropFirst(host.count).first == ":"
        let isLocal = host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
        // Only inputs `URL(string:)` gets wrong: a port, or a bare `localhost` (no dot, so it would be a search).
        // A dot-less host with a port is a scheme (`tel:5551234`, `sms:12345`), not a host.
        guard isLocal || (hasPort && host.contains(".")) else { return nil }
        return URL(string: "\(isLocal ? "http" : "https")://\(input)")
    }

    /// A load the app (not the page) started; never treated as a page redirect.
    private func appLoad(_ url: URL) {
        appLoadAt = CACurrentMediaTime()
        loadPage(url)
    }

    /// Loads `url` right away when possible, or seeds Google's `PREF=f6=400` dark-theme cookie once per session/store first.
    private func loadPage(_ url: URL) {
        if showsFavoritesPage { showsFavoritesPage = false }
        loadGeneration &+= 1
        let generation = loadGeneration
        let store = webViewConfiguration.websiteDataStore
        if GoogleDarkTheme.prepareIfNeeded(for: url, store: store, isPrivate: isPrivate, completion: { [weak self] in
            guard let self, self.loadGeneration == generation, !self.isSleeping else { return }
            self.webView.load(URLRequest(url: url))
        }) {
            webView.load(URLRequest(url: url))
        }
    }

    /// HTTPS-Only fallback: load the page over plain HTTP after the user confirmed it.
    func continueOverHTTP(_ url: URL) {
        if let host = url.host?.lowercased() { httpAllowedHosts.insert(host) }
        httpsUpgradeFailedURL = nil
        pendingInitialURL = nil
        appLoad(url)
    }

    /// Follows a redirect that pop-up blocking stopped, after the user asked for it.
    func openBlockedRedirect() {
        guard let url = blockedRedirectURL else { return }
        blockedRedirectURL = nil
        appLoad(url)
    }

    // MARK: Page zoom

    func setPageZoom(_ value: Double) {
        let next = min(2.0, max(0.5, (value * 100).rounded() / 100))
        guard abs(next - pageZoom) > 0.001 else { return }
        pageZoom = next
        applyPageZoom()
    }

    /// Re-applies the zoom to the current document (after commit / finish, since a new document starts at 100%).
    private func applyPageZoom() {
        webView.evaluateJavaScript(PageZoomScript.source(for: pageZoom), completionHandler: nil)
    }

    func goBack() {
        if webView.canGoBack {
            webView.goBack()
        }
    }

    func goForward() {
        if webView.canGoForward {
            webView.goForward()
        }
    }

    func reloadOrStop() {
        if webView.isLoading {
            webView.stopLoading()
        } else {
            userOptedOutOfAutoTranslateURL = nil
            isTranslationBannerDismissed = false
            resetTranslationState()
            webView.reload()
        }
    }

    /// Desktop mode sends a whole Mac user agent, asks for the desktop content mode, and (on iPhone) rewrites the
    /// page's `<meta name="viewport">` to a 980px desktop width (`DesktopViewportScript`, keyed on that UA).
    func toggleDesktopMode() {
        isDesktopMode.toggle()
        webView.customUserAgent = isDesktopMode ? Self.desktopUserAgent : nil
        webView.configuration.defaultWebpagePreferences.preferredContentMode = isDesktopMode ? .desktop : .mobile
        if webView.url != nil {
            webView.reload()
        }
    }

    /// Width in points of the tab-overview previews; they're rendered at scale 1 (180 px wide) to keep them small.
    static let snapshotWidth: CGFloat = 180
    private final class PreviewRequest {
        weak var view: WKWebView?
        var callbacks: [() -> Void] = []
    }
    private var previewRequest: PreviewRequest?

    /// Captures a small preview of the page for the tab overview. Taken when the tab is left (tab switch), before it
    /// goes to sleep and when the Tab Switcher opens. A tab without a web view keeps its previous preview.
    func captureSnapshot(completion: (() -> Void)? = nil) {
        guard let webView = loadedWebView, webView.bounds.width > 1, webView.bounds.height > 1 else {
            completion?()
            return
        }
        // Switching away and immediately sleeping can ask for the same WebKit render twice.
        if let request = previewRequest, request.view === webView {
            if let completion { request.callbacks.append(completion) }
            return
        }
        let request = PreviewRequest()
        request.view = webView
        if let completion { request.callbacks.append(completion) }
        previewRequest = request
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(Self.snapshotWidth))
        config.afterScreenUpdates = false
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            Task { @MainActor in
                defer { request.callbacks.forEach { $0() } }
                guard let self, self.previewRequest === request else { return }
                self.previewRequest = nil
                if let image, let view = request.view, self.loadedWebView === view {
                    self.snapshot = Self.downscaledSnapshot(image)
                    // Lets `TabSessionStore` tell a new preview from the one it last wrote.
                    self.snapshotVersion &+= 1
                }
            }
        }
    }

    /// Redraws a WebKit snapshot (screen scale while on screen) at scale 1 and `snapshotWidth` points wide.
    private static func downscaledSnapshot(_ image: UIImage) -> UIImage {
        guard image.size.width > 0, image.size.height > 0 else { return image }
        let width = min(snapshotWidth, image.size.width)
        let size = CGSize(width: width, height: max(1, (image.size.height * width / image.size.width).rounded()))
        if image.scale == 1, image.size == size { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    var isTranslatedPage: Bool {
        translatedLanguage != nil
    }

    func translateInPlace(
        to languageName: String,
        bridgeMode: String = "mac",
        bridgeBaseURL: String,
        bridgeToken: String = "",
        deepseekAPIKey: String = ""
    ) {
        isTranslating = true
        translateError = nil

        Task {
            defer { isTranslating = false }

            do {
                // Undo an on-device translation first, so the AI never translates a translation.
                resetTranslationState(keepDetectedLanguage: true)
                let raw = try await webView.evaluateJavaScript(WebViewScripts.extractTextNodesScript)
                guard let jsonStr = raw as? String,
                      let data = jsonStr.data(using: .utf8),
                      let texts = try JSONSerialization.jsonObject(with: data) as? [String],
                      !texts.isEmpty else {
                    translateError = "No translatable text found on this page."
                    return
                }

                let translated: [String]
                if bridgeMode == "deepseek" {
                    let key = deepseekAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty, let dsURL = URL(string: "https://api.deepseek.com/chat/completions") else {
                        translateError = "Missing DeepSeek API key."
                        return
                    }
                    let textsData = try JSONSerialization.data(withJSONObject: texts)
                    let textsJSON = String(data: textsData, encoding: .utf8) ?? "[]"
                    let prompt = "Translate each string in this JSON array into \(languageName). Return ONLY a JSON object {\"translations\": [...]} in the exact same order and length:\n\(textsJSON)"
                    let body: [String: Any] = [
                        "model": "deepseek-flash",
                        "messages": [["role": "user", "content": prompt]],
                        "response_format": ["type": "json_object"],
                        "temperature": 0.1
                    ]
                    var req = URLRequest(url: dsURL)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 45
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (respData, resp) = try await PrivacyNetwork.session.data(for: req)
                    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        translateError = "DeepSeek error (HTTP \(http.statusCode))."
                        return
                    }
                    guard let root = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
                          let choices = root["choices"] as? [[String: Any]],
                          let msg = choices.first?["message"] as? [String: Any],
                          let content = msg["content"] as? String,
                          let contentData = content.data(using: .utf8),
                          let parsed = try JSONSerialization.jsonObject(with: contentData) as? [String: Any],
                          let arr = parsed["translations"] as? [String] else {
                        translateError = "Invalid DeepSeek translation response."
                        return
                    }
                    translated = arr
                } else {
                    var cleanedBase = bridgeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    while cleanedBase.hasSuffix("/") { cleanedBase.removeLast() }
                    if cleanedBase.hasSuffix("/step") {
                        cleanedBase = String(cleanedBase.dropLast("/step".count))
                    }
                    guard let url = URL(string: "\(cleanedBase)/translate") else {
                        translateError = "Invalid Bridge URL."
                        return
                    }

                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 50
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let trimmedToken = bridgeToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedToken.isEmpty {
                        req.setValue(trimmedToken, forHTTPHeaderField: "X-AG-Token")
                    }
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "target_language": languageName,
                        "texts": texts
                    ])

                    let (respData, resp) = try await PrivacyNetwork.session.data(for: req)
                    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        translateError = "Bridge error (HTTP \(http.statusCode))."
                        return
                    }

                    guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
                          let arr = obj["translations"] as? [String] else {
                        translateError = "Invalid translation response."
                        return
                    }
                    translated = arr
                }

                guard translated.count == texts.count else {
                    translateError = "Translation response did not match the page text (\(translated.count) of \(texts.count) items)."
                    return
                }

                var map: [String: String] = [:]
                for (orig, trans) in zip(texts, translated) {
                    map[orig] = trans
                }

                _ = try await webView.evaluateJavaScript(WebViewScripts.applyTranslationsScript(map: map))
                translatedLanguage = languageName
            } catch {
                translateError = "Translation failed: \(error.localizedDescription)"
            }
        }
    }

    func showOriginalPage() {
        userOptedOutOfAutoTranslateURL = loadedWebView?.url?.absoluteString
        resetTranslationState(keepDetectedLanguage: true)
    }

    func toggleOriginalTranslation() {
        guard case .translated = translationState else { return }
        isShowingOriginalTranslation.toggle()
        if isShowingOriginalTranslation {
            userOptedOutOfAutoTranslateURL = loadedWebView?.url?.absoluteString
        } else {
            userOptedOutOfAutoTranslateURL = nil
        }
        let flag = isShowingOriginalTranslation
        webView.evaluateJavaScript(
            "window.__prisimTranslator && window.__prisimTranslator.setShowingOriginal(\(flag ? "true" : "false"));",
            in: nil,
            in: PageTranslationBridge.world
        )
    }

    func translateToPreferredLanguage() {
        let target = PageTranslationBridge.preferredTargetLanguage()
        translatePage(targetCode: target.code, targetName: target.name)
    }

    func selectPersistentTargetLanguage(code: String, name: String) {
        UserDefaults.standard.set(code, forKey: PageTranslationBridge.targetLanguageKey)
        UserDefaults.standard.set(true, forKey: PageTranslationBridge.autoTranslateKey)
        userOptedOutOfAutoTranslateURL = nil
        translatePage(targetCode: code, targetName: name)
    }

    func resetTranslationState(keepDetectedLanguage: Bool = false) {
        for task in translationTasks { task.cancel() }
        translationTasks.removeAll()
        translationSessionID = nil
        translationTargetCode = nil
        translationTargetName = nil
        translationSourceCode = nil
        jsCompletedTranslationBatches = false
        inFlightTranslationBatches = 0
        isTranslating = false
        translatedLanguage = nil
        translateError = nil
        isShowingOriginalTranslation = false
        isTranslationBannerDismissed = false
        translationState = .idle
        if !keepDetectedLanguage {
            detectedForeignLanguage = nil
            translationPageHost = nil
        }
        if let loadedWebView {
            loadedWebView.evaluateJavaScript(
                "window.__prisimTranslator && window.__prisimTranslator.restore();",
                in: nil,
                in: PageTranslationBridge.world
            )
        }
    }

    // MARK: Instant Webpage Translation (`PageTranslationService`)

    /// Starts full-page instant translation using the isolated `PageTranslator` content world.
    func translatePage(targetCode: String, targetName: String) {
        userOptedOutOfAutoTranslateURL = nil
        isTranslationBannerDismissed = false
        resetTranslationState(keepDetectedLanguage: true)
        let sessionID = UUID().uuidString
        translationSessionID = sessionID
        translationTargetCode = targetCode
        translationTargetName = targetName
        translationSourceCode = detectedForeignLanguage?.code
        translationPageHost = webView.url?.host?.lowercased()
        translationState = .translating
        isTranslating = true

        let task = Task { @MainActor [weak self] in
            guard let self, self.translationSessionID == sessionID else { return }

            let escapedID = (try? JSONSerialization.data(withJSONObject: [sessionID]))
                .flatMap { String(data: $0, encoding: .utf8) }
                .map { String($0.dropFirst().dropLast()) } ?? "\"\(sessionID)\""
            let escapedTarget = (try? JSONSerialization.data(withJSONObject: [targetCode]))
                .flatMap { String(data: $0, encoding: .utf8) }
                .map { String($0.dropFirst().dropLast()) } ?? "\"\(targetCode)\""
            _ = try? await self.webView.evaluateJavaScript(
                "window.__prisimTranslator && window.__prisimTranslator.start(\(escapedID), \(escapedTarget));",
                in: nil,
                in: PageTranslationBridge.world
            )
        }
        translationTasks.append(task)
    }

    private func failTranslation(_ message: String) {
        for task in translationTasks { task.cancel() }
        translationTasks.removeAll()
        translationSessionID = nil
        isTranslating = false
        translatedLanguage = nil
        translateError = message
        translationState = .error(message)
        if let loadedWebView {
            loadedWebView.evaluateJavaScript(
                "window.__prisimTranslator && window.__prisimTranslator.restore();",
                in: nil,
                in: PageTranslationBridge.world
            )
        }
    }

    private func processTranslationBatch(_ items: [(id: String, text: String)], sessionID: String) {
        guard translationSessionID == sessionID, !items.isEmpty else { return }
        inFlightTranslationBatches += 1
        let targetCode = translationTargetCode ?? "en"
        let targetName = translationTargetName ?? "English"
        let sourceCode = translationSourceCode

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.translationSessionID == sessionID {
                    self.inFlightTranslationBatches = max(0, self.inFlightTranslationBatches - 1)
                    self.checkTranslationCompletionIfReady(sessionID: sessionID)
                }
            }

            do {
                let translated = try await NetworkPageTranslator().translate(batch: items, from: sourceCode, to: targetCode)
                guard !Task.isCancelled, self.translationSessionID == sessionID else { return }
                self.applyTranslatedItems(translated, sessionID: sessionID)
                self.markBatchTranslated(sourceCode: sourceCode, targetName: targetName, sessionID: sessionID)
            } catch {
                guard !Task.isCancelled, self.translationSessionID == sessionID else { return }
                self.failTranslation(error.localizedDescription)
            }
        }
        translationTasks.append(task)
    }

    private func applyTranslatedItems(_ items: [(id: String, text: String)], sessionID: String) {
        guard translationSessionID == sessionID, !items.isEmpty else { return }
        let payload = items.map { ["id": $0.id, "text": $0.text] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8),
              let idJSON = try? JSONSerialization.data(withJSONObject: [sessionID]),
              let idQuoted = String(data: idJSON, encoding: .utf8).map({ String($0.dropFirst().dropLast()) }) else { return }
        webView.evaluateJavaScript(
            "window.__prisimTranslator && window.__prisimTranslator.apply(\(idQuoted), \(json));",
            in: nil,
            in: PageTranslationBridge.world
        )
    }

    private func markBatchTranslated(sourceCode: String?, targetName: String, sessionID: String) {
        guard translationSessionID == sessionID else { return }
        translatedLanguage = targetName
        let sourceDisplay = sourceCode.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? (sourceCode ?? "Auto")
        translationState = .translated(sourceLang: sourceDisplay, targetLang: targetName)
    }

    private func checkTranslationCompletionIfReady(sessionID: String) {
        guard translationSessionID == sessionID,
              jsCompletedTranslationBatches,
              inFlightTranslationBatches == 0 else { return }
        isTranslating = false
        if case .translating = translationState {
            let targetName = translationTargetName ?? "English"
            let sourceDisplay = translationSourceCode.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? "Auto"
            translatedLanguage = targetName
            translationState = .translated(sourceLang: sourceDisplay, targetLang: targetName)
        }
    }

    fileprivate func handleTranslationScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any],
              let type = dict["type"] as? String,
              let sessionID = dict["sessionId"] as? String,
              sessionID == translationSessionID else { return }
        switch type {
        case "batch":
            guard let rawItems = dict["items"] as? [[String: Any]] else { return }
            let items: [(id: String, text: String)] = rawItems.compactMap { entry in
                guard let id = entry["id"] as? String, let text = entry["text"] as? String else { return nil }
                return (id: id, text: text)
            }
            guard !items.isEmpty else { return }
            processTranslationBatch(items, sessionID: sessionID)
        case "complete":
            jsCompletedTranslationBatches = true
            checkTranslationCompletionIfReady(sessionID: sessionID)
        default:
            break
        }
    }

    private func detectPageLanguageIfNeeded(_ webView: WKWebView, allowRetry: Bool = true) {
        guard isFrontmost,
              !showsFavoritesPage,
              let url = webView.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            detectedForeignLanguage = nil
            return
        }
        let pageURLString = url.absoluteString
        webView.evaluateJavaScript(
            "window.__prisimTranslator ? window.__prisimTranslator.sampleText() : null",
            in: nil,
            in: PageTranslationBridge.world
        ) { [weak self, weak webView] result in
            guard let self, let webView, self.loadedWebView === webView,
                  case .success(let value) = result else { return }

            let htmlLang: String?
            let sample: String
            if let dict = value as? [String: Any] {
                htmlLang = dict["lang"] as? String
                sample = (dict["text"] as? String) ?? ""
            } else if let str = value as? String {
                htmlLang = nil
                sample = str
            } else {
                htmlLang = nil
                sample = ""
            }

            if PageTranslationBridge.matchesPreferredTargetLanguage(htmlLang) {
                self.detectedForeignLanguage = nil
                return
            }

            let nonWhitespaceCount = sample.unicodeScalars.filter {
                !CharacterSet.whitespacesAndNewlines.contains($0)
            }.count
            if !PageTranslationBridge.hasExplicitHTMLLang(htmlLang), nonWhitespaceCount < 35, allowRetry {
                Task { @MainActor [weak self, weak webView] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard let self, let webView,
                          self.loadedWebView === webView,
                          webView.url?.absoluteString == pageURLString,
                          self.translationState == .idle else { return }
                    self.detectPageLanguageIfNeeded(webView, allowRetry: false)
                }
                return
            }
            let detected = PageTranslationBridge.detectLanguage(from: sample, htmlLang: htmlLang)
            self.detectedForeignLanguage = detected
            if detected != nil,
               PageTranslationBridge.isAutoTranslateEnabled,
               self.translationState == .idle,
               self.userOptedOutOfAutoTranslateURL != pageURLString {
                self.translateToPreferredLanguage()
            }
        }
    }
}

/// The text collected from one page, waiting for Apple's translation session. Each text's index is the id the
/// page script knows its text node by.
/// A standalone PDF / video / audio document the tab is showing, which the user can download (see
/// `BrowserTab.mediaDownloadOffer`).
struct MediaDownloadOffer: Identifiable, Equatable {
    enum Kind: Equatable {
        case pdf, video, audio

        init?(mimeType mime: String) {
            if mime == "application/pdf" || mime == "application/x-pdf" {
                self = .pdf
            } else if mime.hasPrefix("video/") {
                self = .video
            } else if mime.hasPrefix("audio/") {
                self = .audio
            } else {
                return nil
            }
        }

        var systemImage: String {
            switch self {
            case .pdf: return "doc.richtext"
            case .video: return "film"
            case .audio: return "music.note"
            }
        }

        var label: String {
            switch self {
            case .pdf: return "PDF"
            case .video: return "Video"
            case .audio: return "Audio"
            }
        }
    }

    let id = UUID()
    let url: URL
    let filename: String
    let kind: Kind
    /// Download tapped: the bar shows a short confirmation before it hides.
    var isStarted = false
}

extension BrowserTab: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == PageTranslationBridge.handlerName else { return }
        handleTranslationScriptMessage(message.body)
    }
}

extension BrowserTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationInFlight = true
        let newHost = webView.url?.host?.lowercased()
        let newURL = webView.url?.absoluteString
        if newHost != translationPageHost || newURL != userOptedOutOfAutoTranslateURL {
            userOptedOutOfAutoTranslateURL = nil
        }
        if translationSessionID != nil || translationState != .idle || newHost != translationPageHost {
            resetTranslationState()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navigationInFlight = false
        // Finish the loading bar right away (WebKit's own isLoading / estimatedProgress KVO can trail didFinish).
        progressState.update(1, force: true)
        pageFinishedAt = CACurrentMediaTime()
        // A page whose own scripts rewrote the root style gets the zoom back once it has settled.
        if abs(pageZoom - 1.0) > 0.001 { applyPageZoom() }
        if let url = webView.url?.absoluteString {
            let pageTitle = webView.title ?? url
            onPageVisited?(pageTitle, url, isPrivate)
        }
        #if DEBUG || PRISIM_BENCH
        PerfBench.mark("first-page-finished")
        #endif
        if isFrontmost, needsPageBackgroundSampling { syncPageBackgroundColor(webView) }
        detectPageLanguageIfNeeded(webView)
        if SponsorBlock.isEnabled { SponsorBlock.refresh(in: self) }
        // No preview here: one is taken when the tab is left, goes to sleep, or the Tab Switcher opens.
    }

    /// Re-samples the page's background after something restyled it in place (Website Dark Mode toggled live).
    func refreshPageBackgroundColor() {
        guard isFrontmost, needsPageBackgroundSampling, let webView = loadedWebView else { return }
        syncPageBackgroundColor(webView)
    }

    private func syncPageBackgroundColor(_ webView: WKWebView) {
        let js = """
        (function(){
            function parseRGBA(str) {
                if (!str || str === 'transparent') return null;
                var m = str.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);
                if (!m) return null;
                var a = m[4] !== undefined ? parseFloat(m[4]) : 1;
                if (a < 0.1) return null;
                return [parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10), a];
            }
            var c = parseRGBA(getComputedStyle(document.body).backgroundColor)
                 || parseRGBA(getComputedStyle(document.documentElement).backgroundColor);
            if (!c) {
                return [255, 255, 255, 1];
            }
            return c;
        })()
        """
        webView.evaluateJavaScript(js) { [weak self, weak webView] result, _ in
            guard let arr = result as? [NSNumber], arr.count >= 3 else { return }
            let r = CGFloat(arr[0].doubleValue) / 255.0
            let g = CGFloat(arr[1].doubleValue) / 255.0
            let b = CGFloat(arr[2].doubleValue) / 255.0
            let color = UIColor(red: r, green: g, blue: b, alpha: 1.0)
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            Task { @MainActor in
                guard let webView else { return }
                webView.backgroundColor = color
                webView.scrollView.backgroundColor = color
                webView.underPageBackgroundColor = color
                let isLight = luminance > 0.55
                if let self, self.pageBackgroundColor != color { self.pageBackgroundColor = color }
                if let self, self.isLightPageBackground != isLight { self.isLightPageBackground = isLight }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let isMainFrame = navigationAction.prisimTargetsMainFrame
        if isMainFrame {
            preferences.preferredContentMode = isDesktopMode ? .desktop : .mobile
        }
        // Read through the ObjC getter: pop-up actions can carry a nil request that would trap if bridged directly.
        guard let request = navigationAction.prisimRequest else {
            decisionHandler(.allow, preferences)
            return
        }
        rememberRequestMethod(of: request)
        if navigationAction.shouldPerformDownload {
            if isMainFrame { noteDownloadOnly(request.url) }
            // Replayable (http/https GET) downloads run on URLSession so they keep going in the background;
            // everything else (blob:, data:, POST) stays a WebKit download.
            if downloadManager?.startSessionDownload(
                request: request, suggestedFilename: nil, from: webView, isPrivate: isPrivate
            ) == true {
                decisionHandler(.cancel, preferences)
            } else {
                decisionHandler(.download, preferences)
            }
            return
        }
        // Non-web schemes (tel:, mailto:, itms-apps:, app deep links) leave the browser: never follow them
        // silently. Ask first, and with pop-up blocking on drop the ones not caused by a recent tap in the main frame.
        if let url = request.url,
           let scheme = url.scheme?.lowercased(), !Self.inBrowserSchemes.contains(scheme) {
            decisionHandler(.cancel, preferences)
            requestExternalOpen(url, isMainFrame: isMainFrame)
            return
        }
        // App Links → Universal Links (Allow, or a site the user always allows): a tapped link to another site tries
        // its app first and loads here only when no installed app claims it.
        if isMainFrame, let url = request.url, shouldTryUniversalLink(url, action: navigationAction, from: webView.url) {
            decisionHandler(.cancel, preferences)
            AppOpenerManager.openUniversalLink(url) { [weak self] opened in
                guard let self, !opened else { return }
                self.appLoad(url)
            }
            return
        }
        // A page that, once loaded and with no touch, sends the tab to another site (Z-Browser's redirect blocking).
        if ContentBlockerManager.isBlockPopupsEnabled,
           isMainFrame,
           navigationAction.navigationType == .other,
           let url = request.url,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           PopupBlocking.blocksRedirect(
               from: webView.url,
               to: url,
               navigationInFlight: navigationInFlight,
               pageFinishedAt: pageFinishedAt,
               lastTouchAt: self.webView.lastTouchAt,
               appLoadAt: appLoadAt
           ) {
            print("[BrowserTab] Blocked redirect without user gesture: \(url.host ?? "?")")
            decisionHandler(.cancel, preferences)
            if isFrontmost { blockedRedirectURL = url }
            return
        }
        // HTTPS-Only: an upgraded page that redirects straight back to HTTP can't be loaded securely.
        // Stop (instead of looping) and offer the HTTP fallback.
        if NavigationPrivacy.isHTTPSOnlyEnabled,
           isMainFrame,
           let url = request.url, url.scheme?.lowercased() == "http",
           let host = url.host?.lowercased(), pendingUpgradeHosts.remove(host) != nil {
            decisionHandler(.cancel, preferences)
            httpsUpgradeFailedURL = url
            return
        }
        // Rewrite top-level navigations *before* any request is sent: drop tracking parameters and,
        // in HTTPS-Only Mode, upgrade plain HTTP. The cleaned URL is loaded in place of the original.
        if let rewritten = privacyRewrite(for: request, isMainFrame: isMainFrame) {
            decisionHandler(.cancel, preferences)
            DispatchQueue.main.async { [weak self] in
                self?.appLoad(rewritten)
            }
            return
        }
        // Per-site switches: attach/detach the anti-adblock-wall script and the rule lists before the new
        // page's document and requests exist (the script switch can re-attach scripts, so it goes first).
        if isMainFrame {
            applySiteAntiAdblock(for: request.url)
            applySiteContentBlocking(for: request.url)
        }
        if let host = request.url?.host {
            if let siteSettingsManager, siteSettingsManager.hasExplicitConfig(forHost: host, isPrivate: isPrivate) {
                // A site's own JavaScript setting (Website Settings) always wins.
                preferences.allowsContentJavaScript = siteSettingsManager.isJavaScriptEnabled(forHost: host, isPrivate: isPrivate)
            } else if ContentBlockerManager.isDataSaverEnabled && ContentBlockerManager.isDataSaverJSDisabled {
                // Data Saver → Disable JavaScript (no per-site override).
                preferences.allowsContentJavaScript = false
            } else if let jsEnabled = siteSettingsManager?.isJavaScriptEnabled(forHost: host, isPrivate: isPrivate) {
                preferences.allowsContentJavaScript = jsEnabled
            }
        }
        // Saved offline pages (.webarchive) are shown without running their scripts.
        if isMainFrame, let url = request.url, url.isFileURL, OfflinePageSaver.isWebArchive(url) {
            preferences.allowsContentJavaScript = false
        }
        // Plain `.allow` lets iOS hand a matching http(s) link to an installed app (Universal Links), which
        // pages abuse to bounce users out of the browser. Web links stay in the tab unless App Links allows it
        // (Allow was handled above); with Ask, the tab offers "Open in App" for a tapped link to another site.
        if let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            if isMainFrame, isUserTappedCrossSiteLink(url, action: navigationAction, from: webView.url),
               AppOpenerManager.shared.universalLinkPolicy(for: url) == .ask, isFrontmost {
                appLinkOffer = url
            }
            decisionHandler(Self.allowWithoutTryingAppLink, preferences)
        } else {
            decisionHandler(.allow, preferences)
        }
    }

    /// A main-frame GET link the user just tapped, to another site than the page showing.
    private func isUserTappedCrossSiteLink(_ url: URL, action: WKNavigationAction, from page: URL?) -> Bool {
        guard action.navigationType == .linkActivated,
              (action.prisimRequest?.httpMethod ?? "GET").uppercased() == "GET",
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        guard let pageHost = page?.host, !pageHost.isEmpty else { return true }
        return !PopupBlocking.isSameSite(pageHost, host)
    }

    /// App Links allows opening this tapped link in its app (globally, or for this site).
    private func shouldTryUniversalLink(_ url: URL, action: WKNavigationAction, from page: URL?) -> Bool {
        guard !isPrivate, isUserTappedCrossSiteLink(url, action: action, from: page) else { return false }
        return AppOpenerManager.shared.universalLinkPolicy(for: url) == .allow
    }

    /// "Open in App" from the App Links bar.
    func openAppLinkOffer(always: Bool) {
        guard let url = appLinkOffer else { return }
        appLinkOffer = nil
        if always { AppOpenerManager.shared.alwaysAllow(url) }
        AppOpenerManager.openUniversalLink(url) { _ in }
    }

    /// Schemes WebKit renders itself; anything else is handed to another app.
    private static let inBrowserSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript"]

    /// WebKit's "allow, but don't open a Universal Link in its app" policy (`_WKNavigationActionPolicyAllowWithoutTryingAppLink`,
    /// `.allow + 2`). Falls back to `.allow` if the raw value is ever rejected.
    private static let allowWithoutTryingAppLink: WKNavigationActionPolicy =
        WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

    /// Queues the "Open in another app?" confirmation for the visible tab. Without a recent tap and with
    /// pop-up blocking on, the request is treated as a hijack attempt and dropped.
    private func requestExternalOpen(_ url: URL, isMainFrame: Bool = true) {
        // App Links → Deeplinks (Settings → Privacy → App Links): Don't Allow drops every app link.
        let policy = AppOpenerManager.shared.deeplinkPolicy(for: url)
        if policy == .deny {
            print("[BrowserTab] App link blocked by App Links setting: \(url.scheme ?? "")")
            return
        }
        // Like Z-Browser: a link to another app only counts from a tap, and only in the main frame.
        if ContentBlockerManager.isBlockPopupsEnabled && (!isMainFrame || !webView.hasRecentUserGesture) {
            print("[BrowserTab] Blocked external app redirect without user gesture: \(url.scheme ?? "")")
            return
        }
        guard isFrontmost, pendingExternalURL == nil, pendingDialog == nil else { return }
        // Allow (or a scheme the user always allows) opens right away; Ask confirms first.
        if policy == .allow {
            openExternalURL(url)
            return
        }
        pendingExternalURL = url
        tabManager?.focusSplitPane(containing: self)
    }

    /// Opens a confirmed external URL in the app that handles it.
    func openExternalURL(_ url: URL) {
        pendingExternalURL = nil
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    /// Recovers from a crashed web content process: reload the page that was showing.
    private func reloadAfterCrash() {
        needsReloadAfterCrash = false
        if webView.url != nil {
            webView.reload()
        } else if let url = URL(string: urlString), url.scheme != nil {
            appLoad(url)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Any open dialog belongs to the dead process.
        pendingDialog?.respond(false, nil)
        isLoading = false
        let now = Date()
        recentCrashes = recentCrashes.filter { now.timeIntervalSince($0) < 30 } + [now]
        // Only the visible tab reloads, and at most once per 10 s: a page that dies again right after reloading
        // (typically out of memory) would otherwise loop crash → reload → crash. It's then left for the user.
        let sinceLastReload = CACurrentMediaTime() - lastCrashReloadAt
        let willReload = isFrontmost && sinceLastReload >= Self.crashReloadInterval
        DiagnosticsManager.shared.recordContentProcessTermination(
            frontmost: isFrontmost, crashesInLast30s: recentCrashes.count, willReload: willReload
        )
        if isFrontmost {
            if willReload {
                lastCrashReloadAt = CACurrentMediaTime()
                reloadAfterCrash()
            } else {
                print("[BrowserTab] Web content process terminated again within 10 s; not reloading automatically.")
            }
            return
        }
        // A background tab whose process was killed (usually reclaimed for memory) goes to sleep right away: its web
        // view is dropped and it reloads from the saved address and history when it's next shown.
        sleep(capturingSnapshot: false)
        if !isSleeping { needsReloadAfterCrash = true }
    }

    /// De-AMPed / cleaned / upgraded URL for a main-frame GET navigation, or nil to let it through unchanged.
    private func privacyRewrite(for request: URLRequest, isMainFrame: Bool) -> URL? {
        guard let original = request.url,
              isMainFrame,
              (request.httpMethod ?? "GET").uppercased() == "GET" else { return nil }
        var url = original
        // De-AMP first, so the publisher URL it uncovers gets its tracking parameters stripped too.
        if let canonical = NavigationPrivacy.deAMPed(url) {
            url = canonical
        }
        if let stripped = NavigationPrivacy.strippingTrackingParameters(from: url) {
            url = stripped
        }
        if NavigationPrivacy.isHTTPSOnlyEnabled,
           let host = url.host?.lowercased(), !httpAllowedHosts.contains(host),
           let upgraded = NavigationPrivacy.httpsUpgrade(of: url) {
            pendingUpgradeHosts.insert(host)
            url = upgraded
        }
        return url == original ? nil : url
    }

    /// If an HTTPS-Only upgrade failed to connect, remember the HTTP URL so the user can choose to continue.
    private func handleProvisionalFailure(_ error: NSError) {
        guard let failing = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
                ?? (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap({ URL(string: $0) }),
              failing.scheme?.lowercased() == "https",
              let host = failing.host?.lowercased(),
              pendingUpgradeHosts.remove(host) != nil,
              var components = URLComponents(url: failing, resolvingAgainstBaseURL: false) else { return }
        components.scheme = "http"
        if components.port == 443 { components.port = nil }
        httpsUpgradeFailedURL = components.url
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A new document: its blocked-tracker count starts from zero.
        resetBlockedResources()
        // Hide Distracting Items is session-only: a new document (or a reload) shows everything again.
        if isHidingDistractions { isHidingDistractions = false }
        if hiddenDistractionCount != 0 { hiddenDistractionCount = 0 }
        if showsFavoritesPage { showsFavoritesPage = false }
        isReplayingSavedAddress = false
        if let url = webView.url {
            // A document committed, so this address is a page (even if it once served a download).
            downloadOnlyURLs.remove(url)
            lastCommittedURL = url
            if urlString != url.absoluteString { urlString = url.absoluteString }
        }
        userOptedOutOfAutoTranslateURL = nil
        isTranslationBannerDismissed = false
        if translationSessionID != nil || translationState != .idle {
            resetTranslationState()
        }
        // A standalone PDF / media document gets its Download offer; any other page drops the previous one.
        // Each `@Published` write notifies every observer even when nothing changes (nil -> nil on almost every
        // commit), so only write what actually differs.
        if mediaDownloadOffer != nil || pendingMediaOffer != nil { mediaDownloadOffer = pendingMediaOffer }
        pendingMediaOffer = nil
        if let host = webView.url?.host?.lowercased() { pendingUpgradeHosts.remove(host) }
        if blockedRedirectURL != nil { blockedRedirectURL = nil }
        if pageError != nil { pageError = nil }
        // A new document starts at 100%: this lands before the page is painted.
        if abs(pageZoom - 1.0) > 0.001 { applyPageZoom() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let replaying = navigationResponse.isForMainFrame && isReplayingSavedAddress
        if navigationResponse.isForMainFrame {
            isReplayingSavedAddress = false
            pendingMediaOffer = mediaOffer(for: navigationResponse)
        }
        if !navigationResponse.canShowMIMEType {
            if navigationResponse.isForMainFrame { noteDownloadOnly(navigationResponse.response.url) }
            if replaying {
                // A restored / woken tab whose saved address is a file (saved by an older version): the file was
                // already downloaded when it was first opened, so don't fetch it all over again.
                print("[BrowserTab] Skipped re-downloading a restored tab's address.")
                decisionHandler(.cancel)
                return
            }
            // A response to a GET is fetched again on URLSession (background session for regular tabs, ephemeral for
            // Private ones); the response to a POST can't be replayed, so WebKit downloads that one.
            if let url = navigationResponse.response.url,
               !nonGETRequestURLs.contains(url),
               downloadManager?.startSessionDownload(
                   request: URLRequest(url: url),
                   suggestedFilename: navigationResponse.response.suggestedFilename,
                   from: webView,
                   isPrivate: isPrivate
               ) == true {
                decisionHandler(.cancel)
            } else {
                decisionHandler(.download)
            }
            return
        }
        decisionHandler(.allow)
    }

    /// Notes which URLs were last requested with a method other than GET (form posts), so their responses are never
    /// replayed as a GET for a download. A later GET of the same URL clears the mark.
    private func rememberRequestMethod(of request: URLRequest) {
        guard let url = request.url else { return }
        if (request.httpMethod ?? "GET").uppercased() == "GET" {
            nonGETRequestURLs.remove(url)
        } else {
            if nonGETRequestURLs.count >= 32 { nonGETRequestURLs.removeAll() }
            nonGETRequestURLs.insert(url)
        }
    }

    /// Remembers that `url` is a download, not a page, and takes it off the address bar (and so out of the saved
    /// tabs): the tab keeps showing its last real page, or is blank if it never had one.
    private func noteDownloadOnly(_ url: URL?) {
        guard let url else { return }
        if downloadOnlyURLs.count >= 32 { downloadOnlyURLs.removeAll() }
        downloadOnlyURLs.insert(url)
        // After WebKit has processed the cancelled / diverted navigation (it may restore its own `url`).
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = URL(string: self.urlString), self.isDownloadOnly(current) else { return }
            let fallback = self.liveWebView?.url.flatMap { self.isDownloadOnly($0) ? nil : $0 } ?? self.lastCommittedURL
            self.urlString = fallback?.absoluteString ?? ""
            if fallback == nil, self.title == current.host || self.title == current.absoluteString {
                self.title = self.isPrivate ? "Private Tab" : "New Tab"
            }
        }
    }

    func isDownloadOnly(_ url: URL) -> Bool {
        downloadOnlyURLs.contains(url)
    }

    /// The Download offer for a main-frame response WebKit will display itself: a PDF, or a standalone video /
    /// audio file. Nil for HTML and everything else (embedded media never reaches this: it isn't a main-frame
    /// navigation), and for responses to form posts, which can't be fetched again.
    private func mediaOffer(for response: WKNavigationResponse) -> MediaDownloadOffer? {
        guard response.isForMainFrame, response.canShowMIMEType,
              let url = response.response.url,
              let scheme = url.scheme?.lowercased(), ["http", "https", "blob", "data"].contains(scheme),
              !nonGETRequestURLs.contains(url),
              let mime = response.response.mimeType?.lowercased(),
              let kind = MediaDownloadOffer.Kind(mimeType: mime) else { return nil }
        let raw = response.response.suggestedFilename ?? url.lastPathComponent
        return MediaDownloadOffer(url: url, filename: DownloadManager.sanitizedFilename(raw), kind: kind)
    }

    /// Downloads the PDF / media file this tab is showing (from `mediaDownloadOffer`).
    func downloadOfferedMedia() {
        guard var offer = mediaDownloadOffer, !offer.isStarted, let downloadManager else { return }
        let request = URLRequest(url: offer.url)
        let started = downloadManager.startSessionDownload(
            request: request, suggestedFilename: offer.filename, from: webView, isPrivate: isPrivate
        )
        if !started {
            // blob: / data: documents: WebKit downloads those itself.
            let filename = offer.filename
            let isPrivate = isPrivate
            webView.startDownload(using: request) { [weak downloadManager] download in
                downloadManager?.track(download, suggestedFilename: filename, isPrivate: isPrivate)
            }
        }
        offer.isStarted = true
        mediaDownloadOffer = offer
        // The bar confirms briefly, then gets out of the way.
        let offerID = offer.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.mediaDownloadOffer?.id == offerID { self?.mediaDownloadOffer = nil }
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        let suggested = navigationAction.prisimRequest?.url?.lastPathComponent ?? "download"
        downloadManager?.track(download, suggestedFilename: suggested, isPrivate: isPrivate)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        let suggested = navigationResponse.response.suggestedFilename ?? navigationResponse.response.url?.lastPathComponent ?? "download"
        downloadManager?.track(download, suggestedFilename: suggested, isPrivate: isPrivate)
    }

    /// Host to strip from a WebKit error description before it's logged (never logged itself).
    private func diagnosticsHost(of webView: WKWebView) -> String? {
        webView.url?.host ?? URL(string: urlString)?.host
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationInFlight = false
        let nsError = error as NSError
        DiagnosticsManager.shared.recordNavigationFailure(error, provisional: false, pageHost: diagnosticsHost(of: webView))
        if nsError.code != NSURLErrorCancelled {
            print("[BrowserTab] Navigation failed: \(error.localizedDescription)")
            if let failure = BrowserPageError.forLoadFailure(error) { pageError = failure }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationInFlight = false
        let nsError = error as NSError
        DiagnosticsManager.shared.recordNavigationFailure(error, provisional: true, pageHost: diagnosticsHost(of: webView))
        if nsError.code != NSURLErrorCancelled {
            print("[BrowserTab] Provisional navigation failed: \(error.localizedDescription)")
            let fallbackBefore = httpsUpgradeFailedURL
            handleProvisionalFailure(nsError)
            // An HTTPS-Only upgrade that failed gets its own "Continue with HTTP" alert instead of the error panel.
            if httpsUpgradeFailedURL == fallbackBefore || httpsUpgradeFailedURL == nil,
               let failure = BrowserPageError.forLoadFailure(error) {
                pageError = failure
            }
        }
    }
}

extension BrowserTab: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Pop-up actions are where WebKit hands out nil requests / source frames: read them nil-safely.
        let requestURL = navigationAction.prisimRequest?.url
        if let host = webView.url?.host ?? requestURL?.host ?? navigationAction.prisimSourceFrame?.prisimRequest?.url?.host,
           siteSettingsManager?.allowsPopups(forHost: host, isPrivate: isPrivate) == false {
            return nil
        }
        guard navigationAction.targetFrame == nil else { return nil }
        // WebKit already refuses `window.open` without a touch. Of the rest, a script window to another site that
        // isn't a tapped link or a sized (sign-in / payment) window is blocked, as in Z-Browser.
        if ContentBlockerManager.isBlockPopupsEnabled,
           let url = requestURL,
           PopupBlocking.blocksPopup(
               linkTapped: navigationAction.navigationType == .linkActivated,
               from: webView.url,
               to: url,
               sized: windowFeatures.width != nil || windowFeatures.height != nil
           ) {
            print("[BrowserTab] Blocked cross-site script pop-up: \(url.host ?? "?")")
            return nil
        }
        // A pop-up aimed at another app never opens it by itself; the usual confirmation decides.
        if let url = requestURL,
           let scheme = url.scheme?.lowercased(), !Self.inBrowserSchemes.contains(scheme) {
            requestExternalOpen(url)
            return nil
        }
        // Open in a real new tab (same private/regular kind). Returning the new web view keeps `window.opener`
        // working for sign-in pop-ups; WebKit loads the request into it.
        if let manager = tabManager {
            return manager.openPopupTab(
                configuration: configuration, request: navigationAction.prisimRequest ?? URLRequest(url: URL(string: "about:blank")!),
                openedBy: self
            )
        }
        if let request = navigationAction.prisimRequest { webView.load(request) }
        return nil
    }

    // MARK: window.close()

    func webViewDidClose(_ webView: WKWebView) {
        // `BrowserTabManager.closeTab` swaps in a fresh tab if this was the last one.
        tabManager?.closeTab(self)
    }

    // MARK: JavaScript dialogs

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        presentDialog(.alert, message: message, frame: frame) { _, _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        presentDialog(.confirm, message: message, frame: frame) { confirmed, _ in completionHandler(confirmed) }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        presentDialog(.prompt(defaultText: defaultText ?? ""), message: prompt, frame: frame) { confirmed, text in
            completionHandler(confirmed ? (text ?? "") : nil)
        }
    }

    /// Publishes a dialog for `BrowserView`. Background tabs, or a second dialog while one is open,
    /// are answered immediately as "cancelled" so the page never hangs waiting.
    private func presentDialog(
        _ kind: JSDialogRequest.Kind,
        message: String,
        frame: WKFrameInfo,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard isFrontmost, webView.window != nil, pendingDialog == nil, pendingExternalURL == nil else {
            completion(false, nil)
            return
        }
        let host = frame.securityOrigin.host
        let id = UUID()
        var finished = false
        pendingDialog = JSDialogRequest(
            id: id,
            kind: kind,
            title: host.isEmpty ? "This page says" : "\(host) says",
            message: message
        ) { [weak self] confirmed, text in
            guard !finished else { return }
            finished = true
            if self?.pendingDialog?.id == id { self?.pendingDialog = nil }
            completion(confirmed, text)
        }
        // The alert is shown for the focused tab: a dialog from the other Split View pane brings focus to it.
        tabManager?.focusSplitPane(containing: self)
    }

    /// Cancels an open page dialog (used when the tab closes).
    func dismissPendingDialog() {
        pendingDialog?.respond(false, nil)
        pendingExternalURL = nil
    }

    // MARK: Link context menu

    func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
    ) {
        // Like Z-Browser: only http(s) links get our actions; anything else (images, mailto:, tel:) keeps
        // WebKit's own default menu untouched.
        guard let url = elementInfo.linkURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            completionHandler(nil)
            return
        }
        let isPrivate = self.isPrivate
        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] suggested in
            // Settings → Tabs & Gestures → Open Links: switch to the new tab, or leave it in the background.
            let background = BrowsingPrefs.openLinksInBackground
            let openTab = UIAction(
                title: background ? "Open in Background" : "Open in New Tab",
                image: UIImage(systemName: "plus.square.on.square")
            ) { _ in
                self?.tabManager?.openTab(url: url, isPrivate: isPrivate, openedBy: self, inBackground: background)
            }
            let openPrivate = UIAction(title: "Open in Private Tab", image: UIImage(systemName: "hand.raised")) { _ in
                self?.tabManager?.openTab(url: url, isPrivate: true, openedBy: self)
            }
            // Split View: the link opens in the other pane, next to this page (same browsing mode).
            let openSplit = UIAction(title: "Open in Split View", image: UIImage(systemName: "rectangle.split.1x2")) { _ in
                guard let self else { return }
                self.tabManager?.openSplitViewWithNewTab(url: url, openedBy: self)
            }
            let copy = UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in
                SecurePasteboard.copyLink(url.absoluteString)
            }
            // Pages never open apps by themselves (Universal Links are suppressed in `decidePolicyFor`), so the
            // user can ask for the app here: iOS opens the link only in an app that claims it.
            let openInApp = UIAction(title: "Open in App", image: UIImage(systemName: "arrow.up.forward.app")) { _ in
                UIApplication.shared.open(url, options: [.universalLinksOnly: true], completionHandler: nil)
            }
            // WebKit's own copy writes to the regular (synced, non-expiring) pasteboard; ours replaces it.
            // Filtered recursively, since WebKit may group its actions in inline sub-menus.
            let webKitActions = Self.removingWebKitCopy(from: suggested)
            // Settings → Customization → Split View off: no Split View entry.
            var children: [UIMenuElement] = BrowsingPrefs.isSplitViewEnabled
                ? [openTab, openPrivate, openSplit, copy, openInApp]
                : [openTab, openPrivate, copy, openInApp]
            if !webKitActions.isEmpty {
                children.append(UIMenu(title: "", options: .displayInline, children: webKitActions))
            }
            return UIMenu(title: url.host ?? "", children: children)
        })
    }

    private static func removingWebKitCopy(from elements: [UIMenuElement]) -> [UIMenuElement] {
        elements.compactMap { element in
            if let action = element as? UIAction {
                return action.identifier.rawValue == "WKElementActionTypeCopy" ? nil : action
            }
            if let menu = element as? UIMenu {
                let children = removingWebKitCopy(from: menu.children)
                return children.isEmpty ? nil : menu.replacingChildren(children)
            }
            return element
        }
    }

    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        siteSettingsManager?.decision(forHost: origin.host, type: type, isPrivate: isPrivate) ?? .prompt
    }
}

// MARK: - Sleeping tabs

extension BrowserTab {
    /// Puts a background tab to sleep: takes a preview (unless `capturingSnapshot` is false, e.g. on a memory
    /// warning), then drops its web view entirely, so the page's web content process and the WKWebView go away.
    /// The next use of `webView` (on `wake()`) builds a fresh one from `webViewConfiguration` (same content rules,
    /// userscripts and website data store) and loads the saved address again. A tab under agent control
    /// (`BrowserTabManager.keepsTabAwake`) stays awake.
    func sleep(capturingSnapshot: Bool = true, completion: (() -> Void)? = nil) {
        var pending = false
        defer { if !pending { completion?() } }
        guard !isSleeping, !isFrontmost, tabManager?.keepsTabAwake?(self) != true,
              tabManager?.isInSplitPair(id) != true else { return }
        if loadedWebView?.url == nil {
            // Never loaded (e.g. a restored tab): nothing to release but a blank web view; keep its load deferred.
            if pendingInitialURL != nil && !(loadedWebView?.isLoading ?? false) {
                if loadedWebView != nil { releaseWebView() } else { isSleeping = true }
            }
            return
        }
        if capturingSnapshot {
            pending = true
            captureSnapshot { [weak self, weak original = loadedWebView] in
                defer { completion?() }
                guard let self, let original, self.loadedWebView === original,
                      self.tabManager?.keepsTabAwake?(self) != true else { return }
                self.releaseWebView()
            }
        } else {
            releaseWebView()
        }
    }

    /// Wakes a sleeping tab (called when it's selected): starts loading its saved address.
    func wake() {
        lastSelectedAt = Date()
        lastActiveAt = Date()
        guard isSleeping else { return }
        isSleeping = false
        startInitialLoadIfNeeded()
    }

    /// The address to restore / persist: the live page's, else the saved one. Never creates a web view.
    /// Addresses that turned out to be downloads are skipped (falling back to the last real page), so a saved or
    /// sleeping tab never starts a download again when it's restored or woken.
    var restorableURL: URL? {
        if let url = loadedWebView?.url, !isDownloadOnly(url) { return url }
        if let url = pendingInitialURL, !isDownloadOnly(url) { return url }
        if let url = URL(string: urlString), !isDownloadOnly(url) { return url }
        if let url = lastCommittedURL, !isDownloadOnly(url) { return url }
        return nil
    }

    /// Builds the tab's web view from `webViewConfiguration`, wires its delegates and installs the KVO observers.
    /// Called lazily by `webView` (first use, or the first use after `sleep()`), and right away for pop-ups.
    @discardableResult
    private func makeWebView() -> TouchTrackingWebView {
        // A never-opened restored tab needs the latest rules before WebKit copies the configuration.
        if !hasWebConfiguration { tabManager?.tabConfigurator?(self) }
        let wv = TouchTrackingWebView(frame: .zero, configuration: webViewConfiguration)
        // Settings → Tabs & Gestures → Edge Swipe (back / forward).
        wv.allowsBackForwardNavigationGestures = BrowsingPrefs.edgeSwipeEnabled
        wv.allowsLinkPreview = Self.allowsLinkPreview
        wv.isOpaque = true
        // Follow the system light/dark appearance until the page reports its own background colour.
        wv.backgroundColor = .systemBackground
        wv.underPageBackgroundColor = .systemBackground
        wv.scrollView.backgroundColor = .systemBackground
        if isPrivate { wv.overrideUserInterfaceStyle = .dark }
        if isDesktopMode { wv.customUserAgent = Self.desktopUserAgent }
        loadedWebView = wv
        wv.navigationDelegate = self
        wv.uiDelegate = self
        let ucc = wv.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: PageTranslationBridge.handlerName, contentWorld: PageTranslationBridge.world)
        ucc.add(PageTranslationBridge.WeakScriptMessageHandler(target: self), contentWorld: PageTranslationBridge.world, name: PageTranslationBridge.handlerName)
        setupObservations()
        return wv
    }

    private func releaseWebView() {
        // The tab may have been selected (or slept) while the preview was being taken.
        guard !isSleeping, !isFrontmost, tabManager?.isInSplitPair(id) != true, let old = loadedWebView else { return }
        loadGeneration &+= 1
        resetTranslationState()
        old.configuration.userContentController.removeScriptMessageHandler(
            forName: PageTranslationBridge.handlerName,
            contentWorld: PageTranslationBridge.world
        )
        appLinkOffer = nil
        let savedURL = restorableURL
        // Back/forward history + scroll offset, so `wake()` restores the page without starting over.
        if old.url != nil { savedInteractionState = old.interactionState }
        mediaSuspended = false
        dismissPendingDialog()
        old.stopLoading()
        observations.forEach { $0.invalidate() }
        observations = []
        old.navigationDelegate = nil
        old.uiDelegate = nil
        old.removeFromSuperview()
        // No placeholder: the next use of `webView` creates a fresh one (see `makeWebView()`).
        loadedWebView = nil

        navigationInFlight = false
        pageFinishedAt = 0
        needsReloadAfterCrash = false
        canGoBack = false
        canGoForward = false
        isLoading = false
        estimatedProgress = 0
        isTranslating = false
        translatedLanguage = nil
        translateError = nil
        isHidingDistractions = false
        hiddenDistractionCount = 0
        pendingInitialURL = savedURL
        replaysSavedAddress = savedURL != nil
        isSleeping = true
        // Views host `tab.webView` per tab without observing each tab; have them pick up the new instance.
        tabManager?.objectWillChange.send()
    }
}

/// Manages open regular and private browser tabs and active tab selection.
@MainActor
final class BrowserTabManager: ObservableObject {
    /// Saves the open regular tabs (`TabPersistence.swift`).
    let sessionStore = TabSessionStore()
    /// Devices with about 3 GB of RAM or less (iPhone 8 Plus / X / XR, …): `physicalMemory` reports a little under
    /// the marketed size, so 3.5 GB separates them from 4 GB models.
    static let isLowMemoryDevice: Bool = {
        #if DEBUG || PRISIM_BENCH
        // `-AGSimulateLowMemory YES` (benchmarks): the ~3 GB budget on a Simulator / larger device.
        if UserDefaults.standard.bool(forKey: "AGSimulateLowMemory") { return true }
        #endif
        return ProcessInfo.processInfo.physicalMemory <= 3_500_000_000
    }()
    /// Most recently shown tabs (the visible one included) that keep a live web view; older ones sleep.
    /// 2 on ~3 GB devices, 4 on devices with 4 GB of RAM or less, 6 otherwise.
    static let liveTabLimit: Int = {
        let memory = ProcessInfo.processInfo.physicalMemory
        if isLowMemoryDevice { return 2 }
        return memory <= 4 * 1024 * 1024 * 1024 ? 4 : 6
    }()

    /// Tabs that must not be put to sleep right now (the tab Spark's Browser Use is driving). Set by `BrowserView`.
    var keepsTabAwake: ((BrowserTab) -> Bool)?
    private var memoryWarningObserver: NSObjectProtocol?
    private var offlineArchiveObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    /// Low Power Mode / Auto-Close Tabs check every 5 minutes while the app is in use (a timer that does nothing
    /// when both are off; iOS suspends it with the app).
    private var maintenanceTimer: Timer?
    private var drainingIdleTabs = false
    private var startedLaunchLoads = false

    /// A closed regular tab that can be reopened (Shake to Undo, "Reopen Closed Tab"). Private tabs are never kept.
    struct ClosedTab {
        let url: URL
        let title: String
        let index: Int
        let interactionState: Any?
        /// The Tab Group it was in (nil: ungrouped), so Reopen Closed Tab puts it back there.
        var groupID: UUID? = nil
    }

    /// Most recently closed last; capped at `closedTabLimit`.
    @Published private(set) var recentlyClosedTabs: [ClosedTab] = []
    static let closedTabLimit = 10

    /// Set when a tab the user opened (New Tab) should focus the address bar (Show Keyboard on New Tab).
    @Published var pendingAddressFocus = false

    // MARK: Split View (Duo)

    /// The two halves of Split View: top / left (`primary`) and bottom / right (`secondary`).
    enum SplitPane: Equatable { case primary, secondary }

    /// The paired tabs while Split View is open (both nil otherwise). Session-only, never saved.
    @Published private(set) var splitPrimaryTabID: UUID?
    @Published private(set) var splitSecondaryTabID: UUID?
    /// The pane the address bar and toolbar control. Always the pane holding `activeTabID`.
    @Published private(set) var focusedSplitPane: SplitPane = .primary
    /// Share of the space given to the primary pane.
    @Published var splitRatio: CGFloat = 0.5 {
        didSet {
            let clamped = Self.clampSplitRatio(splitRatio)
            if clamped != splitRatio { splitRatio = clamped }
        }
    }
    static let splitRatioRange: ClosedRange<CGFloat> = 0.25...0.75

    @Published private(set) var tabs: [BrowserTab] = [] {
        didSet {
            // A paired tab that's gone (closed, auto-closed, Close All) ends Split View.
            if isSplitViewActive, !(splitPrimaryTab != nil && splitSecondaryTab != nil) { clearSplitState() }
            // The selection moved to a tab before it joined `tabs`: it takes the focused pane now (or ends Split View
            // if it's of the other kind), so the chrome never controls a tab that isn't on screen.
            if isSplitViewActive, !isInSplitPair(activeTabID) { syncSplitPairWithActiveTab(leaving: activeTabID) }
            refreshFrontmost()
            if oldValue.contains(where: \.isPrivate) && !tabs.contains(where: \.isPrivate) {
                // The last Private tab closed: the shared non-persistent store (cookies, storage, cache) goes with it.
                BrowserTab.dropSharedPrivateDataStore()
                onPrivateBrowsingEnded?()
            }
            activeTab.wake()
            if isSplitViewActive { [splitPrimaryTab, splitSecondaryTab].forEach { $0?.wake() } }
            sessionStore.observe(tabs, manager: self)
            sessionStore.scheduleSave(for: self)
            WebExtensionManager.shared.tabsDidChange(from: oldValue, to: tabs)
        }
    }

    /// Tab Groups (Safari-style named spaces of regular tabs), in display order. Saved with the open tabs.
    @Published private(set) var tabGroups: [TabGroup] = [] {
        didSet { sessionStore.scheduleSave(for: self) }
    }

    /// Called once the last Private tab has closed (Close All in the tab overview, or closing tabs one by one),
    /// so private chats, downloads and site settings can be wiped.
    var onPrivateBrowsingEnded: (() -> Void)?
    @Published var activeTabID: UUID {
        didSet {
            guard activeTabID != oldValue else {
                refreshFrontmost()
                return
            }
            syncSplitPairWithActiveTab(leaving: oldValue)
            refreshFrontmost()
            // Preview of the tab being left, taken while its page is still in the window (only the active tab's
            // web view is mounted, so it's about to leave the view hierarchy). The other Split View pane stays
            // on screen, so it keeps playing and needs no preview.
            if let left = tabs.first(where: { $0.id == oldValue }), !isInSplitPair(left.id) {
                left.lastActiveAt = Date()
                left.appLinkOffer = nil
                left.captureSnapshot()
                left.suspendMediaInBackground()
            }
            if let tab = tabs.first(where: { $0.id == activeTabID }) {
                tab.resumeMediaIfSuspended()
                tab.wake()
            }
            WebExtensionManager.shared.activeTabDidChange(from: oldValue, to: activeTabID)
            sleepIdleTabs()
            sessionStore.scheduleSave(for: self)
        }
    }

    /// Keeps only the `liveTabLimit` most recently shown tabs awake. Both Split View panes always count as shown,
    /// so on ~3 GB devices (`liveTabLimit == 2`) every other tab sleeps while Split View is open.
    func sleepIdleTabs() {
        let awake = tabs
            .filter { !$0.isSleeping && !isOnScreen($0.id) }
            .sorted { $0.lastSelectedAt > $1.lastSelectedAt }
        for tab in awake.dropFirst(max(0, Self.liveTabLimit - onScreenTabIDs.count)) { tab.sleep() }
    }

    /// Memory warning: only the visible tab and the most recently shown other one stay live (on ~3 GB devices, only
    /// the visible tab; no previews are taken for the rest), and the decoded previews of the other tabs are dropped
    /// once they're safely on disk; they're read back lazily (`diskPreview()`) when the Tab Switcher opens.
    func handleMemoryWarning() {
        let others = tabs
            .filter { !$0.isSleeping && !isOnScreen($0.id) }
            .sorted { $0.lastSelectedAt > $1.lastSelectedAt }
        let keep = Self.isLowMemoryDevice || isSplitViewActive ? 0 : 1
        let sleeping = others.dropFirst(keep)
        for tab in sleeping { tab.sleep(capturingSnapshot: false) }
        if !sleeping.isEmpty {
            DiagnosticsManager.shared.record(
                "Memory warning: put \(sleeping.count) background tab(s) to sleep", level: .warning, category: "Tabs"
            )
        }
        sessionStore.dropPersistedSnapshots(of: tabs.filter { !isOnScreen($0.id) }, manager: self)
    }

    /// Downloads → Open on a saved `.webarchive`: shown offline in the visible tab.
    private func observeOfflineArchiveRequests() {
        offlineArchiveObserver = NotificationCenter.default.addObserver(
            forName: OfflinePageSaver.openArchiveNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let url = note.object as? URL else { return }
            MainActor.assumeIsolated { self?.activeTab.openOfflineArchive(url) }
        }
    }

    private func observeMemoryWarnings() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    /// Every tab on screen is frontmost: the visible tab, or both Split View panes (so neither is ever slept).
    private func refreshFrontmost() {
        for tab in tabs { tab.isFrontmost = isOnScreen(tab.id) }
    }

    /// Called synchronously for every newly created tab before its first navigation starts
    /// (wires delegates/callbacks and attaches content rules + userscripts).
    var tabConfigurator: ((BrowserTab) -> Void)?

    init() {
        // Reopen the regular tabs from the last session: every one starts asleep except the selected one.
        // All loads are deferred until the browser has attached rules/scripts (see `startPendingLoads`).
        // Private tabs are never saved, so launch always starts in regular browsing.
        // "On App Launch" (`StartupBehavior`) decides which tab is shown first and what it loads.
        let behavior = StartupBehavior.current
        if let restored = TabSessionStore.restoreTabs(behavior: behavior) {
            var restoredTabs = restored.tabs
            var activeID = restored.activeID
            if behavior == .newTab || behavior == .favorites {
                // Keep the saved tabs asleep and focus a fresh tab at the end (Favorites: an empty tab, no website).
                restoredTabs.forEach { $0.isSleeping = true }
                let fresh = behavior == .favorites
                    ? Self.makeFavoritesTab()
                    : BrowserTab(isPrivate: false, deferInitialLoad: true)
                restoredTabs.append(fresh)
                activeID = fresh.id
            }
            self.tabGroups = restored.groups
            self.tabs = restoredTabs
            self.activeTabID = activeID
            for tab in restoredTabs {
                tab.tabManager = self
                tab.isFrontmost = (tab.id == activeID)
            }
            sessionStore.noteRestored(restored.tabs)
            WebExtensionManager.shared.attach(tabManager: self)
            observeMemoryWarnings()
            observeOfflineArchiveRequests()
            startMaintenance()
            return
        }
        let firstTab = behavior == .favorites
            ? Self.makeFavoritesTab()
            : BrowserTab(isPrivate: false, deferInitialLoad: true)
        self.tabs = [firstTab]
        self.activeTabID = firstTab.id
        firstTab.isFrontmost = true
        firstTab.tabManager = self
        WebExtensionManager.shared.attach(tabManager: self)
        observeMemoryWarnings()
        observeOfflineArchiveRequests()
        startMaintenance()
    }

    /// A blank regular tab that shows the Favorites start page (`FavoritesStartView`) instead of loading a website.
    /// It has no address, so it isn't saved; picking a favorite or typing an address loads in it.
    private static func makeFavoritesTab() -> BrowserTab {
        let tab = BrowserTab(initialURL: nil, isPrivate: false, deferInitialLoad: true)
        tab.showsFavoritesPage = true
        return tab
    }

    // MARK: Split View (Duo)

    static func clampSplitRatio(_ ratio: CGFloat) -> CGFloat {
        min(max(ratio, splitRatioRange.lowerBound), splitRatioRange.upperBound)
    }

    var isSplitViewActive: Bool { splitPrimaryTabID != nil && splitSecondaryTabID != nil }
    var splitPrimaryTab: BrowserTab? { splitPrimaryTabID.flatMap { id in tabs.first { $0.id == id } } }
    var splitSecondaryTab: BrowserTab? { splitSecondaryTabID.flatMap { id in tabs.first { $0.id == id } } }
    /// The tab the chrome controls: the focused pane in Split View, else the visible tab. Same as `activeTab`
    /// (`activeTabID` always follows the focused pane), so every existing action targets the focused pane.
    var focusedTab: BrowserTab? { tabs.first { $0.id == activeTabID } }

    /// Which pane shows `id`, if it's paired.
    func splitPane(of id: UUID) -> SplitPane? {
        guard isSplitViewActive else { return nil }
        if id == splitPrimaryTabID { return .primary }
        if id == splitSecondaryTabID { return .secondary }
        return nil
    }

    func isInSplitPair(_ id: UUID) -> Bool { splitPane(of: id) != nil }

    /// Tabs whose web views are on screen: both panes in Split View, else the visible tab.
    private var onScreenTabIDs: [UUID] {
        guard isSplitViewActive, let primary = splitPrimaryTabID, let secondary = splitSecondaryTabID else {
            return [activeTabID]
        }
        return [primary, secondary]
    }

    private func isOnScreen(_ id: UUID) -> Bool { id == activeTabID || isInSplitPair(id) }

    private func tabID(for pane: SplitPane) -> UUID? {
        pane == .primary ? splitPrimaryTabID : splitSecondaryTabID
    }

    /// Pairs the visible tab (top / left) with another open tab of the same space (bottom / right), which gets focus.
    /// Regular and Private tabs, or tabs of different Tab Groups, never share the screen: such a pair is refused.
    @discardableResult
    func openSplitView(with existingTabID: UUID) -> Bool {
        let current = activeTab
        guard existingTabID != current.id,
              let other = tabs.first(where: { $0.id == existingTabID }),
              other.space == current.space else { return false }
        if isSplitViewActive, let pane = splitPane(of: existingTabID) {
            focusSplitPane(pane)
            return true
        }
        let keepRatio = isSplitViewActive
        // Re-pairing from an open Split View: the pane that isn't kept leaves the screen like any tab that's left
        // (preview, media suspended unless Background Playback keeps it); it used to skip both.
        let leaving = [splitPrimaryTab, splitSecondaryTab].compactMap { $0 }
            .filter { $0.id != current.id && $0.id != other.id }
        leaving.forEach(prepareToLeaveScreen)
        splitPrimaryTabID = current.id
        splitSecondaryTabID = other.id
        if !keepRatio { splitRatio = 0.5 }
        activateSplitPane(.secondary)
        leaving.forEach { $0.suspendMediaInBackground() }
        return true
    }

    /// Preview of a Split View pane that's about to leave the screen, taken while its page is still in the window.
    private func prepareToLeaveScreen(_ tab: BrowserTab) {
        tab.lastActiveAt = Date()
        tab.appLinkOffer = nil
        tab.captureSnapshot()
    }

    /// Splits the visible tab with a new tab of the same kind, loading `url` (or the Favorites start page).
    /// With Split View already open, the new tab replaces the pane that isn't `source` / focused.
    func openSplitViewWithNewTab(url: URL? = nil, openedBy source: BrowserTab? = nil) {
        if let source, source.id != activeTabID, let pane = splitPane(of: source.id) {
            focusSplitPane(pane)
        } else if let source, source.id != activeTabID, tabs.contains(where: { $0.id == source.id }) {
            activeTabID = source.id
        }
        let current = activeTab
        let tab = makeTab(url: url, isPrivate: current.isPrivate)
        if url == nil { tab.showsFavoritesPage = true }
        // Same Tab Group as the tab it's paired with, so both stay together in the tab overview.
        if !current.isPrivate, let group = current.groupID { tab.groupID = group }
        var updated = tabs
        if let idx = updated.firstIndex(where: { $0.id == current.id }) {
            updated.insert(tab, at: idx + 1)
        } else {
            updated.append(tab)
        }
        tabs = updated
        if isSplitViewActive, let pane = splitPane(of: current.id) {
            // Replace the other pane; the tab that was there stays open in the background.
            let otherPane: SplitPane = pane == .primary ? .secondary : .primary
            let replaced = tabs.first { $0.id == tabID(for: otherPane) }
            replaced?.lastActiveAt = Date()
            replaced?.captureSnapshot()
            if otherPane == .primary { splitPrimaryTabID = tab.id } else { splitSecondaryTabID = tab.id }
            activateSplitPane(otherPane)
            replaced?.suspendMediaInBackground()
        } else {
            splitPrimaryTabID = current.id
            splitSecondaryTabID = tab.id
            splitRatio = 0.5
            activateSplitPane(.secondary)
        }
        if url == nil, BrowsingPrefs.showKeyboardOnNewTab { pendingAddressFocus = true }
    }

    /// Gives the chrome to `pane`. Both panes stay awake and on screen.
    func focusSplitPane(_ pane: SplitPane) {
        guard isSplitViewActive else { return }
        activateSplitPane(pane)
    }

    /// Focuses the pane showing `tab` (no-op outside Split View or when it's already focused).
    func focusSplitPane(containing tab: BrowserTab) {
        guard tab.id != activeTabID, let pane = splitPane(of: tab.id) else { return }
        focusSplitPane(pane)
    }

    /// Exchanges the panes (top ↔ bottom, left ↔ right); each page keeps its size.
    func swapSplitPanes() {
        guard isSplitViewActive else { return }
        let primary = splitPrimaryTabID
        splitPrimaryTabID = splitSecondaryTabID
        splitSecondaryTabID = primary
        splitRatio = 1.0 - splitRatio
        focusedSplitPane = splitPane(of: activeTabID) ?? .primary
    }

    func resetSplitRatio() {
        splitRatio = 0.5
    }

    /// Leaves Split View. Without `pane`, both tabs stay open and the focused one stays visible. With `pane`, that
    /// pane stays visible and the other pane's tab is closed.
    func closeSplitView(keep pane: SplitPane? = nil) {
        guard isSplitViewActive else { return }
        let keepPane = pane ?? focusedSplitPane
        guard let keepID = tabID(for: keepPane),
              let leaving = tabs.first(where: { $0.id == tabID(for: keepPane == .primary ? .secondary : .primary) })
        else {
            clearSplitState()
            return
        }
        // Preview of the pane leaving the screen while it's still in the window.
        leaving.lastActiveAt = Date()
        leaving.appLinkOffer = nil
        if pane == nil { leaving.captureSnapshot() }
        clearSplitState()
        if activeTabID != keepID { activeTabID = keepID }
        refreshFrontmost()
        if pane != nil {
            closeTab(leaving)
        } else {
            leaving.suspendMediaInBackground()
            sleepIdleTabs()
        }
        sessionStore.scheduleSave(for: self)
    }

    /// Points `activeTabID` (and so the whole chrome) at `pane`, then keeps both panes awake and, within
    /// `liveTabLimit`, puts every other tab to sleep.
    private func activateSplitPane(_ pane: SplitPane) {
        guard let id = tabID(for: pane) else { return }
        if focusedSplitPane != pane { focusedSplitPane = pane }
        if activeTabID != id { activeTabID = id }
        enforceSplitResidency()
    }

    /// Both panes frontmost and awake; other tabs trimmed to the live-tab budget (none on ~3 GB devices).
    private func enforceSplitResidency() {
        refreshFrontmost()
        for tab in [splitPrimaryTab, splitSecondaryTab].compactMap({ $0 }) {
            tab.resumeMediaIfSuspended()
            if tab.isSleeping { tab.wake() }
        }
        sleepIdleTabs()
    }

    /// `activeTabID` moved: a paired tab only shifts focus; any other tab of the same space takes the place of the
    /// focused pane (a link opened in a new tab, a tab picked in the overview); a tab of the other kind, or of
    /// another Tab Group (switching groups), ends Split View, so a pane of the group being left never stays on screen.
    private func syncSplitPairWithActiveTab(leaving oldID: UUID) {
        guard isSplitViewActive else { return }
        if let pane = splitPane(of: activeTabID) {
            if focusedSplitPane != pane { focusedSplitPane = pane }
            return
        }
        guard let new = tabs.first(where: { $0.id == activeTabID }) else { return }
        let replacedPane = splitPane(of: oldID) ?? focusedSplitPane
        let stayingID = tabID(for: replacedPane == .primary ? .secondary : .primary)
        guard let staying = tabs.first(where: { $0.id == stayingID }), staying.space == new.space else {
            clearSplitState()
            return
        }
        // `activeTabID.didSet` previews and pauses the tab it left (`oldID`). When the selection moved before the new
        // tab joined `tabs` (`oldID` is then the new tab itself), the replaced pane's tab is a different one: handle it
        // here, or it keeps playing off screen.
        let replaced = tabs.first { $0.id == tabID(for: replacedPane) && $0.id != oldID && $0.id != new.id }
        if let replaced { prepareToLeaveScreen(replaced) }
        if replacedPane == .primary { splitPrimaryTabID = new.id } else { splitSecondaryTabID = new.id }
        focusedSplitPane = replacedPane
        replaced?.suspendMediaInBackground()
    }

    private func clearSplitState() {
        if splitPrimaryTabID != nil { splitPrimaryTabID = nil }
        if splitSecondaryTabID != nil { splitSecondaryTabID = nil }
        if focusedSplitPane != .primary { focusedSplitPane = .primary }
    }

    var activeTab: BrowserTab {
        if let found = tabs.first(where: { $0.id == activeTabID }) {
            return found
        }
        // `tabs` is never empty (every mutation below guarantees at least one tab).
        return tabs[0]
    }

    /// Starts any deferred initial loads (used once at launch after configuration).
    func startPendingLoads() {
        // Filter readiness and the timeout race; only the first needs to scan and observe tabs.
        guard !startedLaunchLoads else { return }
        startedLaunchLoads = true
        // Auto-Close Tabs: saved tabs not visited for the chosen period close before anything loads.
        closeExpiredTabs()
        // Sleeping (restored) tabs load when they're selected.
        tabs.filter { !$0.isSleeping }.forEach { $0.startInitialLoadIfNeeded() }
        sessionStore.observe(tabs, manager: self)
    }

    // MARK: Essentials & order

    /// Pins / unpins a tab to the Essentials bar of the tab overview.
    func setEssential(_ tab: BrowserTab, _ isEssential: Bool) {
        guard tab.isEssential != isEssential else { return }
        tab.isEssential = isEssential
        objectWillChange.send()
        sessionStore.scheduleSave(for: self)
    }

    /// Moves the tab with `id` to just before the tab with `beforeID` (or to the end when nil).
    func moveTab(id: UUID, before beforeID: UUID?) {
        guard id != beforeID, let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        var reordered = tabs
        let tab = reordered.remove(at: from)
        if let beforeID, let to = reordered.firstIndex(where: { $0.id == beforeID }) {
            reordered.insert(tab, at: to)
        } else {
            reordered.append(tab)
        }
        guard reordered.map(\.id) != tabs.map(\.id) else { return }
        tabs = reordered
    }

    /// `List`/`ForEach.onMove`-style reordering of the whole `tabs` array.
    func moveTabs(fromOffsets source: IndexSet, toOffset destination: Int) {
        var reordered = tabs
        let moving = source.sorted().map { reordered[$0] }
        for index in source.sorted(by: >) { reordered.remove(at: index) }
        let insertAt = destination - source.filter { $0 < destination }.count
        reordered.insert(contentsOf: moving, at: max(0, min(insertAt, reordered.count)))
        tabs = reordered
    }

    /// Clear All Browsing Data: forgets the saved back/forward + scroll states (in memory and on disk); sleeping
    /// tabs then wake with a plain load of their address.
    func discardSavedInteractionStates() {
        for tab in tabs {
            tab.savedInteractionState = nil
            tab.hasPersistedInteractionState = false
        }
        TabSessionStore.removeAllInteractionStates()
    }

    /// Writes the open regular tabs to disk right away (app going to the background).
    func persistOpenTabsNow() {
        sessionStore.saveNow(for: self, includingInteractionStates: true)
    }

    private func makeTab(url: URL?, isPrivate: Bool) -> BrowserTab {
        let tab = BrowserTab(initialURL: url, isPrivate: isPrivate, deferInitialLoad: true)
        tab.tabManager = self
        tabConfigurator?(tab)
        tab.startInitialLoadIfNeeded()
        return tab
    }

    func addTab(url: URL? = URL(string: "https://www.google.com"), isPrivate: Bool = false) {
        let tab = makeTab(url: url, isPrivate: isPrivate)
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// Opens a blank tab on the Safari-style Start Page (Favorites, Frequently Visited, Privacy Report) and makes
    /// it active, like Safari's New Tab. Nothing loads until the user picks a favorite or types an address.
    func addStartPageTab(isPrivate: Bool = false, groupID: UUID? = nil) {
        let tab = makeStartPageTab(isPrivate: isPrivate)
        if !isPrivate, let groupID, tabGroups.contains(where: { $0.id == groupID }) { tab.groupID = groupID }
        tabs.append(tab)
        activeTabID = tab.id
    }

    private func makeStartPageTab(isPrivate: Bool) -> BrowserTab {
        let tab = makeTab(url: nil, isPrivate: isPrivate)
        tab.showsFavoritesPage = true
        return tab
    }

    /// A New Tab the user asked for (toolbar, tab overview): opens the Start Page and, with Show Keyboard on New
    /// Tab, focuses the address bar.
    func addTabFromUser(isPrivate: Bool, groupID: UUID? = nil) {
        addStartPageTab(isPrivate: isPrivate, groupID: groupID)
        if BrowsingPrefs.showKeyboardOnNewTab { pendingAddressFocus = true }
    }

    /// Inserts a new tab right after `parent` (or at the end) and makes it active.
    private func insertAndActivate(_ tab: BrowserTab, after parent: BrowserTab?) {
        // Links and pop-ups open in the same Tab Group as the page they came from.
        if !tab.isPrivate, let group = parent?.groupID { tab.groupID = group }
        if let parent, let idx = tabs.firstIndex(where: { $0.id == parent.id }) {
            tabs.insert(tab, at: idx + 1)
        } else {
            tabs.append(tab)
        }
        activeTabID = tab.id
    }

    /// Opens `url` in a new tab next to the tab it came from (link context menu). With `inBackground` the new tab
    /// loads without being shown (Open Links → In Background).
    func openTab(url: URL, isPrivate: Bool, openedBy parent: BrowserTab?, inBackground: Bool = false) {
        let tab = makeTab(url: url, isPrivate: isPrivate)
        guard inBackground else {
            insertAndActivate(tab, after: parent)
            return
        }
        tab.lastActiveAt = Date()
        // Open in Background: same Tab Group as the page it came from, like a link opened in the foreground
        // (`insertAndActivate`); it used to land in the ungrouped tabs.
        if !tab.isPrivate, let group = parent?.groupID { tab.groupID = group }
        if let parent, let idx = tabs.firstIndex(where: { $0.id == parent.id }) {
            tabs.insert(tab, at: idx + 1)
        } else {
            tabs.append(tab)
        }
        // Not shown: WebKit throttles it like any background tab, and the live-tab limit still applies.
        sleepIdleTabs()
    }

    /// Adopts a pop-up / `target=_blank` window as a real tab of the same kind as its opener and returns
    /// its web view to WebKit, which then performs the navigation (keeping `window.opener` intact).
    func openPopupTab(configuration: WKWebViewConfiguration, request: URLRequest, openedBy parent: BrowserTab) -> WKWebView {
        let tab = BrowserTab(initialURL: nil, isPrivate: parent.isPrivate, popupConfiguration: configuration)
        tab.tabManager = self
        tab.urlString = request.url?.absoluteString ?? ""
        // The configuration shares the opener's content controller, so rules/scripts are already in place;
        // this wires delegates and callbacks.
        tabConfigurator?(tab)
        insertAndActivate(tab, after: parent)
        return tab.webView
    }

    func selectTab(_ tab: BrowserTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        activeTabID = tab.id
    }

    func closeTab(_ tab: BrowserTab) {
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // Closing a Split View pane leaves Split View; the other pane becomes the visible tab.
        if let pane = splitPane(of: tab.id) {
            closeSplitView(keep: pane == .primary ? .secondary : .primary)
            return
        }
        rememberClosedTab(tab, at: idx)
        tab.resetTranslationState()
        tab.dismissPendingDialog()
        tab.liveWebView?.stopLoading()
        guard tabs.count > 1 else {
            let replacement = makeStartPageTab(isPrivate: false)
            // Set the active ID before replacing the array so observers never see a dangling selection.
            activeTabID = replacement.id
            tabs = [replacement]
            return
        }
        let wasActive = (tab.id == activeTabID)
        var remaining = tabs
        remaining.remove(at: idx)
        if wasActive {
            // Prefer a neighbour in the same space (Tab Group / ungrouped / Private), then of the same kind, like Safari.
            let sameSpace = Array(remaining.enumerated()).filter { $0.element.space == tab.space }
            let sameKind = Array(remaining.enumerated()).filter { $0.element.isPrivate == tab.isPrivate }
            if let pick = sameSpace.last(where: { $0.offset < idx }) ?? sameSpace.first
                ?? sameKind.last(where: { $0.offset < idx }) ?? sameKind.first {
                activeTabID = pick.element.id
            } else {
                activeTabID = remaining[min(idx, remaining.count - 1)].id
            }
        }
        tabs = remaining
    }

    // MARK: Spaces & Tab Groups

    /// Tabs of one overview space, in order.
    func tabs(in space: TabSpace) -> [BrowserTab] {
        tabs.filter { $0.space == space }
    }

    /// Display name of a space: "Private", "N Tabs" or the group's name.
    func title(of space: TabSpace) -> String {
        switch space {
        case .privateTabs: return "Private"
        case .regular:
            let n = tabs(in: .regular).count
            return n == 1 ? "1 Tab" : "\(n) Tabs"
        case .group(let id): return tabGroups.first(where: { $0.id == id })?.name ?? "Tab Group"
        }
    }

    /// Shows a space: its most recently shown tab, or a new Start Page tab when it has none.
    func switchToSpace(_ space: TabSpace) {
        if let recent = tabs(in: space).max(by: { $0.lastSelectedAt < $1.lastSelectedAt }) {
            activeTabID = recent.id
            return
        }
        switch space {
        case .privateTabs: addStartPageTab(isPrivate: true)
        case .regular: addStartPageTab(isPrivate: false)
        case .group(let id): addStartPageTab(isPrivate: false, groupID: id)
        }
    }

    /// Creates a Tab Group (optionally moving `moving` tabs into it) and returns it.
    @discardableResult
    func createTabGroup(named name: String, moving: [BrowserTab] = []) -> TabGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = TabGroup(id: UUID(), name: trimmed.isEmpty ? "Untitled Tab Group" : trimmed)
        tabGroups.append(group)
        moveTabs(moving, toGroup: group.id)
        return group
    }

    func renameTabGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = tabGroups.firstIndex(where: { $0.id == id }) else { return }
        tabGroups[index].name = trimmed
    }

    /// Deletes a Tab Group and closes its tabs (like Safari).
    func deleteTabGroup(_ id: UUID) {
        closeAll(in: .group(id), deletingGroup: true)
        tabGroups.removeAll { $0.id == id }
    }

    /// Moves regular tabs into a Tab Group (nil: back to the ungrouped tabs). Private tabs never join a group.
    func moveTabs(_ moving: [BrowserTab], toGroup groupID: UUID?) {
        let valid = groupID.map { id in tabGroups.contains(where: { $0.id == id }) } ?? true
        guard valid else { return }
        var changed = false
        for tab in moving where !tab.isPrivate && tab.groupID != groupID {
            tab.groupID = groupID
            changed = true
        }
        guard changed else { return }
        objectWillChange.send()
        sessionStore.scheduleSave(for: self)
        // A Split View pane moved to another Tab Group: the pair would span two groups, so it ends (both tabs stay
        // open; the focused one stays visible).
        if isSplitViewActive, let primary = splitPrimaryTab, let secondary = splitSecondaryTab,
           primary.space != secondary.space {
            closeSplitView()
        }
    }

    /// Closes every tab of a space. The visible tab moves to another space (or a fresh Start Page tab).
    func closeAll(in space: TabSpace, deletingGroup: Bool = false) {
        let closing = tabs(in: space)
        guard !closing.isEmpty else { return }
        closing.forEach {
            $0.dismissPendingDialog()
            $0.liveWebView?.stopLoading()
        }
        let ids = Set(closing.map(\.id))
        let remaining = tabs.filter { !ids.contains($0.id) }
        if remaining.isEmpty {
            let fresh = makeStartPageTab(isPrivate: false)
            activeTabID = fresh.id
            tabs = [fresh]
            return
        }
        if ids.contains(activeTabID) {
            // Like Safari: closing a space's tabs leaves you on a new tab of that space, except Private.
            if space == .privateTabs {
                let pick = remaining.filter { !$0.isPrivate }.max(by: { $0.lastSelectedAt < $1.lastSelectedAt }) ?? remaining[0]
                activeTabID = pick.id
                tabs = remaining
            } else {
                let fresh = makeStartPageTab(isPrivate: false)
                if !deletingGroup, case .group(let id) = space { fresh.groupID = id }
                activeTabID = fresh.id
                tabs = remaining + [fresh]
            }
        } else {
            tabs = remaining
        }
    }

    /// Reorders a space's tabs by title or website (one-off, like Safari's Arrange Tabs By).
    func arrangeTabs(in space: TabSpace, by key: TabArrangement) {
        let members = tabs(in: space)
        guard members.count > 1 else { return }
        let sorted = members.map { tab in
            (tab, key == .title ? tab.title : (FaviconStore.key(for: tab.urlString) ?? tab.title))
        }.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map { $0.0 }
        // The space's slots in `tabs` keep their positions; only who sits in them changes.
        var iterator = sorted.makeIterator()
        let reordered = tabs.map { $0.space == space ? (iterator.next() ?? $0) : $0 }
        guard reordered.map(\.id) != tabs.map(\.id) else { return }
        tabs = reordered
    }

    /// Closes every tab (regular and Private) and opens one fresh start-page tab in their place. Saved back/forward
    /// states go too, so nothing of the closed tabs is restored.
    func closeAllTabs() {
        for tab in tabs {
            tab.dismissPendingDialog()
            tab.liveWebView?.stopLoading()
        }
        let fresh = makeStartPageTab(isPrivate: false)
        activeTabID = fresh.id
        tabs = [fresh]
        TabSessionStore.removeAllInteractionStates()
    }

    /// Settings > Customization > Link Previews changed: applies it to every tab that has a web view (sleeping tabs
    /// pick it up when their web view is recreated, see `BrowserTab.makeWebView`).
    func applyLinkPreviewSetting() {
        let allows = BrowserTab.allowsLinkPreview
        for tab in tabs {
            tab.liveWebView?.allowsLinkPreview = allows
        }
    }

    func closeAllPrivateTabs() {
        let privateTabs = tabs.filter(\.isPrivate)
        privateTabs.forEach {
            $0.dismissPendingDialog()
            $0.liveWebView?.stopLoading()
        }
        let nonPrivate = tabs.filter { !$0.isPrivate }
        if nonPrivate.isEmpty {
            let fresh = makeStartPageTab(isPrivate: false)
            activeTabID = fresh.id
            tabs = [fresh]
        } else {
            if !nonPrivate.contains(where: { $0.id == activeTabID }) {
                activeTabID = nonPrivate[nonPrivate.count - 1].id
            }
            tabs = nonPrivate
        }
    }
}

// MARK: - Low Power Mode, Auto-Close Tabs, recently closed tabs, gestures

extension BrowserTabManager {
    private func updateMaintenanceTimer() {
        guard BrowsingPrefs.isLowPowerModeEnabled || AutoCloseTabsInterval.current != .manually else {
            maintenanceTimer?.invalidate()
            maintenanceTimer = nil
            return
        }
        guard maintenanceTimer == nil else { return }
        let timer = Timer(timeInterval: BrowsingPrefs.maintenanceInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runMaintenance() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer
    }

    fileprivate func startMaintenance() {
        updateMaintenanceTimer()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.runMaintenance() }
        }
    }

    func runMaintenance() {
        updateMaintenanceTimer()
        closeExpiredTabs()
        sleepLongIdleTabs()
    }

    /// Low Power Mode: background tabs nobody has looked at for 30 minutes go to sleep (preview kept), so their web
    /// content processes stop using CPU, network and memory.
    func sleepLongIdleTabs(now: Date = Date()) {
        guard BrowsingPrefs.isLowPowerModeEnabled else { return }
        let idle = tabs.filter {
            !$0.isSleeping && !isOnScreen($0.id)
                && now.timeIntervalSince($0.lastActiveAt) >= BrowsingPrefs.lowPowerIdleInterval
        }
        guard !idle.isEmpty else { return }
        guard !drainingIdleTabs else { return }
        drainingIdleTabs = true
        Task { @MainActor in
            defer { drainingIdleTabs = false }
            for tab in idle {
                guard BrowsingPrefs.isLowPowerModeEnabled else { break }
                guard tab.tabManager === self, !isOnScreen(tab.id),
                      now.timeIntervalSince(tab.lastActiveAt) >= BrowsingPrefs.lowPowerIdleInterval else { continue }
                await withCheckedContinuation { continuation in
                    tab.sleep { continuation.resume() }
                }
            }
        }
        DiagnosticsManager.shared.record("Low Power Mode: put \(idle.count) idle tab(s) to sleep", category: "Tabs")
    }

    /// Auto-Close Tabs: closes regular tabs not visited within the chosen period. Never the visible tab, a pinned
    /// (Essentials) tab, or a Private tab.
    func closeExpiredTabs(now: Date = Date()) {
        guard let maxAge = AutoCloseTabsInterval.current.seconds else { return }
        let expired = Set(tabs.filter {
            !$0.isPrivate && !$0.isEssential && !isOnScreen($0.id)
                && now.timeIntervalSince($0.lastActiveAt) >= maxAge
        }.map(\.id))
        guard !expired.isEmpty else { return }
        for tab in tabs where expired.contains(tab.id) {
            tab.dismissPendingDialog()
            tab.liveWebView?.stopLoading()
        }
        tabs = tabs.filter { !expired.contains($0.id) }
        DiagnosticsManager.shared.record("Auto-closed \(expired.count) tab(s) not visited recently", category: "Tabs")
    }

    // MARK: Recently closed

    fileprivate func rememberClosedTab(_ tab: BrowserTab, at index: Int) {
        guard !tab.isPrivate, let url = tab.restorableURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || url.isFileURL else { return }
        var stack = recentlyClosedTabs
        stack.append(ClosedTab(url: url, title: tab.title, index: index, interactionState: tab.currentInteractionState,
                               groupID: tab.groupID))
        if stack.count > Self.closedTabLimit { stack.removeFirst(stack.count - Self.closedTabLimit) }
        recentlyClosedTabs = stack
    }

    var lastClosedTab: ClosedTab? { recentlyClosedTabs.last }

    /// Reopens the most recently closed tab where it was, with its back/forward history, and shows it.
    func reopenLastClosedTab() {
        guard let closed = recentlyClosedTabs.popLast() else { return }
        let tab = BrowserTab(initialURL: closed.url, isPrivate: false, deferInitialLoad: true)
        tab.title = closed.title
        tab.savedInteractionState = closed.interactionState
        // Back into its Tab Group if that still exists (it used to come back ungrouped, and so, in Split View with a
        // grouped pair, ended Duo instead of taking the focused pane).
        if let group = closed.groupID, tabGroups.contains(where: { $0.id == group }) { tab.groupID = group }
        tab.tabManager = self
        tabConfigurator?(tab)
        tab.startInitialLoadIfNeeded()
        var updated = tabs
        updated.insert(tab, at: min(max(0, closed.index), updated.count))
        // The tab joins `tabs` before it's selected: in Split View, selecting a tab that isn't in `tabs` yet left the
        // old pair on screen while the chrome controlled the (hidden) reopened tab.
        tabs = updated
        activeTabID = tab.id
    }

    // MARK: Gestures

    /// Settings → Tabs & Gestures → Edge Swipe changed: applies it to every tab with a web view (sleeping tabs pick
    /// it up when their web view is recreated).
    func applyGestureSettings() {
        let edgeSwipe = BrowsingPrefs.edgeSwipeEnabled
        for tab in tabs { tab.liveWebView?.allowsBackForwardNavigationGestures = edgeSwipe }
    }

    /// Toolbar Swipe: the next / previous tab in the visible tab's space (Private, ungrouped tabs or its Tab Group),
    /// like the address-capsule swipe; it never jumps into another Tab Group.
    func selectAdjacentTab(offset: Int) {
        let current = activeTab
        let sameKind = tabs(in: current.space)
        guard sameKind.count > 1, let index = sameKind.firstIndex(where: { $0.id == current.id }) else { return }
        let next = index + offset
        guard sameKind.indices.contains(next) else { return }
        activeTabID = sameKind[next].id
    }
}

// MARK: - Launch pre-warm

/// Builds one blank `WKWebView` right after the first frame at launch, so WebKit's web content / networking
/// processes and JavaScriptCore are already up when the first real page (or a new tab) loads. Released again
/// after a few seconds or on a memory warning; never more than one.
@MainActor
enum WebViewPrewarmer {
    private static var warmView: WKWebView?
    private static var didPrewarm = false
    private static var memoryWarningObserver: NSObjectProtocol?

    static func prewarm(releaseAfter seconds: Double = 10) {
        guard !didPrewarm else { return }
        didPrewarm = true
        // Default data store: the same networking process the tabs use gets started (a blank page writes nothing).
        let config = WKWebViewConfiguration()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        view.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        warmView = view
        DiagnosticsManager.shared.record("Pre-warmed a blank web view", category: "Tabs")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { release() }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { release() }
        }
    }

    static func release() {
        warmView?.stopLoading()
        warmView = nil
        // One-shot: nothing left to release on later memory warnings.
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
            self.memoryWarningObserver = nil
        }
    }
}
