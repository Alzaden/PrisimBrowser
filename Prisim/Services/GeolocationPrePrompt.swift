import Foundation
import WebKit

/// Finds the tab that owns a web view, so a script message (which only knows its web view) reaches the right tab.
/// Holds tabs weakly (a closed tab simply disappears) and compares against each tab's *current* web view, since a
/// sleeping tab swaps its web view on wake.
@MainActor
enum BrowserTabRegistry {
    private static let tabs = NSHashTable<BrowserTab>.weakObjects()

    static func register(_ tab: BrowserTab) {
        tabs.add(tab)
    }

    /// Live registered tabs (Spark uses this to detect popups / `target=_blank` opening a new tab).
    static var liveTabCount: Int { tabs.allObjects.count }

    static func tab(for webView: WKWebView?) -> BrowserTab? {
        guard let webView else { return nil }
        // `liveWebView`: a message only ever comes from an existing web view, and tabs without one aren't created.
        return tabs.allObjects.first { $0.liveWebView === webView }
    }
}

/// A site asking for the location, waiting for the user's answer in a Prisim alert.
struct GeolocationPromptRequest: Identifiable, Equatable {
    let id = UUID()
    let tabID: UUID
    let host: String
}

/// Geolocation pre-prompt: before a page reaches WebKit's location API (and iOS's own permission dialog), Prisim asks
/// "<site> wants to use your location" with Allow Once / Always Allow on This Site / Don't Allow. The per-site answer
/// is kept in Site Settings (`SitePermissionConfig.location`; Private tabs keep it in memory only).
///
/// `navigator.geolocation.getCurrentPosition` / `watchPosition` are wrapped by a page script that asks native through
/// a `WKScriptMessageHandlerWithReply`. Allowed: the original function runs (WebKit / iOS then do their part).
/// Denied: the page's error callback gets `PERMISSION_DENIED` (code 1).
@MainActor
final class GeolocationPrePrompt: ObservableObject {
    static let shared = GeolocationPrePrompt()
    static let handlerName = "prisimGeolocation"

    enum Answer {
        case allowOnce
        case alwaysAllow
        case deny
        /// The alert went away without a choice: denied this time, nothing remembered.
        case dismissed
    }

    /// The question on screen (only the frontmost tab shows one).
    @Published private(set) var request: GeolocationPromptRequest?
    private weak var requestTab: BrowserTab?
    private var waiting: [(Bool) -> Void] = []

    private init() {}

    // MARK: Install

    /// Built once and shared by every content controller (each apply pass used to build a fresh copy).
    private static let userScript = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Adds the page script and (re)registers the reply handler on a content controller. Safe to call repeatedly:
    /// the handler is removed first (adding a name twice raises an exception), and it holds no tab strongly.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(userScript)
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: .page)
        controller.addScriptMessageHandler(GeolocationPrePromptHandler.shared, contentWorld: .page, name: handlerName)
    }

    // MARK: Decision

    /// Answers right away from the saved per-site choice, or asks the user.
    func decide(host rawHost: String, tab: BrowserTab, reply: @escaping (Bool) -> Void) {
        let host = rawHost.lowercased()
        guard !host.isEmpty else {
            reply(false)
            return
        }
        let saved = tab.siteSettingsManager?.config(forHost: host, isPrivate: tab.isPrivate).location ?? .ask
        switch saved {
        case .allow:
            reply(true)
            return
        case .deny:
            reply(false)
            return
        case .ask:
            break
        }
        // A second request from the same site while the question is open shares its answer.
        if let request {
            if request.tabID == tab.id && request.host == host {
                waiting.append(reply)
            } else {
                reply(false)
            }
            return
        }
        // Like page dialogs: background tabs, or a tab already showing a dialog, are refused this time.
        guard tab.isFrontmost, tab.liveWebView?.window != nil, tab.pendingDialog == nil, tab.pendingExternalURL == nil else {
            reply(false)
            return
        }
        waiting = [reply]
        requestTab = tab
        request = GeolocationPromptRequest(tabID: tab.id, host: host)
    }

    /// Finishes the open question (safe to call more than once).
    func answer(_ answer: Answer) {
        guard let request else { return }
        let replies = waiting
        waiting = []
        self.request = nil
        let tab = requestTab
        requestTab = nil

        let allowed: Bool
        switch answer {
        case .allowOnce:
            allowed = true
        case .alwaysAllow:
            allowed = true
            remember(.allow, host: request.host, tab: tab)
        case .deny:
            allowed = false
            remember(.deny, host: request.host, tab: tab)
        case .dismissed:
            allowed = false
        }
        replies.forEach { $0(allowed) }
    }

    /// Denies an open question that belongs to a tab that is going away or no longer frontmost.
    func cancel(forTabID tabID: UUID) {
        guard request?.tabID == tabID else { return }
        answer(.dismissed)
    }

    private func remember(_ state: SitePermissionState, host: String, tab: BrowserTab?) {
        guard let tab, let manager = tab.siteSettingsManager else { return }
        var config = manager.config(forHost: host, isPrivate: tab.isPrivate)
        config.location = state
        manager.updateConfig(config, isPrivate: tab.isPrivate)
    }

    /// Page world, every frame, document start (before page scripts). Each call asks native first; "Allow Once"
    /// lasts for this document, so a page polling the position doesn't ask again and again.
    static let script = #"""
    (function () {
      try {
        if (window.__prisimGeoWrapped) return;
        Object.defineProperty(window, '__prisimGeoWrapped', { value: true, enumerable: false });
      } catch (e) { return; }
      var G = window.Geolocation;
      var handlers = window.webkit && window.webkit.messageHandlers;
      var handler = handlers && handlers.prisimGeolocation;
      if (!G || !G.prototype || !handler) return;
      var post = handler.postMessage.bind(handler);
      var origGet = G.prototype.getCurrentPosition;
      var origWatch = G.prototype.watchPosition;
      var origClear = G.prototype.clearWatch;
      if (typeof origGet !== 'function' || typeof origWatch !== 'function') return;

      var granted = false;
      var pending = null;
      function ask() {
        if (granted) return Promise.resolve(true);
        if (!pending) {
          pending = Promise.resolve()
            .then(function () { return post({ op: 'ask' }); })
            .then(function (reply) {
              pending = null;
              if (reply === true) granted = true;
              return reply === true;
            }, function () {
              pending = null;
              return false;
            });
        }
        return pending;
      }

      function deny(error) {
        if (typeof error !== 'function') return;
        try {
          error({
            code: 1,
            message: 'User denied Geolocation',
            PERMISSION_DENIED: 1,
            POSITION_UNAVAILABLE: 2,
            TIMEOUT: 3
          });
        } catch (e) {}
      }

      G.prototype.getCurrentPosition = function (success, error, options) {
        var geo = this;
        var args = arguments;
        ask().then(function (allowed) {
          if (allowed) origGet.apply(geo, args);
          else deny(error);
        });
      };

      var nextID = 100000;
      var real = {};
      var cleared = {};
      G.prototype.watchPosition = function (success, error, options) {
        var geo = this;
        var args = arguments;
        var id = nextID++;
        ask().then(function (allowed) {
          if (cleared[id]) { delete cleared[id]; return; }
          if (allowed) real[id] = origWatch.apply(geo, args);
          else deny(error);
        });
        return id;
      };

      G.prototype.clearWatch = function (id) {
        if (Object.prototype.hasOwnProperty.call(real, id)) {
          var watchID = real[id];
          delete real[id];
          if (typeof origClear === 'function') origClear.call(this, watchID);
        } else {
          cleared[id] = true;
        }
      };
    })();
    """#
}

/// The reply handler. A single shared instance with no strong reference to any tab or web view, so registering it on
/// a content controller (which retains its handlers) can't form a retain cycle.
@MainActor
final class GeolocationPrePromptHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = GeolocationPrePromptHandler()

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let origin = message.frameInfo.securityOrigin
        let scheme = origin.protocol.lowercased()
        let host = origin.host.lowercased()
        // Geolocation is only for secure pages; a page can post here on its own, so check again.
        let isSecure = scheme == "https" || host == "localhost" || host == "127.0.0.1"
        guard isSecure, let tab = BrowserTabRegistry.tab(for: message.webView) else {
            replyHandler(false, nil)
            return
        }
        GeolocationPrePrompt.shared.decide(host: host, tab: tab) { allowed in
            replyHandler(allowed, nil)
        }
    }
}
