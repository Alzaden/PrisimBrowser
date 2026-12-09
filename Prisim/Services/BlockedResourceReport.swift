import Foundation
import WebKit

// MARK: - Blocked resource report (adapted from Z-Browser's BlockedResourceReport.swift)

/// The page script and message handler behind the per-tab "trackers blocked" count.
///
/// WebKit applies `WKContentRuleList`s without saying what it blocked, so the page reports the addresses of the
/// elements (scripts, images, styles, media) whose load fired an `error` event and never reached the network (no
/// Resource Timing entry). Native code counts the ones whose host is a known ad / tracker host (`TrackerHostList`,
/// derived from the bundled filter list plus a built-in list). Requests without an element (fetch/XHR, beacons) are
/// reported by a thin `.page`-world hook (`networkHook`) when they fail fast; frames (no `error` event) are missed,
/// so the count is close, not exact; in exchange the script does no DOM scanning at all.
///
/// The script and its handler live in an isolated content world, so page scripts can see neither of them. Only
/// addresses cross the bridge, and only from the main frame.
enum BlockedResourceReport {
    static let handlerName = "prisimBlockReport"

    @MainActor static var world: WKContentWorld { WKContentWorld.world(name: "PrisimBlockReport") }

    @MainActor static let userScript = WKUserScript(
        source: script,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true,
        in: world
    )

    /// Thin `.page`-world hook for requests that have no element (fetch, XMLHttpRequest, sendBeacon): a request
    /// that fails fast (a content-rule-list block rejects within milliseconds; a real network error takes longer) is
    /// handed to the isolated report script above through a DOM event carrying only the URLs, batched and throttled
    /// to one event per ~1.5 s. The isolated script still drops anything with a Resource Timing entry.
    @MainActor static let networkHookScript = WKUserScript(
        source: networkHook,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true,
        in: .page
    )

    static let eventName = "prisim-net-fail"

    static let networkHook = """
    (function () {
      if (window.__prisimNetHook) return;
      try { Object.defineProperty(window, '__prisimNetHook', { value: true }); } catch (e) { return; }
      var FAST = 1500, q = [], timer = null, sent = 0;
      var now = function () { try { return performance.now(); } catch (e) { return Date.now(); } };
      function report(u) {
        if (sent >= 500) return;
        try { u = new URL(String(u), location.href).href; } catch (e) { return; }
        if (u.slice(0, 4) !== 'http') return;
        sent++;
        q.push(u);
        if (!timer) timer = setTimeout(function () {
          timer = null;
          var out = q; q = [];
          try { document.dispatchEvent(new CustomEvent('\(eventName)', { detail: out.join('\\n') })); } catch (e) {}
        }, 1500);
      }
      var f = window.fetch;
      if (typeof f === 'function') {
        window.fetch = function (input) {
          var start = now(), u;
          try { u = typeof input === 'string' ? input : (input && input.url) || String(input); } catch (e) {}
          var p = f.apply(this, arguments);
          if (u) p.then(null, function (err) {
            if (err && err.name === 'TypeError' && now() - start < FAST) report(u);
          });
          return p;
        };
      }
      var X = XMLHttpRequest.prototype, open = X.open, send = X.send;
      X.open = function (method, url) { this.__prisimURL = url; return open.apply(this, arguments); };
      X.send = function () {
        var xhr = this, start = now();
        if (xhr.__prisimURL) xhr.addEventListener('error', function () {
          if (xhr.status === 0 && now() - start < FAST) report(xhr.__prisimURL);
        });
        return send.apply(this, arguments);
      };
      var nav = window.navigator, beacon = nav && nav.sendBeacon;
      if (typeof beacon === 'function') {
        nav.sendBeacon = function (url) {
          var ok = beacon.apply(this, arguments);
          if (ok === false) report(url);
          return ok;
        };
      }
    })();
    """

    /// One handler serves every tab: messages are routed to the tab that owns the sending web view.
    @MainActor static let handler = Handler()

    /// Installs the message handler on `controller` (idempotent: a second `add` with the same name would throw).
    @MainActor static func installHandler(on controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: world)
        controller.add(handler, contentWorld: world, name: handlerName)
    }

    static let script = """
    (function () {
      if (window.__prisimBlockReport) return;
      window.__prisimBlockReport = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName);
      if (!handler) return;
      // The default buffer (250 entries) fills up on heavy pages, after which loaded resources would look blocked.
      try {
        if (typeof performance !== 'undefined' && typeof performance.setResourceTimingBufferSize === 'function') {
          performance.setResourceTimingBufferSize(3000);
        }
      } catch (e) {}
      // Event-driven only: WebKit fires `error` on an element whose load a content rule list blocked (and on
      // ordinary failures, which the Resource Timing check below filters out). One capture-phase listener on the
      // document sees every element's error (the event doesn't bubble), so there is no MutationObserver or
      // querySelectorAll DOM scan: the script costs nothing until a resource actually fails.
      var seen = Object.create(null), queue = [], timer = null, count = 0;
      function loaded(href) {
        try { return performance.getEntriesByName(href).length > 0; } catch (e) { return false; }
      }
      function flush() {
        timer = null;
        var out = [];
        for (var i = 0; i < queue.length; i++) {
          // A resource with a timing entry reached the network (e.g. a 404), so it wasn't blocked.
          if (!loaded(queue[i])) out.push(queue[i]);
        }
        queue = [];
        if (out.length) { try { handler.postMessage({ urls: out }); } catch (e) {} }
      }
      function enqueue(href) {
        if (href.slice(0, 4) !== 'http' || seen[href] || count >= 3000) return;
        seen[href] = true;
        count++;
        queue.push(href);
        // Debounced batching: one message per burst of failures.
        if (!timer) timer = setTimeout(flush, 1000);
      }
      // fetch / XHR / sendBeacon fast failures, from the `.page`-world hook (`networkHook`): URLs only.
      document.addEventListener('\(eventName)', function (e) {
        var d = e && e.detail;
        if (typeof d !== 'string') return;
        var list = d.split('\\n');
        for (var i = 0; i < list.length && i < 200; i++) enqueue(list[i]);
      });
      document.addEventListener('error', function (e) {
        var t = e.target;
        if (!t || t.nodeType !== 1 || !t.getAttribute || count >= 3000) return;
        var value = t.getAttribute('src') || t.getAttribute('href') || t.getAttribute('data') || t.currentSrc;
        if (!value) return;
        var href;
        try { href = new URL(value, location.href).href; } catch (err) { return; }
        if (href.slice(0, 4) !== 'http' || seen[href]) return;
        seen[href] = true;
        count++;
        queue.push(href);
        // Debounced batching: one message per burst of failures.
        if (!timer) timer = setTimeout(flush, 1000);
      }, true);
    })();
    """

    /// Receives the page's reports and hands them to the `BrowserTab` whose web view sent them.
    final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard message.frameInfo.isMainFrame,
                      message.world == BlockedResourceReport.world,
                      let tab = message.webView?.navigationDelegate as? BrowserTab,
                      let body = message.body as? [String: Any],
                      let urls = body["urls"] as? [String] else { return }
                tab.recordUnloadedResources(Array(urls.prefix(3000)))
            }
        }
    }
}

// MARK: - Known ad / tracker hosts

/// Hosts the Ad & Tracker Blocker blocks outright. Seeded with a compact built-in list and extended (once, lazily on
/// the first report, off the main thread) with the bundled `tracker_hosts.txt` (one host per line, written by
/// `scripts/build_filter_lists.py` from the ads + trackers lists). Falls back to parsing the host-anchored `block`
/// rules of `rules_ads.json` / `rules_trackers.json` if that file is missing.
/// All state is main-actor isolated; only the file parsing runs in the background.
@MainActor
enum TrackerHostList {
    private(set) static var hosts: Set<String> = builtIn
    private static var loadStarted = false
    /// True once the bundled host list has been merged into `hosts`.
    private(set) static var isLoaded = false
    /// Work waiting for the bundled list (run on the main actor once it has loaded).
    private static var waiters: [@MainActor () -> Void] = []

    static func loadIfNeeded() {
        guard !loadStarted else { return }
        loadStarted = true
        Task.detached(priority: .utility) {
            let parsed = TrackerHostList.loadBundledHosts()
            await MainActor.run { TrackerHostList.finishLoading(parsed) }
        }
    }

    /// Runs `action` once the bundled host list is available (right away if it already is), starting the load.
    static func whenLoaded(_ action: @escaping @MainActor () -> Void) {
        if isLoaded {
            action()
            return
        }
        waiters.append(action)
        loadIfNeeded()
    }

    private static func finishLoading(_ parsed: Set<String>) {
        hosts.formUnion(parsed)
        isLoaded = true
        let pending = waiters
        waiters = []
        pending.forEach { $0() }
    }

    /// Reads `tracker_hosts.txt`, or (if it isn't bundled) extracts the hosts from the network rule lists.
    nonisolated static func loadBundledHosts() -> Set<String> {
        if let url = Bundle.main.url(forResource: "tracker_hosts", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            var result = Set<String>()
            for line in text.split(whereSeparator: \.isNewline) {
                let host = line.trimmingCharacters(in: .whitespaces).lowercased()
                guard !host.isEmpty, !host.hasPrefix("#") else { continue }
                result.insert(host)
            }
            return result
        }
        var result = Set<String>()
        for list in [FilterRuleList.ads, .trackers] {
            guard let url = Bundle.main.url(forResource: list.resourceName, withExtension: "json"),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            result.formUnion(parseRuleHosts(data))
        }
        return result
    }

    /// True when `host` or one of its parent domains is a known tracker host.
    static func matches(_ host: String) -> Bool {
        var candidate = Substring(host.lowercased())
        while true {
            if hosts.contains(String(candidate)) { return true }
            guard let dot = candidate.firstIndex(of: ".") else { return false }
            candidate = candidate[candidate.index(after: dot)...]
            // Never match a bare TLD.
            if !candidate.contains(".") { return false }
        }
    }

    /// Extracts the hosts of rules that block a whole domain (`^…example\.com[/:]` style `url-filter`s). Rules
    /// limited to certain pages (`if-domain` / `if-top-url`) or to a path are skipped.
    nonisolated static func parseRuleHosts(_ data: Data) -> Set<String> {
        guard let rules = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let regex = try? NSRegularExpression(pattern: #"[a-z0-9-]+(?:\\?\.[a-z0-9-]+)+"#, options: [.caseInsensitive])
        else { return [] }
        var result = Set<String>()
        for rule in rules {
            guard let action = rule["action"] as? [String: Any], action["type"] as? String == "block",
                  let trigger = rule["trigger"] as? [String: Any],
                  trigger["if-domain"] == nil, trigger["if-top-url"] == nil,
                  let filter = trigger["url-filter"] as? String,
                  let host = host(fromURLFilter: filter, regex: regex) else { continue }
            result.insert(host)
        }
        return result
    }

    /// Host prefix / suffix of the build script's whole-domain rules: `^[^:]+://+([^:/]+\.)?example\.com[/:]`.
    nonisolated private static let hostRulePrefix = #"^[^:]+://+([^:/]+\.)?"#
    nonisolated private static let hostRuleSuffix = "[/:]"

    nonisolated private static func host(fromURLFilter filter: String, regex: NSRegularExpression) -> String? {
        if filter.hasPrefix(hostRulePrefix), filter.hasSuffix(hostRuleSuffix) {
            let escaped = filter.dropFirst(hostRulePrefix.count).dropLast(hostRuleSuffix.count)
            let host = escaped.replacingOccurrences(of: "\\", with: "").lowercased()
            return host.range(of: #"^[a-z0-9_-]+(\.[a-z0-9_-]+)+$"#, options: .regularExpression) != nil ? host : nil
        }
        guard filter.hasPrefix("^") else { return nil }
        let ns = filter as NSString
        guard let match = regex.firstMatch(in: filter, range: NSRange(location: 0, length: ns.length)) else { return nil }
        // Before the host only the scheme / subdomain part may appear, never a path.
        var prefix = ns.substring(to: match.range.location)
        for token in ["://", ":\\/\\/", "\\/\\/", "//", "[^/]", "[^\\/]", "[^/:]", "[^\\/:]", "[^/?#]", "[^/?]"] {
            prefix = prefix.replacingOccurrences(of: token, with: "")
        }
        guard !prefix.contains("/") else { return nil }
        // After the host: nothing, a separator class or a port, never a specific path.
        let rest = ns.substring(from: match.range.location + match.range.length)
        let restOK = rest.isEmpty || rest == "/" || rest == "\\/" || rest.hasPrefix(".*")
            || "[^$(:?|".contains(rest.first ?? " ")
        guard restOK else { return nil }
        let host = ns.substring(with: match.range).replacingOccurrences(of: "\\.", with: ".").lowercased()
        let labels = host.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.contains(where: \.isLetter) else { return nil }
        return host
    }

    private static let builtIn: Set<String> = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "google-analytics.com",
        "googletagmanager.com", "googletagservices.com", "adservice.google.com", "pagead2.googlesyndication.com",
        "connect.facebook.net", "scorecardresearch.com", "quantserve.com", "quantcount.com", "adnxs.com",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com", "amazon-adsystem.com", "adsrvr.org",
        "rubiconproject.com", "pubmatic.com", "openx.net", "casalemedia.com", "moatads.com", "hotjar.com",
        "mixpanel.com", "cdn.segment.com", "api.segment.io", "bat.bing.com", "clarity.ms", "ads-twitter.com",
        "analytics.twitter.com", "px.ads.linkedin.com", "snap.licdn.com", "analytics.tiktok.com", "chartbeat.com",
        "chartbeat.net", "nr-data.net", "js-agent.newrelic.com", "adform.net", "smartadserver.com", "yieldmo.com",
        "teads.tv", "3lift.com", "sharethrough.com", "indexww.com", "bidswitch.net", "demdex.net", "omtrdc.net",
        "everesttech.net", "krxd.net", "bluekai.com", "adsafeprotected.com", "doubleverify.com", "imrworldwide.com",
        "crwdcntrl.net", "rlcdn.com", "ct.pinterest.com", "tr.snapchat.com", "sc-static.net", "mc.yandex.ru",
        "media.net", "zemanta.com", "mathtag.com", "serving-sys.com", "fullstory.com", "mouseflow.com",
        "crazyegg.com", "heapanalytics.com", "api.amplitude.com", "cdn.amplitude.com", "adition.com",
        "advertising.com", "adroll.com", "agkn.com", "turn.com", "contextweb.com", "lijit.com", "sovrn.com",
        "gumgum.com", "33across.com", "yieldlab.net", "smaato.net", "inmobi.com", "zedo.com", "popads.net",
        "propellerads.com", "exoclick.com", "adcolony.com", "applovin.com", "unityads.unity3d.com"
    ]
}

// MARK: - Per-site Ad & Tracker Blocker switch

/// Sites (registrable domains, covering their subdomains) where the Ad & Tracker Blocker is switched off.
/// Persisted as `ag_contentBlockingDisabledSites`. Tabs showing such a site run without the rule lists
/// (`ContentBlockerManager.setRuleListsEnabled`), applied before each main-frame navigation.
@MainActor
final class SiteContentBlocking: ObservableObject {
    static let shared = SiteContentBlocking()
    static let storageKey = "ag_contentBlockingDisabledSites"

    @Published private(set) var disabledSites: Set<String> {
        didSet { UserDefaults.standard.set(disabledSites.sorted(), forKey: Self.storageKey) }
    }

    /// Open tabs (weakly held), so a change can be applied to every tab showing the site.
    private let tabs = NSHashTable<BrowserTab>.weakObjects()

    private init() {
        disabledSites = Set(UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? [])
    }

    static func site(of host: String?) -> String? {
        HistoryManager.site(of: host?.lowercased())
    }

    func register(_ tab: BrowserTab) {
        tabs.add(tab)
    }

    func isBlockingEnabled(forHost host: String?) -> Bool {
        guard let site = Self.site(of: host) else { return true }
        return !disabledSites.contains(site)
    }

    /// Turns blocking on/off for the host's site and reloads every open tab showing it.
    func setBlockingEnabled(_ enabled: Bool, forHost host: String?) {
        guard let site = Self.site(of: host), isBlockingEnabled(forHost: host) != enabled else { return }
        if enabled { disabledSites.remove(site) } else { disabledSites.insert(site) }
        // Tabs without a web view (asleep) pick the change up when they load again.
        let showing = tabs.allObjects.filter { Self.site(of: $0.liveWebView?.url?.host) == site }
        // The exceptions are baked into the autoconsent script: re-attach it before the reloads below.
        contentBlocker?.siteExceptionsDidChange(reloading: showing)
        for tab in showing {
            tab.applySiteContentBlocking(for: tab.webView.url)
            tab.resetBlockedResources()
            if tab.webView.url != nil { tab.webView.reload() }
        }
    }

    /// Forget This Site: drops the exception without reloading anything.
    func removeSite(forHost host: String?) {
        guard let site = Self.site(of: host), disabledSites.contains(site) else { return }
        disabledSites.remove(site)
        contentBlocker?.siteExceptionsDidChange(reloading: [])
    }

    /// Clear All Browsing Data: drops every exception.
    func removeAll() {
        guard !disabledSites.isEmpty else { return }
        disabledSites.removeAll()
        contentBlocker?.siteExceptionsDidChange(reloading: [])
    }

    /// The app's (single) content blocker, found through any registered tab.
    private var contentBlocker: ContentBlockerManager? {
        tabs.allObjects.lazy.compactMap { $0.contentBlocker }.first
    }

    var sortedSites: [String] { disabledSites.sorted() }
}

// MARK: - BrowserTab glue

extension BrowserTab {
    /// The host of the page currently shown (or being shown) in the tab.
    var currentPageHost: String? {
        if let host = liveWebView?.url?.host, !host.isEmpty { return host }
        if let host = URL(string: urlString)?.host, !host.isEmpty { return host }
        return nil
    }

    var isContentBlockingEnabledForCurrentSite: Bool {
        SiteContentBlocking.shared.isBlockingEnabled(forHost: currentPageHost)
    }

    /// Whether resources on this tab's page are currently being filtered.
    var isContentBlockingActive: Bool {
        (contentBlocker?.ubolEnabled ?? false) && isContentBlockingEnabledForCurrentSite
    }

    /// Adds or removes the rule lists and the site's scriptlets on this tab's content controller for the site about
    /// to be shown (called before each main-frame navigation).
    func applySiteContentBlocking(for url: URL?) {
        guard let contentBlocker else { return }
        let controller = webViewConfiguration.userContentController
        let enabled = SiteContentBlocking.shared.isBlockingEnabled(forHost: url?.host)
        // Scriptlets first: swapping them re-attaches every script, which keeps the rule-list switch as it was.
        contentBlocker.setScriptlets(forHost: url?.host, on: controller)
        contentBlocker.setRuleListsEnabled(enabled, on: controller)
        contentBlocker.noteMainFrameLoad(in: self, blockingEnabled: enabled)
    }

    /// Toggle used by the page menu and Site Settings; reloads the page.
    func setContentBlockingForCurrentSite(_ enabled: Bool) {
        SiteContentBlocking.shared.setBlockingEnabled(enabled, forHost: currentPageHost)
    }

    /// Clears the blocked-tracker counter (a new document was committed, or blocking was toggled).
    func resetBlockedResources() {
        blockedResourceURLs.removeAll()
        if blockedCount != 0 { blockedCount = 0 }
        if !blockedHosts.isEmpty { blockedHosts = [] }
    }

    /// Called by `BlockedResourceReport.Handler` with resources the page referenced but never loaded.
    func recordUnloadedResources(_ urls: [String]) {
        guard isContentBlockingActive else { return }
        // The full host list is read lazily (off the main thread) on the first report; reports that arrive
        // meanwhile are counted once it's ready, if the tab still shows the same page.
        guard TrackerHostList.isLoaded else {
            let pageURL = webView.url
            TrackerHostList.whenLoaded { [weak self] in
                guard let self, self.webView.url == pageURL else { return }
                self.recordUnloadedResources(urls)
            }
            return
        }
        let pageHost = webView.url?.host?.lowercased()
        var newHosts: [String] = []
        var changed = false
        for raw in urls {
            guard blockedResourceURLs.count < 5000,
                  let host = URL(string: raw)?.host?.lowercased(), !host.isEmpty else { continue }
            // First-party resources aren't counted (they're rarely blocked and failures there are usually network).
            if let pageHost, PopupBlocking.isSameSite(pageHost, host) { continue }
            guard TrackerHostList.matches(host) else { continue }
            if blockedResourceURLs.insert(raw).inserted {
                changed = true
                if !blockedHosts.contains(host) && !newHosts.contains(host) { newHosts.append(host) }
            }
        }
        guard changed else { return }
        if !newHosts.isEmpty { blockedHosts.append(contentsOf: newHosts) }
        let added = blockedResourceURLs.count - blockedCount
        blockedCount = blockedResourceURLs.count
        // Start Page Privacy Report (weekly tally; tracker hosts only for regular browsing).
        PrivacyReportStore.shared.record(count: max(0, added), hosts: newHosts, isPrivate: isPrivate)
    }
}

// MARK: - Per-site Anti-Anti-Adblock

extension BrowserTab {
    /// Whether Anti-Anti-Adblock (Page Tools) is on for the site this tab shows.
    var isAntiAdblockEnabledForCurrentSite: Bool {
        guard let host = currentPageHost, let siteSettingsManager else { return false }
        return siteSettingsManager.isAntiAdblockEnabled(forHost: host, isPrivate: isPrivate)
    }

    /// Adds or removes the anti-adblock-wall script on this tab's content controller for the site about to be shown,
    /// so it only ever runs on sites where it was switched on.
    func applySiteAntiAdblock(for url: URL?) {
        guard let contentBlocker else { return }
        var enabled = false
        if let host = url?.host, !host.isEmpty, let siteSettingsManager {
            enabled = siteSettingsManager.isAntiAdblockEnabled(forHost: host, isPrivate: isPrivate)
        }
        contentBlocker.setAntiAdblockEnabled(enabled, on: webViewConfiguration.userContentController)
    }

    /// Page Tools toggle: saves the choice for this site (in memory only from a Private tab) and reloads the tab.
    func setAntiAdblockForCurrentSite(_ enabled: Bool) {
        guard let host = currentPageHost, let siteSettingsManager else { return }
        siteSettingsManager.setAntiAdblockEnabled(enabled, forHost: host, isPrivate: isPrivate)
        let url = liveWebView?.url ?? URL(string: urlString)
        applySiteAntiAdblock(for: url)
        applySiteContentBlocking(for: url)
        if webView.url != nil { webView.reload() }
    }
}
