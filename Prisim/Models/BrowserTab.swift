import Combine
import Foundation
import NaturalLanguage
import QuartzCore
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
/// iOS 26 Safari's per-page top / bottom edge treatment (bottom-bar layout only), sampled read-only from the page.
/// `.edgeToEdge` (the default, and what every normal scrolling page gets) keeps `obscuredContentInsets` at zero so the
/// page runs seamlessly under the status bar and the floating glass bar.
struct PageEdgeLayout: Equatable {
    /// Opaque colour of a full-width `position: fixed|sticky` header touching the top edge (fills the status-bar strip).
    var topBarColor: UIColor?
    /// Opaque colour of a full-width fixed bottom bar touching the bottom edge.
    var bottomBarColor: UIColor?
    /// Keep the header below the status bar (top obscured inset). Always set together with `obscuresBottom`: with only
    /// the bottom obscured, the shortened layout viewport still starts below the status bar, so its last ~62 pt (a
    /// bottom bar or input box) end up under the floating bar.
    var obscuresTop = false
    /// Keep bottom-fixed UI / a full-height app above the floating bottom bar (bottom obscured inset).
    var obscuresBottom = false

    static let edgeToEdge = PageEdgeLayout()
}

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
/// most once every 45 seconds per engine. Private and Disappearing tabs skip the `<link>` (the page's own scripts can
/// see it in the DOM and learn the search engine); Private tabs also skip the app-side request.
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

        if !tab.isPrivate, !tab.isDisappearing,
           let webView = tab.liveWebView, let scheme = webView.url?.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            let js = """
            (function(o){var h=document.head||document.documentElement;if(!h)return 0;
            ['preconnect','dns-prefetch'].forEach(function(r){var l=document.createElement('link');l.rel=r;l.href=o;
            if(r==='preconnect')l.crossOrigin='anonymous';h.appendChild(l);setTimeout(function(){l.remove();},20000);});
            return 1;})(\(jsStringLiteral(key)))
            """
            webView.evaluateJavaScript(js, in: nil, in: world, completionHandler: nil)
        }
        // Private tabs get no prewarm at all.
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
    /// Ephemeral tab with a dedicated non-persistent website data store.
    let isDisappearing: Bool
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
    private let disappearingDataStore: WKWebsiteDataStore?

    /// Host of the extension whose pages (`webkit-extension://<host>/...`) this tab's configuration was made for; nil
    /// for an ordinary tab. WebKit cancels extension pages in any other web view, and web pages in this one, so the
    /// web view is swapped when the tab moves between the two (`adoptConfiguration(for:)`).
    private(set) var extensionPageHost: String?
    /// Set once the user closed the tab: nothing may load in it any more.
    private var isClosed = false

    var hasWebConfiguration: Bool { storedConfiguration != nil }
    var webViewConfiguration: WKWebViewConfiguration {
        if let storedConfiguration { return storedConfiguration }
        let config = Self.makeConfiguration(isPrivate: isPrivate, isDisappearing: isDisappearing, dedicatedStore: disappearingDataStore)
        storedConfiguration = config
        return config
    }

    private static func makeConfiguration(isPrivate: Bool, isDisappearing: Bool = false, dedicatedStore: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = Self.safariApplicationName
        // Loads known HSTS-preload hosts over HTTPS even when a link says http:// (iOS 14.5+).
        config.upgradeKnownHostsToHTTPS = true
        // Private tabs share one non-persistent store (dropped when the last Private tab closes), so WebKit
        // keeps one network-process session and one memory cache for Private Browsing instead of one per tab.
        config.websiteDataStore = dedicatedStore ?? (isDisappearing ? WKWebsiteDataStore.nonPersistent() : (isPrivate ? Self.sharedPrivateDataStore() : .default()))
        // Proxy / Tor Relay (iOS 17+): set on the store before the first request goes out. Disappearing tabs use
        // their own dedicated non-persistent store, so they are treated like Private tabs for the relay.
        ProxyRelayManager.shared.configure(config.websiteDataStore, isPrivate: isPrivate || isDisappearing)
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
        // after one is enabled get it. Disappearing tabs are ephemeral like Private tabs and follow the same rule.
        if #available(iOS 18.4, *), !(isPrivate || isDisappearing) || WebExtensionManager.allowsPrivateAccess,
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
    /// Task Manager → Keep Active in Background: prevents automatic sleeping, memory-pressure unloading,
    /// Low Power Mode idle sleeping, media suspension, and Auto-Close while the user stays in the app.
    /// Session-only (in-memory; cleared when the tab is closed).
    @Published var keepActiveInBackground: Bool = false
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
    var openerTabID: UUID?

    /// The tab that opened this tab, if it is still open.
    var openerTab: BrowserTab? {
        guard let openerID = openerTabID, openerID != id else { return nil }
        return tabManager?.tabs.first(where: { $0.id == openerID })
    }

    /// Whether Back can navigate within this tab's history or return to its opener tab.
    var canGoBackOrToOpener: Bool {
        canGoBack || openerTab != nil
    }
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
    /// The last URL that ran language detection, so the 350 ms URL observer doesn't detect the same page
    /// again right after `didFinish`.
    private var lastLanguageDetectionURL: String?
    @Published var isLightPageBackground: Bool = false
    /// The page's sampled background; fills side safe-area strips (status column, landscape notch) beside the page.
    @Published var pageBackgroundColor: UIColor?
    /// iOS 26+, bottom-bar layout: Safari-style top / bottom edge treatment for the current document (see
    /// `PageEdgeLayout`). Sampled on `didFinish` plus a few settle passes. Reset when another site commits; a document
    /// of the same site keeps the previous one until its own first sample, so the insets don't collapse and come back.
    @Published var pageEdgeLayout: PageEdgeLayout = .edgeToEdge
    /// True while `pageEdgeLayout` still belongs to the same site's previous document.
    private var edgeLayoutCarriedOver = false
    /// `edgeSettleGeneration` that already has a re-check waiting for scrolling to stop.
    private var edgeScrollRecheckGeneration: UInt64?
    /// Bumped when a new document commits: drops edge samples (and the settle pass) taken from the previous one.
    private var edgeSampleToken: UInt64 = 0
    private var edgeSettleGeneration: UInt64 = 0
    /// Last captured page preview, shown in the tab overview. Regular tabs drop it beyond the most recent few
    /// (`TabSessionStore.recentPreviewLimit`) and on a memory warning, then read it back from disk (`cardThumbnail`,
    /// `diskPreview()`).
    @Published var snapshot: UIImage?
    private var previewRead: Task<UIImage?, Never>?
    private var missingVersion: Int?

    // Only visible cards own decoded disk images. Never publish a disk read as a new capture.
    func diskPreview() async -> UIImage? {
        guard !isPrivate, !isDisappearing, snapshot == nil, missingVersion != snapshotVersion else { return nil }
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

    /// The Tab Switcher card's thumbnail when the full preview isn't in memory (restored tab, or dropped by the preview
    /// cap or a memory warning), already decoded: lets a card draw its page on its first frame instead of popping in
    /// after a disk read. nil when the cached one is smaller than `maxPixelSize`.
    func cachedCardThumbnail(maxPixelSize: CGFloat = 0) -> UIImage? {
        guard !isPrivate, !isDisappearing else { return nil }
        return TabCardThumbnailCache.image(for: id, version: snapshotVersion, maxPixelSize: maxPixelSize)
    }

    /// `cachedCardThumbnail`, else the saved preview read from disk, downsampled to `maxPixelSize` (longest side).
    func cardThumbnail(maxPixelSize: CGFloat) async -> UIImage? {
        guard !isPrivate, !isDisappearing, snapshot == nil, missingVersion != snapshotVersion else { return nil }
        if let cached = cachedCardThumbnail(maxPixelSize: maxPixelSize) { return cached }
        let version = snapshotVersion
        let image = await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            TabSessionStore.loadCardThumbnails(for: [id], maxPixelSize: maxPixelSize) { [id] in
                continuation.resume(returning: $0[id])
            }
        }
        guard let image else {
            missingVersion = version
            return nil
        }
        // Not for a tab closed meanwhile (its cache entry is already evicted) or captured again.
        if version == snapshotVersion, tabManager?.tabs.contains(where: { $0 === self }) == true {
            TabCardThumbnailCache.store(image, for: id, version: version, maxPixelSize: maxPixelSize)
        }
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
    /// The saved page address kept while a `.lastTab` launch shows the Start Page in this tab, so saving the session
    /// before the user picks a page keeps the tab (and its place) instead of dropping it.
    var startPageFallbackURL: URL?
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
    /// Bumped when the live web view's history probably changed (address, title, a navigation), so
    /// `TabSessionStore` reads `interactionState` (a synchronous serialization on the main thread) only then.
    private(set) var liveInteractionStateVersion = 0
    private func noteInteractionStateChanged() { liveInteractionStateVersion &+= 1 }
    /// True from waking a sleeping tab until its page is on screen: `BrowserView` keeps the saved preview over the
    /// still-empty web view meanwhile.
    @Published private(set) var isAwaitingWakePaint = false
    private var wakePreviewGeneration: UInt64 = 0
    /// A page that never commits doesn't stay hidden behind its old preview for longer than this.
    private static let wakePreviewTimeout: TimeInterval = 10

    private func beginWakePreview() {
        wakePreviewGeneration &+= 1
        if !isAwaitingWakePaint { isAwaitingWakePaint = true }
        endWakePreview(after: Self.wakePreviewTimeout)
    }

    /// `delay`: WebKit paints the first frame shortly after the commit.
    private func endWakePreview(after delay: TimeInterval = 0) {
        guard isAwaitingWakePaint else { return }
        guard delay > 0 else {
            isAwaitingWakePaint = false
            return
        }
        let generation = wakePreviewGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.wakePreviewGeneration == generation else { return }
            self.endWakePreview()
        }
    }
    /// True while this background tab's media is suspended by `suspendMediaInBackground`.
    private var mediaSuspended = false
    /// True while that replayed load is in flight: if it turns out to be a download, it is dropped, not re-downloaded.
    private var isReplayingSavedAddress = false
    /// The last main-frame load failed (offline, host not found, ...): `BrowserView` shows an error panel over the
    /// page. Cleared when a page commits. See `BrowserPageError`.
    @Published var pageError: BrowserPageError?
    /// The tab shows the Favorites start page (On App Launch > Open to Favorites) until something loads in it.
    @Published var showsFavoritesPage = false {
        // The Start Page has no web edges: drop any fixed-header strip / obscured inset from the last page.
        didSet { if showsFavoritesPage, !oldValue { resetPageEdgeLayout() } }
    }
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
    /// Whether the main-frame navigation being loaded starts at the top of its page: false for back / forward and for
    /// reloading a scrolled page, where WebKit puts the old scroll position back. See `beginFreshPageTopAlignment`.
    private var nextCommitStartsAtTop = true
    /// Set while a woken tab's saved state (which has its own scroll position) is loading.
    private var isRestoringScrollPosition = false
    /// Watches a freshly committed page for a scroll to offset 0; nil the rest of the time, so scrolling costs nothing.
    private var freshPageTopObservation: NSKeyValueObservation?
    private var freshPageCommittedAt: CFTimeInterval = 0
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
    /// Drops the browser's page callbacks; called when the tab closes so nothing keeps it alive.
    func clearPageCallbacks() {
        onPageVisited = nil
        onPageTitleChanged = nil
    }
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
        isDisappearing: Bool = false,
        deferInitialLoad: Bool = false,
        popupConfiguration: WKWebViewConfiguration? = nil,
        popupExtensionHost: String? = nil,
        id: UUID = UUID(),
        deferConfiguration: Bool = false
    ) {
        self.id = id
        self.isPrivate = isPrivate
        self.isDisappearing = isDisappearing
        self.disappearingDataStore = isDisappearing
            ? (popupConfiguration?.websiteDataStore ?? WKWebsiteDataStore.nonPersistent())
            : nil

        storedConfiguration = popupConfiguration
        extensionPageHost = popupConfiguration == nil ? nil : popupExtensionHost
        if !deferConfiguration && popupConfiguration == nil {
            storedConfiguration = Self.makeConfiguration(isPrivate: isPrivate, isDisappearing: isDisappearing, dedicatedStore: disappearingDataStore)
        }

        super.init()

        if let disappearingDataStore {
            ProxyRelayManager.shared.registerDedicatedStore(disappearingDataStore)
        }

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

    /// Makes sure the tab's web view can show `url`: an extension's own page needs a web view built from that
    /// extension's configuration, everything else an ordinary one. Drops the current web view (and its back/forward
    /// list, which belongs to the other kind) when they differ.
    private func adoptConfiguration(for url: URL) {
        let host = url.scheme?.lowercased() == Self.webExtensionScheme ? url.host?.lowercased() : nil
        guard host != extensionPageHost else { return }
        let configuration: WKWebViewConfiguration
        if let host {
            // Extension not loaded (disabled, or an address from an earlier launch): the load fails like in WebKit.
            guard #available(iOS 18.4, *), !(isPrivate || isDisappearing) || WebExtensionManager.allowsPrivateAccess,
                  let extensionConfiguration = WebExtensionManager.shared.pageConfiguration(forHost: host) else { return }
            if isPrivate || isDisappearing {
                extensionConfiguration.websiteDataStore = webViewConfiguration.websiteDataStore
            }
            guard WebExtensionManager.unlinkPageWithOtherDataStore(extensionConfiguration) else { return }
            configuration = extensionConfiguration
        } else {
            configuration = Self.makeConfiguration(
                isPrivate: isPrivate, isDisappearing: isDisappearing, dedicatedStore: disappearingDataStore
            )
        }
        let hadWebView = loadedWebView != nil
        if let old = loadedWebView { tearDownWebView(old) }
        savedInteractionState = nil
        hasPersistedInteractionState = false
        extensionPageHost = host
        storedConfiguration = configuration
        // An ordinary configuration needs its content rules and scripts before the first request.
        tabManager?.tabConfigurator?(self)
        // Views host `tab.webView` per tab without observing each tab; have them pick up the new instance.
        if hadWebView { tabManager?.objectWillChange.send() }
    }

    /// `tabs.update({url})` from an extension.
    func loadFromExtension(_ url: URL) {
        pendingInitialURL = nil
        isReplayingSavedAddress = false
        isSleeping = false
        appLoad(url)
    }

    /// Starts the deferred initial navigation (no-op if already started or the user navigated elsewhere).
    func startInitialLoadIfNeeded() {
        guard let url = pendingInitialURL else { return }
        pendingInitialURL = nil
        let replaying = replaysSavedAddress
        replaysSavedAddress = false
        adoptConfiguration(for: url)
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
        if state == nil, hasPersistedInteractionState, !isPrivate, !isDisappearing {
            state = TabSessionStore.loadInteractionState(for: id, matching: url)
        }
        hasPersistedInteractionState = false
        guard let state else { return false }
        if showsFavoritesPage { showsFavoritesPage = false }
        appLoadAt = CACurrentMediaTime()
        isRestoringScrollPosition = true
        webView.interactionState = state
        let restored = webView.backForwardList.currentItem != nil || webView.isLoading || webView.url != nil
        if !restored { isRestoringScrollPosition = false }
        if restored {
            DiagnosticsManager.shared.record("Tab woke from saved interaction state", category: "Tabs")
        }
        return restored
    }

    /// The live web view's interaction state (for `TabSessionStore`), else the one saved when the tab slept.
    var currentInteractionState: Any? {
        if isDisappearing { return nil }
        if let live = loadedWebView, live.url != nil { return live.interactionState }
        return savedInteractionState
    }

    /// True when `currentInteractionState` comes from a live web view (it can change between saves).
    var hasLiveInteractionState: Bool { loadedWebView?.url != nil }

    /// The tab left the screen: suspends its media (and keeps it from starting) unless Background Audio is on and
    /// something is actually playing, which then keeps playing.
    func suspendMediaInBackground() {
        guard !keepActiveInBackground, let wv = loadedWebView, !mediaSuspended, wv.url != nil else { return }
        let allowBackgroundAudio = contentBlocker?.backgroundPlayback ?? false
        wv.requestMediaPlaybackState { [weak self, weak wv] state in
            guard let self, let wv, !self.isFrontmost, !self.keepActiveInBackground, self.loadedWebView === wv else { return }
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
                    self.noteInteractionStateChanged()
                    let t = wv.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let newTitle = t.isEmpty ? (wv.url?.host ?? (self.isPrivate ? "Private Tab" : "New Tab")) : t
                    if self.title != newTitle { self.title = newTitle }
                    // `didFinish` records the visit with whatever title WebKit had then, often none yet (the
                    // History entry fell back to the host name); a title set later updates that entry.
                    if !t.isEmpty, !self.navigationInFlight, let url = wv.url?.absoluteString {
                        if !self.isDisappearing { self.onPageTitleChanged?(t, url, self.isPrivate) }
                    }
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.noteInteractionStateChanged()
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
                            // In-page route change: the new screen may have other edge bars.
                            if self.isFrontmost { self.schedulePageEdgeSettlePasses() }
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
                                } else if self.translationState == .idle,
                                          self.lastLanguageDetectionURL != newURLString {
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
                    self.noteInteractionStateChanged()
                    let value = wv.canGoBack
                    if self.canGoBack != value { self.canGoBack = value }
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.noteInteractionStateChanged()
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
        guard !isClosed else { return }
        adoptConfiguration(for: url)
        if showsFavoritesPage { showsFavoritesPage = false }
        loadGeneration &+= 1
        let generation = loadGeneration
        let store = webViewConfiguration.websiteDataStore
        if GoogleDarkTheme.prepareIfNeeded(for: url, store: store, isPrivate: isPrivate, completion: { [weak self] in
            guard let self, self.loadGeneration == generation, !self.isSleeping else { return }
            self.isRestoringScrollPosition = false
            self.webView.load(URLRequest(url: url))
        }) {
            // Replaces a restore still in flight (WebKit doesn't always report that one as cancelled).
            isRestoringScrollPosition = false
            webView.load(URLRequest(url: url))
        }
    }

    /// Shows a saved `.webarchive` (`openOfflineArchive`). Like `loadPage`, it swaps an extension page's web view for an
    /// ordinary one first (WebKit cancels anything else in it) and supersedes a load still waiting for its cookie.
    func loadOfflineArchive(_ data: Data, fileURL: URL) {
        guard !isClosed else { return }
        appLoadAt = CACurrentMediaTime()
        adoptConfiguration(for: fileURL)
        if showsFavoritesPage { showsFavoritesPage = false }
        loadGeneration &+= 1
        isRestoringScrollPosition = false
        webView.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: fileURL)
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
        } else if let opener = openerTab, let manager = tabManager {
            let shouldCloseChild = !canGoForward
                && !manager.isInSplitPair(id)
                && (liveWebView?.backForwardList.backList.isEmpty ?? true)
            manager.selectTab(opener)
            if shouldCloseChild && !isDisappearing {
                manager.closeTab(self)
            }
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

    /// Crisp tab-overview previews, capped for memory and disk use on larger displays.
    static var snapshotWidth: CGFloat { min(UIScreen.main.bounds.width, 430) }
    private static var snapshotScale: CGFloat { min(UIScreen.main.scale, 2) }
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
        let targetWidth = Self.snapshotWidth
        let targetScale = Self.snapshotScale
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            // The 3x → 2x redraw of a full-screen preview costs several ms; done on the main thread it landed a
            // frame or two after every tab switch (the previous tab's preview), i.e. mid-slide / mid Tab Switcher
            // dismissal, and dropped frames. Scale off-main, then publish on main.
            Task.detached(priority: .userInitiated) {
                let scaled = image.map { Self.downscaledSnapshot($0, width: targetWidth, scale: targetScale) }
                await MainActor.run {
                    defer { request.callbacks.forEach { $0() } }
                    guard let self, self.previewRequest === request else { return }
                    self.previewRequest = nil
                    if let scaled, let view = request.view, self.loadedWebView === view {
                        self.snapshot = scaled
                        // Lets `TabSessionStore` tell a new preview from the one it last wrote.
                        self.snapshotVersion &+= 1
                    }
                }
            }
        }
    }

    /// Longest side, in pixels, of an older Private tab's preview (see `compactPrivatePreview`).
    private static let compactPreviewPixels: CGFloat = 600

    /// Private previews are never written to disk, so an older one can't be dropped and read back like a regular tab's:
    /// it's shrunk in memory instead. `snapshotVersion` stays: this isn't a new capture.
    func compactPrivatePreview() {
        guard isPrivate, !isFrontmost, let full = snapshot else { return }
        let longest = max(full.size.width, full.size.height)
        guard longest * full.scale > Self.compactPreviewPixels + 1 else { return }
        let width = (full.size.width * Self.compactPreviewPixels / longest).rounded()
        Task { @MainActor [weak self] in
            let small = await Task.detached(priority: .utility) {
                Self.downscaledSnapshot(full, width: width, scale: 1)
            }.value
            // Not for a tab that's back on screen or was captured again meanwhile.
            guard let self, !self.isFrontmost, self.snapshot === full else { return }
            self.snapshot = small
        }
    }

    /// Normalizes a WebKit snapshot to the screen-width target at up to 2x scale. Thread-safe (no UIKit state).
    nonisolated private static func downscaledSnapshot(_ image: UIImage, width targetWidth: CGFloat, scale snapshotScale: CGFloat) -> UIImage {
        guard image.size.width > 0, image.size.height > 0 else { return image }
        let width = min(targetWidth, image.size.width)
        let size = CGSize(width: width, height: max(1, (image.size.height * width / image.size.width).rounded()))
        if image.scale == snapshotScale, image.size == size { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = snapshotScale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    var isTranslatedPage: Bool {
        translatedLanguage != nil
    }

    /// "Translate with AI": uses the provider/model currently selected for Spark (`config`). Bridges go
    /// through their `/translate` endpoint; every direct provider goes through `translator`, which reuses
    /// Spark's key/endpoint resolution and `PrivacyNetwork.session`.
    func translateInPlace(
        to languageName: String,
        config: AgentRunConfig,
        translator: AgentTakeoverController
    ) {
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else {
            translateError = "AI translation is disabled in Private tabs."
            return
        }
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
                if !config.provider.isBridge {
                    translated = try await translator.translateTexts(texts, into: languageName, config: config)
                } else {
                    var cleanedBase = config.bridgeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    let trimmedToken = config.bridgeToken.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else { return }
        let target = PageTranslationBridge.preferredTargetLanguage()
        translatePage(targetCode: target.code, targetName: target.name)
    }

    func selectPersistentTargetLanguage(code: String, name: String) {
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else { return }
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
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else { return }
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
            // `loadedWebView`: a tab that went to sleep meanwhile must not be woken by a stale translation start.
            // Ends in `0` so the async call never bridges an `undefined` result (traps on older WebKit overlays).
            _ = try? await self.loadedWebView?.evaluateJavaScript(
                "window.__prisimTranslator && window.__prisimTranslator.start(\(escapedID), \(escapedTarget)); 0;",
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
                let translated = try await self.translateBatch(items, from: sourceCode, to: targetCode)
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

    /// iOS 18+ prefers on-device Apple Translation when the language pair is installed; otherwise (or on any
    /// on-device failure) uses the network backend.
    private func translateBatch(
        _ items: [(id: String, text: String)],
        from sourceCode: String?,
        to targetCode: String
    ) async throws -> [(id: String, text: String)] {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            if let onDevice = try? await AppleTranslationBridge.shared.translate(
                batch: items, from: sourceCode, to: targetCode
            ) {
                return onDevice
            }
        }
        #endif
        return try await NetworkPageTranslator().translate(batch: items, from: sourceCode, to: targetCode)
    }

    private func applyTranslatedItems(_ items: [(id: String, text: String)], sessionID: String) {
        guard translationSessionID == sessionID, !items.isEmpty else { return }
        let payload = items.map { ["id": $0.id, "text": $0.text] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8),
              let idJSON = try? JSONSerialization.data(withJSONObject: [sessionID]),
              let idQuoted = String(data: idJSON, encoding: .utf8).map({ String($0.dropFirst().dropLast()) }),
              let webView = loadedWebView else { return }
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

    /// A `PageTranslationMessageHandler` message from this tab's own web view.
    func handleTranslationScriptMessage(_ body: Any) {
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else { return }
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
        guard !AIPrivacyGate.blocksAI(isPrivate: isPrivate) else {
            detectedForeignLanguage = nil
            return
        }
        guard isFrontmost,
              !showsFavoritesPage,
              let url = webView.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            detectedForeignLanguage = nil
            return
        }
        let pageURLString = url.absoluteString
        lastLanguageDetectionURL = pageURLString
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
               !AIPrivacyGate.blocksAI(isPrivate: self.isPrivate),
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
        noteInteractionStateChanged()
        // Finish the loading bar right away (WebKit's own isLoading / estimatedProgress KVO can trail didFinish).
        progressState.update(1, force: true)
        pageFinishedAt = CACurrentMediaTime()
        settleFreshPageTopAlignment(webView)
        // A page whose own scripts rewrote the root style gets the zoom back once it has settled.
        if abs(pageZoom - 1.0) > 0.001 { applyPageZoom() }
        if let url = webView.url?.absoluteString {
            let pageTitle = webView.title ?? url
            if !isDisappearing { onPageVisited?(pageTitle, url, isPrivate) }
        }
        #if DEBUG || PRISIM_BENCH
        PerfBench.mark("first-page-finished")
        #endif
        if isFrontmost, needsPageBackgroundSampling {
            syncPageBackgroundColor(webView)
            schedulePageEdgeSettlePasses()
        }
        detectPageLanguageIfNeeded(webView)
        if SponsorBlock.isEnabled { SponsorBlock.refresh(in: self) }
        // No preview here: one is taken when the tab is left, goes to sleep, or the Tab Switcher opens.
    }

    /// Re-samples the page's background after something restyled it in place (Website Dark Mode toggled live).
    func refreshPageBackgroundColor() {
        guard isFrontmost, needsPageBackgroundSampling, let webView = loadedWebView else { return }
        syncPageBackgroundColor(webView)
    }

    func resetPageEdgeLayout() {
        edgeSampleToken &+= 1
        edgeLayoutCarriedOver = false
        if pageEdgeLayout != .edgeToEdge { pageEdgeLayout = .edgeToEdge }
    }

    /// A document of the same site committed: samples of the previous one are dropped, but its edges stay until this
    /// document's first sample. (Dropping them re-laid out the page twice on every in-site navigation.)
    private func carryOverPageEdgeLayout() {
        edgeSampleToken &+= 1
        edgeLayoutCarriedOver = pageEdgeLayout != .edgeToEdge
    }

    private static func isScrolling(_ webView: WKWebView) -> Bool {
        webView.scrollView.isDragging || webView.scrollView.isDecelerating
    }

    /// One edge sample for the current document, put off while the user scrolls: changing the obscured insets then
    /// re-lays out the page under the finger.
    private func resamplePageEdges(token: UInt64, generation: UInt64) {
        guard edgeSampleToken == token, edgeSettleGeneration == generation,
              isFrontmost, !showsFavoritesPage, needsPageBackgroundSampling,
              let webView = loadedWebView, webView.url != nil else { return }
        if Self.isScrolling(webView) {
            resamplePageEdgesAfterScrolling()
        } else {
            syncPageBackgroundColor(webView)
        }
    }

    /// Checks back shortly until scrolling has stopped, then samples once. At most one check is pending.
    private func resamplePageEdgesAfterScrolling() {
        let token = edgeSampleToken
        let generation = edgeSettleGeneration
        guard edgeScrollRecheckGeneration != generation else { return }
        edgeScrollRecheckGeneration = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            if self.edgeScrollRecheckGeneration == generation { self.edgeScrollRecheckGeneration = nil }
            self.resamplePageEdges(token: token, generation: generation)
        }
    }

    /// A few delayed re-samples so SPAs that mount their header / bottom bar after `didFinish` (or after an in-page
    /// route change) are caught. A newer call replaces the pending passes. Never runs per scroll frame.
    private func schedulePageEdgeSettlePasses() {
        guard Self.samplesPageEdges else { return }
        let token = edgeSampleToken
        edgeSettleGeneration &+= 1
        let generation = edgeSettleGeneration
        for delay in [0.4, 1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.resamplePageEdges(token: token, generation: generation)
            }
        }
    }

    /// Edge bars only drive the iOS 26 bottom-bar layout (`obscuredContentInsets`); older systems and other layouts
    /// never publish anything but `.edgeToEdge`.
    private static var samplesPageEdges: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return UserDefaults.standard.object(forKey: AppDefaults.bottomBarEnabledKey) as? Bool
            ?? AppDefaults.bottomBarEnabled
    }

    private static func color(from value: Any?) -> UIColor? {
        guard let arr = value as? [NSNumber], arr.count >= 3 else { return nil }
        return UIColor(red: CGFloat(arr[0].doubleValue) / 255.0,
                       green: CGFloat(arr[1].doubleValue) / 255.0,
                       blue: CGFloat(arr[2].doubleValue) / 255.0,
                       alpha: 1.0)
    }

    /// Read-only page sampler: the page background, plus (iOS 26 bottom-bar layout) Safari's edge heuristics:
    /// - `top` / `bottom`: a visible, full-width (>= 70% of `innerWidth`), 28–160 pt tall `position: fixed|sticky`
    ///   element within 8 px of the top / bottom edge: its opaque computed background, or `[]` when that is translucent
    ///   (kept clear of the chrome, but a translucent header never gets a slab). Found by hit-testing three points just
    ///   inside each edge and walking up to the fixed ancestor (no full-DOM scan). Elements with `opacity: 0`,
    ///   `visibility: hidden` or no background at all are ignored.
    /// - `fullApp`: a visible `<canvas>` / `<iframe>` covers >= 60% of the viewport, or the page doesn't scroll
    ///   vertically and either has a top bar or is built as one viewport-high box (`100vh` / `100dvh` / `inset: 0`)
    ///   reaching the bottom edge. `innerHeight` leaves out our top `contentInset` but `100dvh` doesn't, so heights are
    ///   compared with the web view's own height too.
    private func syncPageBackgroundColor(_ webView: WKWebView) {
        let sampleEdges = Self.samplesPageEdges && tabManager?.isSplitViewActive != true && !showsFavoritesPage
        // Web view height, and the part of it below the top inset, as multiples of its width (so they hold at any page
        // scale). Neither depends on the edges being obscured, so repeated samples agree with each other.
        let size = webView.bounds.size
        let fullRatio = size.width > 0 ? size.height / size.width : 0
        let restRatio = size.width > 0 ? max(0, size.height - webView.scrollView.contentInset.top) / size.width : 0
        let js = """
        (function(sampleEdges, fullRatio, restRatio){
            function parseRGBA(str) {
                if (!str || str === 'transparent') return null;
                var m = str.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);
                if (!m) return null;
                var a = m[4] !== undefined ? parseFloat(m[4]) : 1;
                if (a < 0.1) return null;
                return [parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10), a];
            }
            function pageBackground() {
                var c = parseRGBA(getComputedStyle(document.body).backgroundColor)
                     || parseRGBA(getComputedStyle(document.documentElement).backgroundColor);
                if (c) return c;
                // No page background: WebKit shows the canvas colour, which is dark for dark-scheme pages. Hard-coding
                // white painted a light strip above (and a light status-bar fade over) those pages. Light default text
                // on the root means a dark canvas.
                var t = parseRGBA(getComputedStyle(document.documentElement).color);
                var darkCanvas = t && (0.2126 * t[0] + 0.7152 * t[1] + 0.0722 * t[2]) / 255 > 0.6;
                return darkCanvas ? [0, 0, 0, 1] : [255, 255, 255, 1];
            }
            var bg = document.body ? pageBackground() : null;
            if (!bg) return null;
            if (!sampleEdges || !document.body || !document.elementsFromPoint) return { bg: bg };
            var W = window.innerWidth, H = window.innerHeight;
            if (W < 1 || H < 1) return { bg: bg };
            var EDGE = 8;
            function hiddenStyle(cs) {
                return cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) < 0.05;
            }
            // `chain`: the hit element up to (and including) the fixed bar. The bar's own background wins, then the
            // nearest full-width descendant that paints an opaque one.
            function barColor(bar, chain, atTop) {
                var cs = getComputedStyle(bar);
                if (hiddenStyle(cs)) return null;
                if (cs.position === 'sticky') {
                    var inset = parseFloat(atTop ? cs.top : cs.bottom);
                    if (isNaN(inset) || inset > EDGE) return null;
                }
                var r = bar.getBoundingClientRect();
                if (r.width < W * 0.7 || r.height < 28 || r.height > 160) return null;
                if (atTop ? Math.abs(r.top) > EDGE : Math.abs(r.bottom - H) > EDGE) return null;
                for (var p = bar.parentElement; p && p !== document.documentElement; p = p.parentElement) {
                    if (parseFloat(getComputedStyle(p).opacity) < 0.05) return null;
                }
                for (var i = chain.length - 1; i >= 0; i--) {
                    var el = chain[i];
                    var ecs = i === chain.length - 1 ? cs : getComputedStyle(el);
                    if (hiddenStyle(ecs)) return null;
                    var er = i === chain.length - 1 ? r : el.getBoundingClientRect();
                    if (er.width < W * 0.7) continue;
                    var c = parseRGBA(ecs.backgroundColor);
                    if (c) return c[3] >= 0.9 ? [c[0], c[1], c[2]] : [];
                }
                return null;
            }
            function edgeBar(y, atTop) {
                var rejected = [], translucent = null;
                var xs = [W * 0.25, W * 0.5, W * 0.75];
                for (var i = 0; i < xs.length; i++) {
                    var stack = document.elementsFromPoint(xs[i], y);
                    for (var j = 0; j < stack.length && j < 6; j++) {
                        var hit = stack[j];
                        if (hit === document.body || hit === document.documentElement) break;
                        var skip = false;
                        for (var k = 0; k < rejected.length; k++) {
                            if (rejected[k].contains(hit)) { skip = true; break; }
                        }
                        if (skip) continue;
                        var chain = [], bar = null;
                        for (var n = hit; n && n !== document.body && n !== document.documentElement; n = n.parentElement) {
                            chain.push(n);
                            var pos = getComputedStyle(n).position;
                            if (pos === 'fixed' || pos === 'sticky') { bar = n; break; }
                        }
                        // Ordinary page content is painted on top here: no edge bar at this point.
                        if (!bar) break;
                        var color = barColor(bar, chain, atTop);
                        if (color && color.length) return color;
                        if (color) translucent = color;
                        rejected.push(bar);
                    }
                }
                return translucent;
            }
            var top = edgeBar(2, true);
            var bottom = edgeBar(H - 2, false);
            var se = document.scrollingElement || document.documentElement;
            // The viewport's overflow comes from <html>, or from <body> when <html> is `visible`; `hidden` / `clip`
            // there means the document never scrolls even if (clipped) content reports a taller `scrollHeight`.
            var rootOverflow = getComputedStyle(document.documentElement).overflowY;
            if (rootOverflow === 'visible') rootOverflow = getComputedStyle(document.body).overflowY;
            var locked = rootOverflow === 'hidden' || rootOverflow === 'clip';
            var fullH = Math.max(H, W * fullRatio), restH = Math.max(H, W * restRatio);
            function viewportHigh(el) {
                var r = el.getBoundingClientRect();
                if (r.width < W * 0.9 || Math.min(Math.abs(r.top), Math.abs(r.top + window.scrollY)) > EDGE) return false;
                return [H, restH, fullH].some(function(h) { return Math.abs(r.height - h) <= 2; });
            }
            // A viewport-high box under the bottom edge. <body> only counts while the page is locked:
            // `min-height: 100vh` on it is common on ordinary short pages.
            function appBox() {
                if (locked && viewportHigh(document.body)) return true;
                if (se.scrollHeight > fullH + 16) return false;
                var xs = [W * 0.25, W * 0.5, W * 0.75];
                for (var i = 0; i < xs.length; i++) {
                    var n = document.elementFromPoint(xs[i], H - 2);
                    for (; n && n !== document.body && n !== document.documentElement; n = n.parentElement) {
                        if (viewportHigh(n)) return true;
                    }
                }
                return false;
            }
            // 16 px of slack: a subpixel height or a border can push a full-height app a few px past the viewport.
            var scrolls = !locked && se.scrollHeight > restH + 16;
            var fullApp = (!scrolls && !!top) || appBox();
            if (!fullApp) {
                // A full-viewport <canvas> or <iframe> (e.g. a WebGL viewer hosted in a frame) is an app surface
                // even when a hidden/side panel pushes `scrollHeight` past `innerHeight`.
                var surfaces = document.querySelectorAll('canvas, iframe');
                for (var c = 0; c < surfaces.length && c < 24; c++) {
                    var cr = surfaces[c].getBoundingClientRect();
                    var w = Math.max(0, Math.min(cr.right, W) - Math.max(cr.left, 0));
                    var h = Math.max(0, Math.min(cr.bottom, H) - Math.max(cr.top, 0));
                    if (w * h >= W * H * 0.6 && !hiddenStyle(getComputedStyle(surfaces[c]))) { fullApp = true; break; }
                }
            }
            return { bg: bg, edge: { top: top, bottom: bottom, fullApp: fullApp } };
        })(\(sampleEdges ? "true" : "false"), \(fullRatio), \(restRatio))
        """
        let token = edgeSampleToken
        // Isolated client world: the page's own scripts can't override `getComputedStyle` / `elementsFromPoint`
        // there to forge the chrome's bar colours (the DOM and computed styles read are the same).
        webView.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self, weak webView] evaluation in
            guard case .success(let result) = evaluation,
                  let dict = result as? [String: Any], let color = Self.color(from: dict["bg"]) else {
                Task { @MainActor in
                    // Nothing to sample (no body, scripts unavailable): don't keep the previous document's edges.
                    guard let self, self.edgeSampleToken == token, self.edgeLayoutCarriedOver else { return }
                    self.resetPageEdgeLayout()
                }
                return
            }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            var edgeLayout = PageEdgeLayout.edgeToEdge
            if let edge = dict["edge"] as? [String: Any] {
                let fullApp = (edge["fullApp"] as? Bool) ?? false
                // Bars are arrays, empty without a solid colour. `viewport-fit=cover` pages are no exception: WebKit
                // takes the obscured area out of `env(safe-area-inset-*)`, so they don't pad for it a second time.
                edgeLayout.obscuresBottom = edge["bottom"] is [Any] || fullApp
                edgeLayout.obscuresTop = edge["top"] is [Any] || edgeLayout.obscuresBottom
                edgeLayout.topBarColor = Self.color(from: edge["top"])
                edgeLayout.bottomBarColor = Self.color(from: edge["bottom"])
            }
            Task { @MainActor in
                guard let webView else { return }
                webView.backgroundColor = color
                webView.scrollView.backgroundColor = color
                webView.underPageBackgroundColor = color
                let isLight = luminance > 0.55
                if let self, self.pageBackgroundColor != color { self.pageBackgroundColor = color }
                if let self, self.isLightPageBackground != isLight { self.isLightPageBackground = isLight }
                // A result from before the current document committed is stale; a Favorites tab stays edge-to-edge.
                if let self, self.edgeSampleToken == token {
                    let layout = self.showsFavoritesPage ? .edgeToEdge : edgeLayout
                    if self.pageEdgeLayout == layout {
                        self.edgeLayoutCarriedOver = false
                    } else if !self.showsFavoritesPage, Self.isScrolling(webView) {
                        // Scrolling started before the sample came back: take a fresh one once it stops.
                        self.resamplePageEdgesAfterScrolling()
                    } else {
                        self.edgeLayoutCarriedOver = false
                        self.pageEdgeLayout = layout
                    }
                }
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
            switch navigationAction.navigationType {
            case .backForward: nextCommitStartsAtTop = false
            case .reload: nextCommitStartsAtTop = webView.scrollView.contentOffset.y <= 1
            default: nextCommitStartsAtTop = true
            }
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
                request: request, suggestedFilename: nil, from: webView, isPrivate: isPrivate, isDisappearing: isDisappearing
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
        if let url = request.url, let scheme = url.scheme?.lowercased() {
            // Leaving an extension page for the web: WebKit would cancel it here, so load it in an ordinary web view
            // (where it goes through every check below).
            if isMainFrame, extensionPageHost != nil, scheme == "http" || scheme == "https" {
                decisionHandler(.cancel, preferences)
                let opensNewWindow = navigationAction.targetFrame == nil
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    // WebKit drops a new-window link here without ever calling `createWebViewWith`.
                    if opensNewWindow {
                        self.tabManager?.openTab(url: url, isPrivate: self.isPrivate, openedBy: self)
                    } else {
                        self.appLoad(url)
                    }
                }
                return
            }
            // Extension pages are local files. WebKit itself refuses the ones a web page isn't allowed to open.
            if scheme == Self.webExtensionScheme {
                decisionHandler(.allow, preferences)
                return
            }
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
               lastTouchAt: (webView as? TouchTrackingWebView)?.lastTouchAt ?? 0,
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
            // Google's native dark theme (`PREF=f6=400`): restored tabs, reloads, link taps and redirects to a Google
            // host never pass through `loadPage`, so they loaded white on a new / cleared store. Hold the decision
            // until the cookie is committed (first Google navigation per store only; afterwards this is synchronous).
            if isMainFrame,
               !GoogleDarkTheme.prepareIfNeeded(
                   for: url, store: webView.configuration.websiteDataStore, isPrivate: isPrivate,
                   completion: { decisionHandler(Self.allowWithoutTryingAppLink, preferences) }
               ) {
                return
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
        // Private tabs never persist the site to the App Links allow list (UserDefaults would record the visit).
        if always, !isPrivate { AppOpenerManager.shared.alwaysAllow(url) }
        AppOpenerManager.openUniversalLink(url) { _ in }
    }

    /// Schemes WebKit renders itself; anything else is handed to another app.
    private static let inBrowserSchemes: Set<String> = [
        "http", "https", "about", "data", "blob", "file", "javascript", webExtensionScheme,
    ]
    static let webExtensionScheme = "webkit-extension"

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
        let appActive = UIApplication.shared.applicationState == .active
        DiagnosticsManager.shared.recordContentProcessTermination(
            frontmost: isFrontmost, crashesInLast30s: recentCrashes.count, willReload: willReload, appActive: appActive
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
        // Its subframes (and any `fN_eM` refs) belong to the old document.
        AgentFrameTracker.resetFrames(for: webView)
        // Hide Distracting Items is session-only: a new document (or a reload) shows everything again.
        if isHidingDistractions { isHidingDistractions = false }
        if hiddenDistractionCount != 0 { hiddenDistractionCount = 0 }
        if showsFavoritesPage { showsFavoritesPage = false }
        // Another site starts edge-to-edge until its own bars have been sampled; the same site keeps its edges until
        // then. A PDF / media document has no page bars of its own.
        if let host = webView.url?.host?.lowercased(), !host.isEmpty, pendingMediaOffer == nil,
           host == lastCommittedURL?.host?.lowercased() {
            carryOverPageEdgeLayout()
        } else {
            resetPageEdgeLayout()
        }
        noteInteractionStateChanged()
        endWakePreview(after: 0.15)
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
        let startsAtTop = nextCommitStartsAtTop && !isRestoringScrollPosition
        nextCommitStartsAtTop = true
        isRestoringScrollPosition = false
        if startsAtTop {
            beginFreshPageTopAlignment(webView)
        } else {
            endFreshPageTopAlignment()
        }
    }

    // MARK: Fresh pages start below the status bar

    /// A page that scrolls itself to the top while it loads (`scrollTo(0, 0)`) ends up at `contentOffset.y == 0`: WebKit
    /// allows for `obscuredContentInsets` (zero on normal pages), not for our top `contentInset`, so the page's first
    /// ~62 pt sat under the status bar. That can happen any time after `didCommit`, also after `didFinish`, hence the
    /// observation; correcting it right in the callback avoids a visible jump. Any other scroll (`#anchor`, script)
    /// lands elsewhere and is left alone.
    private func beginFreshPageTopAlignment(_ webView: WKWebView) {
        endFreshPageTopAlignment()
        freshPageCommittedAt = CACurrentMediaTime()
        freshPageTopObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self, weak webView] _, _ in
            MainActor.assumeIsolated {
                guard let self, let webView else { return }
                // Exactly 0, so a frame of an animated scroll passing by isn't mistaken for it.
                self.alignFreshPageToTop(webView, tolerance: 0.01)
            }
        }
        // Already at 0 (left there by the previous page): staying there wouldn't change the offset, so nothing would fire.
        alignFreshPageToTop(webView, tolerance: 1)
    }

    private func alignFreshPageToTop(_ webView: WKWebView, tolerance: CGFloat) {
        let scrollView = webView.scrollView
        // The user took over: whatever position they leave the page at is theirs.
        if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            || ((webView as? TouchTrackingWebView)?.lastTouchAt ?? 0) > freshPageCommittedAt {
            endFreshPageTopAlignment()
            return
        }
        let top = scrollView.contentInset.top
        guard top > 0, abs(scrollView.contentOffset.y) <= tolerance else { return }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: -top), animated: false)
    }

    /// The page finished (or stopped) loading: checks once more, then stops watching a few seconds later (scripts that
    /// set the page up often run after `didFinish`). A touch ends it sooner.
    private func settleFreshPageTopAlignment(_ webView: WKWebView) {
        guard freshPageTopObservation != nil else { return }
        alignFreshPageToTop(webView, tolerance: 1)
        let committedAt = freshPageCommittedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.freshPageCommittedAt == committedAt else { return }
            self.endFreshPageTopAlignment()
        }
    }

    private func endFreshPageTopAlignment() {
        freshPageTopObservation?.invalidate()
        freshPageTopObservation = nil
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
                   isPrivate: isPrivate,
                   isDisappearing: isDisappearing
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
            request: request, suggestedFilename: offer.filename, from: webView, isPrivate: isPrivate, isDisappearing: isDisappearing
        )
        if !started {
            // blob: / data: documents: WebKit downloads those itself.
            let filename = offer.filename
            let isPrivate = isPrivate
            let isDisappearing = isDisappearing
            webView.startDownload(using: request) { [weak downloadManager] download in
                downloadManager?.track(download, suggestedFilename: filename, isPrivate: isPrivate, isDisappearing: isDisappearing)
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
        downloadManager?.track(download, suggestedFilename: suggested, isPrivate: isPrivate, isDisappearing: isDisappearing)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        let suggested = navigationResponse.response.suggestedFilename ?? navigationResponse.response.url?.lastPathComponent ?? "download"
        downloadManager?.track(download, suggestedFilename: suggested, isPrivate: isPrivate, isDisappearing: isDisappearing)
    }

    /// Host to strip from a WebKit error description before it's logged (never logged itself).
    private func diagnosticsHost(of webView: WKWebView) -> String? {
        webView.url?.host ?? URL(string: urlString)?.host
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        endWakePreview()
        navigationInFlight = false
        settleFreshPageTopAlignment(webView)
        let nsError = error as NSError
        DiagnosticsManager.shared.recordNavigationFailure(error, provisional: false, pageHost: diagnosticsHost(of: webView))
        if nsError.code != NSURLErrorCancelled {
            print("[BrowserTab] Navigation failed: \(error.localizedDescription)")
            if let failure = BrowserPageError.forLoadFailure(error) { pageError = failure }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        endWakePreview()
        navigationInFlight = false
        isRestoringScrollPosition = false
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
        // Spark takeover: accept, and report it in the next observation. Otherwise unchanged.
        if AgentFrameTracker.interceptDialog("alert", message: message, in: webView) { completionHandler(); return }
        presentDialog(.alert, message: message, frame: frame) { _, _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        // Spark takeover: dismiss safely (never confirms destructive prompts on the user's behalf).
        if AgentFrameTracker.interceptDialog("confirm", message: message, in: webView) { completionHandler(false); return }
        presentDialog(.confirm, message: message, frame: frame) { confirmed, _ in completionHandler(confirmed) }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        if AgentFrameTracker.interceptDialog("prompt", message: prompt, in: webView) { completionHandler(nil); return }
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
            let openDisappearing = UIAction(title: "Open in Disappearing Tab", image: UIImage(systemName: "hourglass")) { _ in
                self?.tabManager?.openInDisappearingTab(url)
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
                ? [openTab, openPrivate, openDisappearing, openSplit, copy, openInApp]
                : [openTab, openPrivate, openDisappearing, copy, openInApp]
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
        guard !isSleeping, !isFrontmost, !keepActiveInBackground, tabManager?.keepsTabAwake?(self) != true,
              tabManager?.isInSplitPair(id) != true else { return }
        if loadedWebView?.url == nil {
            // Never loaded (e.g. a restored tab) or a blank Start Page tab: nothing to snapshot. Leave a load in
            // flight alone; otherwise release the blank web view (or mark a web-view-less tab asleep) so a
            // background tab holds no WKWebView.
            guard !(loadedWebView?.isLoading ?? false) else { return }
            if loadedWebView != nil { releaseWebView() } else { isSleeping = true }
            return
        }
        if capturingSnapshot {
            pending = true
            captureSnapshot { [weak self, weak original = loadedWebView] in
                defer { completion?() }
                guard let self, let original, self.loadedWebView === original,
                      !self.keepActiveInBackground,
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
        if pendingInitialURL != nil, !showsFavoritesPage { beginWakePreview() }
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
        if let url = startPageFallbackURL, !isDownloadOnly(url) { return url }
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
        PageTranslationMessageHandler.shared.install(on: ucc)
        // Spark cross-origin frame tracker (`.defaultClient` only; stateless shared handler, remove-then-add guards
        // duplicates on a shared controller). Skipped while AI is blocked for this Private tab.
        ucc.removeScriptMessageHandler(forName: AgentFrameBridge.handlerName, contentWorld: .defaultClient)
        if !AIPrivacyGate.blocksAI(isPrivate: isPrivate) {
            ucc.add(AgentFrameMessageHandler.shared, contentWorld: .defaultClient, name: AgentFrameBridge.handlerName)
        }
        setupObservations()
        return wv
    }

    /// True when another open tab shares this tab's dedicated store (a popup opened from a Disappearing Tab
    /// inherits the opener's configuration and store).
    private var disappearingStoreIsShared: Bool {
        guard let store = disappearingDataStore, let tabManager else { return false }
        return tabManager.tabs.contains { $0.id != id && $0.disappearingDataStore === store }
    }

    /// Permanently tears down this disappearing tab and wipes its dedicated in-memory store. The store is left
    /// alone while a popup that shares it is still open; the last tab using it wipes it.
    func releaseWebViewForDisappearance() {
        isFrontmost = false
        teardownForClose()
        if let store = disappearingDataStore, !disappearingStoreIsShared {
            ProxyRelayManager.shared.unregisterDedicatedStore(store)
            GoogleDarkTheme.clearCache(for: store)
            let types = WKWebsiteDataStore.allWebsiteDataTypes()
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {}
        }
        snapshot = nil
        savedInteractionState = nil
        hasPersistedInteractionState = false
    }

    private func releaseWebView() {
        // The tab may have been selected (or slept) while the preview was being taken.
        guard !isSleeping, !isFrontmost, tabManager?.isInSplitPair(id) != true, let old = loadedWebView else { return }
        let savedURL = restorableURL
        // Back/forward history + scroll offset, so `wake()` restores the page without starting over.
        if old.url != nil { savedInteractionState = old.interactionState }
        tearDownWebView(old)
        pendingInitialURL = savedURL
        replaysSavedAddress = savedURL != nil
        isSleeping = true
        // Views host `tab.webView` per tab without observing each tab; have them pick up the new instance.
        tabManager?.objectWillChange.send()
    }

    /// The user closed this tab: sound and video stop right away (Keep Active in Background and Background Audio only
    /// apply to open tabs) and the web view goes. Call it after `rememberClosedTab`, which reads the live back/forward
    /// list for Recently Closed.
    func teardownForClose() {
        isClosed = true
        isFrontmost = false
        keepActiveInBackground = false
        clearPageCallbacks()
        dismissPendingDialog()
        pendingInitialURL = nil
        if let old = loadedWebView { tearDownWebView(old) }
    }

    /// Stops everything `old` is doing, detaches it from the tab and the screen, and resets the page state.
    private func tearDownWebView(_ old: TouchTrackingWebView) {
        // Suspending also keeps the page from starting again while its process winds down.
        old.pauseAllMediaPlayback(completionHandler: nil)
        old.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        old.closeAllMediaPresentations(completionHandler: nil)
        mediaSuspended = false

        loadGeneration &+= 1
        resetTranslationState()
        AgentFrameTracker.discard(for: old)
        appLinkOffer = nil
        dismissPendingDialog()
        old.stopLoading()
        observations.forEach { $0.invalidate() }
        observations = []
        endFreshPageTopAlignment()
        nextCommitStartsAtTop = true
        isRestoringScrollPosition = false
        old.navigationDelegate = nil
        old.uiDelegate = nil
        old.removeFromSuperview()
        endWakePreview()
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
    private var backgroundObserver: NSObjectProtocol?
    /// Low Power Mode / Auto-Close Tabs check every 5 minutes while the app is in use (a timer that does nothing
    /// when both are off; iOS suspends it with the app).
    private var maintenanceTimer: Timer?
    private var drainingIdleTabs = false
    private var startedLaunchLoads = false
    private var isDiscardingDisappearing = false

    /// A closed regular tab that can be reopened (Shake to Undo, "Reopen Closed Tab"). Private tabs are never kept.
    struct ClosedTab: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
        let index: Int
        let interactionState: Any?
        /// The Tab Group it was in (nil: ungrouped), so Reopen Closed Tab puts it back there.
        var groupID: UUID? = nil
        /// When it was closed (Clear Browsing Data for a time range).
        var closedAt = Date()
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
            // Closed tabs' card thumbnails go with them.
            let remaining = Set(tabs.map(\.id))
            for gone in oldValue where !remaining.contains(gone.id) { TabCardThumbnailCache.evict(gone.id) }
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
            // What was on screen: the tab being left and, in Split View, both panes (which stay when only the focus
            // moves between them). Disappearing tabs among them go once they're really off screen.
            let wasOnScreen = Set([oldValue, splitPrimaryTabID, splitSecondaryTabID].compactMap { $0 })
            syncSplitPairWithActiveTab(leaving: oldValue)
            refreshFrontmost()
            discardDisappearingTabsOffScreen(among: wasOnScreen)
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
            .filter { !$0.isSleeping && !isOnScreen($0.id) && !$0.keepActiveInBackground }
            .sorted { $0.lastSelectedAt > $1.lastSelectedAt }
        for tab in awake.dropFirst(max(0, Self.liveTabLimit - onScreenTabIDs.count)) { tab.sleep() }
    }

    /// Toggles Task Manager's session-only "Keep Active in Background" protection for `tab`.
    /// Enabling wakes a sleeping tab and resumes any suspended media immediately.
    func setKeepActiveInBackground(_ enabled: Bool, for tab: BrowserTab) {
        guard tab.keepActiveInBackground != enabled else { return }
        tab.keepActiveInBackground = enabled
        if enabled {
            tab.wake()
            tab.resumeMediaIfSuspended()
        }
        objectWillChange.send()
    }

    /// Memory warning: only the visible tab and the most recently shown other one stay live (on ~3 GB devices, only
    /// the visible tab; no previews are taken for the rest), and the decoded previews of the other tabs are dropped
    /// once they're safely on disk; they're read back lazily (`diskPreview()`) when the Tab Switcher opens.
    func handleMemoryWarning() {
        let others = tabs
            .filter { !$0.isSleeping && !isOnScreen($0.id) && !$0.keepActiveInBackground }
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
        TabCardThumbnailCache.removeAll()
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
                // Keep the saved tabs asleep and focus a fresh Start Page tab at the end (no website loads).
                restoredTabs.forEach { $0.isSleeping = true }
                let fresh = Self.makeFavoritesTab()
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
        // No saved session: always start on the Start Page (no website loads at launch).
        let firstTab = Self.makeFavoritesTab()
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
        discardDisappearingTabsOffScreen(among: Set(leaving.map(\.id)))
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
        let tab = makeTab(url: url, isPrivate: current.isPrivate, isDisappearing: current.isDisappearing)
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
            // Replace the other pane; the tab that was there stays open in the background (a Disappearing one goes).
            let otherPane: SplitPane = pane == .primary ? .secondary : .primary
            let replaced = tabs.first { $0.id == tabID(for: otherPane) }
            replaced?.lastActiveAt = Date()
            replaced?.captureSnapshot()
            if otherPane == .primary { splitPrimaryTabID = tab.id } else { splitSecondaryTabID = tab.id }
            activateSplitPane(otherPane)
            replaced?.suspendMediaInBackground()
            if let replaced { discardDisappearingTabsOffScreen(among: [replaced.id]) }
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

    /// Leaves Split View. Without `pane`, both tabs stay open and the focused one stays visible (a Disappearing tab in
    /// the other pane goes, as whenever it leaves the screen). With `pane`, that pane stays visible and the other
    /// pane's tab is closed.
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
            discardDisappearingTabsOffScreen(among: [leaving.id])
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

    /// Writes the open regular tabs to disk right away (app going to the background), keeping the app alive until
    /// the queued writes have landed.
    func persistOpenTabsNow() {
        if persistBackgroundTask == .invalid {
            persistBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Prisim.tabs.save") { [weak self] in
                MainActor.assumeIsolated { self?.endPersistBackgroundTask() }
            }
        }
        sessionStore.saveNow(for: self, includingInteractionStates: true)
        TabSessionStore.afterPendingWrites { [weak self] in self?.endPersistBackgroundTask() }
    }

    private var persistBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func endPersistBackgroundTask() {
        guard persistBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(persistBackgroundTask)
        persistBackgroundTask = .invalid
    }

    private func makeTab(url: URL?, isPrivate: Bool, isDisappearing: Bool = false) -> BrowserTab {
        let tab = BrowserTab(initialURL: url, isPrivate: isPrivate, isDisappearing: isDisappearing, deferInitialLoad: true)
        tab.tabManager = self
        tabConfigurator?(tab)
        tab.startInitialLoadIfNeeded()
        return tab
    }

    @discardableResult
    func addTab(url: URL? = URL(string: "https://www.google.com"), isPrivate: Bool = false,
                isDisappearing: Bool = false) -> BrowserTab {
        let tab = makeTab(url: url, isPrivate: isPrivate, isDisappearing: isDisappearing)
        tabs.append(tab)
        activeTabID = tab.id
        return tab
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
    /// loads without being shown (Open Links → In Background). A tab opened by a Disappearing one is Disappearing too
    /// (with its own non-persistent store), unless a Private tab was asked for.
    @discardableResult
    func openTab(url: URL, isPrivate: Bool, openedBy parent: BrowserTab?, isDisappearing: Bool = false,
                 inBackground: Bool = false) -> BrowserTab {
        let inheritsDisappearing = !isPrivate && (isDisappearing || parent?.isDisappearing == true)
        let tab = makeTab(url: url, isPrivate: isPrivate, isDisappearing: inheritsDisappearing)
        tab.openerTabID = parent?.id
        guard inBackground else {
            insertAndActivate(tab, after: parent)
            return tab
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
        return tab
    }

    /// Duplicate (tab overview context menu): opens a new copy of `tab` right after it, of the same kind (Private /
    /// Disappearing) and in the same Tab Group, without switching to it, so the overview stays open with the new card
    /// beside the original (like Safari). A Disappearing copy gets its own fresh non-persistent store (`makeTab`),
    /// and the original isn't left, so it isn't discarded. Never pinned to Essentials or paired in Split View.
    @discardableResult
    func duplicateTab(_ tab: BrowserTab) -> BrowserTab? {
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return nil }
        let url = tab.urlString.isEmpty ? nil : URL(string: tab.urlString)
        let copy: BrowserTab
        if tab.isDisappearing {
            let initialURL = url ?? SearchEngine.current.origin ?? URL(string: "https://www.google.com")!
            copy = makeTab(url: initialURL, isPrivate: false, isDisappearing: true)
        } else if let url {
            copy = makeTab(url: url, isPrivate: tab.isPrivate)
        } else {
            copy = makeStartPageTab(isPrivate: tab.isPrivate)
        }
        if !copy.isPrivate, !copy.isDisappearing, let group = tab.groupID,
           tabGroups.contains(where: { $0.id == group }) {
            copy.groupID = group
        }
        copy.lastActiveAt = Date()
        tabs.insert(copy, at: idx + 1)
        // Not shown: the live-tab limit still applies.
        sleepIdleTabs()
        Haptics.light()
        return copy
    }

    /// Adopts a pop-up / `target=_blank` window as a real tab of the same kind as its opener and returns
    /// its web view to WebKit, which then performs the navigation (keeping `window.opener` intact).
    func openPopupTab(configuration: WKWebViewConfiguration, request: URLRequest, openedBy parent: BrowserTab) -> WKWebView {
        let tab = BrowserTab(initialURL: nil, isPrivate: parent.isPrivate, isDisappearing: parent.isDisappearing, popupConfiguration: configuration,
                             popupExtensionHost: parent.extensionPageHost)
        tab.tabManager = self
        tab.openerTabID = parent.id
        tab.urlString = request.url?.absoluteString ?? ""
        // The configuration shares the opener's content controller, so rules/scripts are already in place;
        // this wires delegates and callbacks.
        tabConfigurator?(tab)
        insertAndActivate(tab, after: parent)
        return tab.webView
    }

    func selectTab(_ tab: BrowserTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        // A Disappearing tab being left goes in `activeTabID.didSet` (it stays while its Split View pane does).
        activeTabID = tab.id
    }

    func addDisappearingTab(url: URL? = nil, fromUser: Bool = true) {
        let initialURL = url ?? SearchEngine.current.origin ?? URL(string: "https://www.google.com")!
        let tab = makeTab(url: initialURL, isPrivate: false, isDisappearing: true)
        tabs.append(tab)
        activeTabID = tab.id
        if fromUser && url == nil && BrowsingPrefs.showKeyboardOnNewTab { pendingAddressFocus = true }
    }

    func openInDisappearingTab(_ url: URL) {
        addDisappearingTab(url: url, fromUser: false)
    }

    private func discardDisappearingTab(_ tab: BrowserTab) {
        guard tab.isDisappearing, let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.clearPageCallbacks()
        for t in tabs where t.openerTabID == tab.id { t.openerTabID = nil }
        isDiscardingDisappearing = true
        defer { isDiscardingDisappearing = false }
        // A Split View pane: the other pane becomes the visible tab.
        let otherPaneID = splitPane(of: tab.id).flatMap { tabID(for: $0 == .primary ? .secondary : .primary) }
        if otherPaneID != nil { clearSplitState() }
        tab.releaseWebViewForDisappearance()
        DownloadManager.shared.purgeDisappearingDownloads()
        var remaining = tabs
        remaining.remove(at: idx)
        if remaining.isEmpty {
            let replacement = makeStartPageTab(isPrivate: false)
            activeTabID = replacement.id
            tabs = [replacement]
        } else {
            if activeTabID == tab.id {
                activeTabID = remaining.first(where: { $0.id == otherPaneID })?.id
                    ?? remaining[min(idx, remaining.count - 1)].id
            }
            tabs = remaining
        }
    }

    /// Discards every Disappearing tab (app in the background). `keepingSplitPair`: those in the open Split View stay
    /// (browsing other spaces in the tab overview doesn't end it).
    func discardDisappearingTabs(keepingSplitPair: Bool = false) {
        for tab in tabs where tab.isDisappearing && !(keepingSplitPair && isInSplitPair(tab.id)) {
            discardDisappearingTab(tab)
        }
    }

    /// Discards the Disappearing tabs among `ids` that are no longer on screen (visible, or in the Split View pair).
    private func discardDisappearingTabsOffScreen(among ids: Set<UUID>) {
        guard !isDiscardingDisappearing else { return }
        for tab in tabs where tab.isDisappearing && ids.contains(tab.id) && !isOnScreen(tab.id) {
            discardDisappearingTab(tab)
        }
    }

    func closeTab(_ tab: BrowserTab) {
        if tab.isDisappearing { discardDisappearingTab(tab); return }
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.clearPageCallbacks()
        for t in tabs where t.openerTabID == tab.id { t.openerTabID = nil }
        // Closing a Split View pane leaves Split View; the other pane becomes the visible tab.
        if let pane = splitPane(of: tab.id) {
            closeSplitView(keep: pane == .primary ? .secondary : .primary)
            return
        }
        rememberClosedTab(tab, at: idx)
        // Stops its media and drops its web view once the selection has moved on.
        defer { tab.teardownForClose() }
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
        if activeTab.isDisappearing && activeTab.space != space && !isInSplitPair(activeTabID) {
            discardDisappearingTab(activeTab)
        }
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

    /// Backup restore (`PrisimBackup`): adds a Tab Group of regular tabs that stay asleep until selected (like
    /// restored session tabs: no page loads, and WebKit setup, content rules and userscripts are attached on wake).
    /// A group with the same name is topped up with the pages it doesn't have yet instead of being duplicated.
    /// Returns the number of tabs added; never creates an empty group.
    @discardableResult
    func importTabGroup(named name: String, pages: [(url: URL, title: String)]) -> Int {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let groupName = trimmed.isEmpty ? "Untitled Tab Group" : trimmed
        let existing = tabGroups.first { $0.name.caseInsensitiveCompare(groupName) == .orderedSame }
        let groupID = existing?.id ?? UUID()
        var known = Set(tabs(in: .group(groupID)).compactMap { $0.restorableURL?.absoluteString })
        let now = Date()
        var added: [BrowserTab] = []
        for page in pages where known.insert(page.url.absoluteString).inserted {
            let tab = BrowserTab(initialURL: page.url, isPrivate: false, deferInitialLoad: true, deferConfiguration: true)
            tab.tabManager = self
            let title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
            tab.title = title.isEmpty ? (page.url.host ?? page.url.absoluteString) : title
            tab.groupID = groupID
            tab.isSleeping = true
            tab.lastActiveAt = now
            tab.lastSelectedAt = now.addingTimeInterval(-Double(pages.count - added.count))
            added.append(tab)
        }
        guard !added.isEmpty else { return 0 }
        if existing == nil { tabGroups.append(TabGroup(id: groupID, name: groupName)) }
        tabs.append(contentsOf: added)
        return added.count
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
        // Disappearing tabs use their own teardown so web views are released and downloads purged.
        for tab in closing where tab.isDisappearing {
            discardDisappearingTab(tab)
        }
        let regularClosing = closing.filter { !$0.isDisappearing }
        guard !regularClosing.isEmpty else { return }
        defer { regularClosing.forEach { $0.teardownForClose() } }
        let ids = Set(regularClosing.map(\.id))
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
        // Disappearing tabs go through their own teardown (release web view, purge downloads).
        for tab in tabs where tab.isDisappearing {
            discardDisappearingTab(tab)
        }
        let closing = tabs
        defer { closing.forEach { $0.teardownForClose() } }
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
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.discardDisappearingTabs() }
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
            !$0.isSleeping && !isOnScreen($0.id) && !$0.keepActiveInBackground
                && now.timeIntervalSince($0.lastActiveAt) >= BrowsingPrefs.lowPowerIdleInterval
        }
        guard !idle.isEmpty else { return }
        guard !drainingIdleTabs else { return }
        drainingIdleTabs = true
        Task { @MainActor in
            defer { drainingIdleTabs = false }
            for tab in idle {
                guard BrowsingPrefs.isLowPowerModeEnabled else { break }
                guard tab.tabManager === self, !isOnScreen(tab.id), !tab.keepActiveInBackground,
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
            // Disappearing tabs are never removed here: only `discardDisappearingTab` wipes their store and downloads.
            !$0.isPrivate && !$0.isDisappearing && !$0.isEssential && !isOnScreen($0.id) && !$0.keepActiveInBackground
                && now.timeIntervalSince($0.lastActiveAt) >= maxAge
        }.map(\.id))
        guard !expired.isEmpty else { return }
        let closing = tabs.filter { expired.contains($0.id) }
        tabs = tabs.filter { !expired.contains($0.id) }
        closing.forEach { $0.teardownForClose() }
        DiagnosticsManager.shared.record("Auto-closed \(expired.count) tab(s) not visited recently", category: "Tabs")
    }

    // MARK: Recently closed

    fileprivate func rememberClosedTab(_ tab: BrowserTab, at index: Int) {
        guard !tab.isPrivate, !tab.isDisappearing, let url = tab.restorableURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || url.isFileURL else { return }
        var stack = recentlyClosedTabs
        stack.append(ClosedTab(url: url, title: tab.title, index: index, interactionState: tab.currentInteractionState,
                               groupID: tab.groupID))
        if stack.count > Self.closedTabLimit { stack.removeFirst(stack.count - Self.closedTabLimit) }
        recentlyClosedTabs = stack
    }

    var lastClosedTab: ClosedTab? { recentlyClosedTabs.last }

    /// Clear Browsing Data: forgets the tabs closed since `cutoff` (all of them by default), with their
    /// back/forward lists.
    func clearRecentlyClosed(since cutoff: Date = .distantPast) {
        guard recentlyClosedTabs.contains(where: { $0.closedAt >= cutoff }) else { return }
        recentlyClosedTabs.removeAll { $0.closedAt >= cutoff }
    }

    /// Forget This Site: forgets the closed tabs showing `site` or one of its subdomains.
    func clearRecentlyClosed(belongingTo site: String) {
        let matches: (ClosedTab) -> Bool = { closed in
            closed.url.host.map { SiteDataForgetter.domain($0, belongsTo: site) } ?? false
        }
        guard recentlyClosedTabs.contains(where: matches) else { return }
        recentlyClosedTabs.removeAll(where: matches)
    }

    /// Reopens the most recently closed tab where it was, with its back/forward history, and shows it.
    func reopenLastClosedTab() {
        guard let closed = recentlyClosedTabs.last else { return }
        reopenClosedTab(id: closed.id)
    }

    /// Reopens one entry of Recently Closed (Undo toast, "Recently Closed" menu) and shows it.
    func reopenClosedTab(id: UUID) {
        guard let position = recentlyClosedTabs.firstIndex(where: { $0.id == id }) else { return }
        let closed = recentlyClosedTabs.remove(at: position)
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

    // MARK: Close Duplicates

    /// Shared duplicate key of every Start Page tab, so extra Start Pages in a space count as duplicates.
    static let startPageDuplicateKey = "prisim:start-page"

    /// A tab's address for duplicate detection: scheme / host lowercased, fragment and a trailing slash dropped.
    /// `startPageDuplicateKey` for Start Page tabs; nil for non-web pages.
    private static func duplicateKey(for tab: BrowserTab) -> String? {
        // Checked before the address: a `.lastTab` launch's Start Page keeps a fallback URL for saving only.
        if tab.showsFavoritesPage { return startPageDuplicateKey }
        guard let url = tab.restorableURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = nil
        components.scheme = scheme
        components.host = components.host?.lowercased()
        if components.path.count > 1, components.path.hasSuffix("/") { components.path.removeLast() }
        if components.path == "/" { components.path = "" }
        return components.string
    }

    /// Tabs of `space` that duplicate another tab's address. Keeps the visible tab (or a Split View pane, else the
    /// first occurrence) of each address; Essentials, Split View panes and Disappearing tabs are never closed.
    func duplicateTabs(in space: TabSpace) -> [BrowserTab] {
        let candidates = tabs(in: space).filter { !$0.isEssential && !$0.isDisappearing }
        var keeper: [String: UUID] = [:]
        // Preferred keepers first: the visible tab, then Split View panes.
        for tab in candidates where isOnScreen(tab.id) {
            if let key = Self.duplicateKey(for: tab), keeper[key] == nil { keeper[key] = tab.id }
        }
        var duplicates: [BrowserTab] = []
        for tab in candidates {
            guard let key = Self.duplicateKey(for: tab) else { continue }
            if let kept = keeper[key] {
                if kept != tab.id && !isOnScreen(tab.id) { duplicates.append(tab) }
            } else {
                keeper[key] = tab.id
            }
        }
        return duplicates
    }

    /// Closes the duplicates found by `duplicateTabs(in:)` (they go to Recently Closed) and returns how many.
    @discardableResult
    func closeDuplicateTabs(in space: TabSpace) -> Int {
        let duplicates = duplicateTabs(in: space)
        duplicates.forEach { closeTab($0) }
        return duplicates.count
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

/// Small, bounded in-memory cache of decoded Tab Switcher card thumbnails for tabs whose full preview isn't in memory.
/// Keyed by tab and `snapshotVersion`, so a newer capture never shows a stale thumbnail. Only previews read back from
/// disk go in (never Private or Disappearing tabs); emptied on memory warnings, and closed tabs are evicted.
@MainActor
enum TabCardThumbnailCache {
    private final class Entry {
        let image: UIImage
        let version: Int
        /// The size it was requested at (a small saved preview decodes to less).
        let maxPixelSize: CGFloat
        init(image: UIImage, version: Int, maxPixelSize: CGFloat) {
            self.image = image
            self.version = version
            self.maxPixelSize = maxPixelSize
        }
    }

    private static let cache: NSCache<NSUUID, Entry> = {
        let cache = NSCache<NSUUID, Entry>()
        cache.countLimit = 24
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()

    static func image(for id: UUID, version: Int, maxPixelSize: CGFloat) -> UIImage? {
        guard let entry = cache.object(forKey: id as NSUUID) else { return nil }
        guard entry.version == version else {
            cache.removeObject(forKey: id as NSUUID)
            return nil
        }
        return entry.maxPixelSize >= maxPixelSize ? entry.image : nil
    }

    static func store(_ image: UIImage, for id: UUID, version: Int, maxPixelSize: CGFloat) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height }
            ?? Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(Entry(image: image, version: version, maxPixelSize: maxPixelSize),
                        forKey: id as NSUUID, cost: cost)
    }

    static func evict(_ id: UUID) {
        cache.removeObject(forKey: id as NSUUID)
    }

    static func removeAll() {
        cache.removeAllObjects()
    }
}
