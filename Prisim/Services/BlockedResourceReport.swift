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
/// The script and its handler live in Prisim's isolated helper world, so page scripts can see neither of them. Only
/// addresses cross the bridge, and only from the main frame.
enum BlockedResourceReport {
    static let handlerName = "prisimBlockReport"

    /// Prisim's shared helper world (`PrisimContentWorld.helpers`); the page can't see the script or its handler.
    @MainActor static var world: WKContentWorld { PrisimContentWorld.helpers }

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
      var P = window.__prisim = window.__prisim || {};
      if (P.blockReport) return;
      P.blockReport = true;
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

/// Hosts the Ad & Tracker Blocker blocks outright. A compact built-in list is always checked; the full list is the
/// bundled `tracker_hosts.bin` (written by `scripts/build_filter_lists.py` from the ads + trackers lists): sorted
/// 64-bit FNV-1a hashes of the lower-cased host names after a 16-byte header (`PRTH`, u32 version, u32 count,
/// u32 reserved; little-endian). The file is memory-mapped (`Data(contentsOf:options: .mappedIfSafe)`) and
/// binary-searched in place, so there's no launch-time line splitting and no `Set<String>` of ~40k heap strings:
/// pages of the table the search never touches are never even read from disk.
/// Falls back to hashing the host-anchored `block` rules of `rules_ads.json` / `rules_trackers.json` if the file is
/// missing. All state is main-actor isolated; only the mapping / fallback parse runs in the background.
@MainActor
enum TrackerHostList {
    private static var table = HostHashTable.empty
    private static var loadStarted = false
    /// True once the bundled host table is available.
    private(set) static var isLoaded = false
    /// Work waiting for the bundled table (run on the main actor once it has loaded).
    private static var waiters: [@MainActor () -> Void] = []

    static func loadIfNeeded() {
        guard !loadStarted else { return }
        loadStarted = true
        Task.detached(priority: .utility) {
            let loaded = TrackerHostList.loadBundledTable()
            await MainActor.run { TrackerHostList.finishLoading(loaded) }
        }
    }

    /// Runs `action` once the bundled host table is available (right away if it already is), starting the load.
    static func whenLoaded(_ action: @escaping @MainActor () -> Void) {
        if isLoaded {
            action()
            return
        }
        waiters.append(action)
        loadIfNeeded()
    }

    private static func finishLoading(_ loaded: HostHashTable) {
        table = loaded
        isLoaded = true
        let pending = waiters
        waiters = []
        pending.forEach { $0() }
    }

    /// Maps `tracker_hosts.bin`, or (if it isn't bundled / is malformed) hashes the hosts of the network rule lists.
    nonisolated static func loadBundledTable() -> HostHashTable {
        if let url = Bundle.main.url(forResource: "tracker_hosts", withExtension: "bin"),
           let data = try? Data(contentsOf: url, options: .mappedIfSafe),
           let table = HostHashTable(mapped: data) {
            return table
        }
        var hosts = Set<String>()
        for list in [FilterRuleList.ads, .trackers] {
            guard let url = Bundle.main.url(forResource: list.resourceName, withExtension: "json"),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            hosts.formUnion(parseRuleHosts(data))
        }
        return HostHashTable(hosts: hosts)
    }

    /// True when `host` or one of its parent domains is a known tracker host.
    static func matches(_ host: String) -> Bool {
        var candidate = Substring(host.lowercased())
        while true {
            if builtIn.contains(String(candidate)) || table.contains(HostHashTable.fnv1a64(candidate.utf8)) { return true }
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

/// A sorted table of 64-bit host hashes, searched in place. Backed either by the memory-mapped bundle file (zero
/// copy: the bytes stay in the file's pages) or, for the fallback, by an in-memory sorted array.
struct HostHashTable: Sendable {
    static let magic: [UInt8] = Array("PRTH".utf8)
    static let headerSize = 16

    private let storage: Data
    private let base: Int
    let count: Int

    static let empty = HostHashTable(sorted: [])

    /// Validates the header of a mapped `tracker_hosts.bin`; nil when it's malformed or truncated.
    init?(mapped data: Data) {
        guard data.count >= Self.headerSize,
              data.prefix(4).elementsEqual(Self.magic) else { return nil }
        let version = Self.readUInt32(data, at: 4)
        let count = Int(Self.readUInt32(data, at: 8))
        guard version == 1, data.count >= Self.headerSize + count * 8 else { return nil }
        storage = data
        base = Self.headerSize
        self.count = count
    }

    /// Fallback: hashes and sorts host names in memory.
    init(hosts: Set<String>) {
        self.init(sorted: Array(Set(hosts.map { Self.fnv1a64($0.lowercased().utf8) })).sorted())
    }

    private init(sorted hashes: [UInt64]) {
        var bytes = Data(capacity: hashes.count * 8)
        for hash in hashes { withUnsafeBytes(of: hash.littleEndian) { bytes.append(contentsOf: $0) } }
        storage = bytes
        base = 0
        count = hashes.count
    }

    /// Binary search over the little-endian u64 entries.
    func contains(_ hash: UInt64) -> Bool {
        guard count > 0 else { return false }
        return storage.withUnsafeBytes { raw -> Bool in
            // `withUnsafeBytes` starts at the Data's first byte, so offsets are relative to it.
            let start = base
            var low = 0, high = count - 1
            while low <= high {
                let mid = (low + high) >> 1
                let value = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: start + mid * 8, as: UInt64.self))
                if value == hash { return true }
                if value < hash { low = mid + 1 } else { high = mid - 1 }
            }
            return false
        }
    }

    /// 64-bit FNV-1a (must match `fnv1a64` in `scripts/build_filter_lists.py`).
    static func fnv1a64<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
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

    /// Exceptions made from Private tabs: memory only (like every other Private-tab site setting), so Private
    /// Browsing never writes the sites it visits to disk. Dropped when the last Private tab closes.
    @Published private(set) var privateDisabledSites: Set<String> = []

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

    /// Saved exceptions apply to every tab; Private-tab exceptions only to Private tabs.
    func isBlockingEnabled(forHost host: String?, isPrivate: Bool = false) -> Bool {
        guard let site = Self.site(of: host) else { return true }
        if disabledSites.contains(site) { return false }
        return !(isPrivate && privateDisabledSites.contains(site))
    }

    /// Turns blocking on/off for the host's site and reloads every open tab showing it. From a Private tab, turning
    /// it off is remembered in memory only (and only for Private tabs); turning it on clears both kinds.
    func setBlockingEnabled(_ enabled: Bool, forHost host: String?, isPrivate: Bool = false) {
        guard let site = Self.site(of: host), isBlockingEnabled(forHost: host, isPrivate: isPrivate) != enabled else { return }
        if enabled {
            if disabledSites.contains(site) { disabledSites.remove(site) }
            privateDisabledSites.remove(site)
        } else if isPrivate {
            privateDisabledSites.insert(site)
        } else {
            disabledSites.insert(site)
        }
        // Tabs without a web view (asleep) pick the change up when they load again. A Private-only exception
        // doesn't touch regular tabs.
        let showing = tabs.allObjects.filter {
            (!isPrivate || $0.isPrivate || enabled) && Self.site(of: $0.liveWebView?.url?.host) == site
        }
        // The exceptions are baked into the autoconsent script: re-attach it before the reloads below.
        contentBlocker?.siteExceptionsDidChange(reloading: showing)
        for tab in showing {
            // `showing` only holds tabs with a live web view; never create one here.
            guard let webView = tab.liveWebView else { continue }
            tab.applySiteContentBlocking(for: webView.url)
            tab.resetBlockedResources()
            if webView.url != nil { webView.reload() }
        }
    }

    /// Forget This Site: drops the exception without reloading anything. From a Private tab only the in-memory
    /// Private exception is dropped; saved exceptions (used by regular tabs) are untouched.
    func removeSite(forHost host: String?, isPrivate: Bool = false) {
        guard let site = Self.site(of: host) else { return }
        if isPrivate {
            if privateDisabledSites.remove(site) != nil {
                contentBlocker?.siteExceptionsDidChange(reloading: [])
            }
            return
        }
        privateDisabledSites.remove(site)
        guard disabledSites.contains(site) else { return }
        disabledSites.remove(site)
        contentBlocker?.siteExceptionsDidChange(reloading: [])
    }

    /// Clear All Browsing Data: drops every exception.
    func removeAll() {
        privateDisabledSites.removeAll()
        guard !disabledSites.isEmpty else { return }
        disabledSites.removeAll()
        contentBlocker?.siteExceptionsDidChange(reloading: [])
    }

    /// The last Private tab closed: its in-memory exceptions go with it.
    func endPrivateSession() {
        if !privateDisabledSites.isEmpty { privateDisabledSites.removeAll() }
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
        SiteContentBlocking.shared.isBlockingEnabled(forHost: currentPageHost, isPrivate: isPrivate)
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
        let enabled = SiteContentBlocking.shared.isBlockingEnabled(forHost: url?.host, isPrivate: isPrivate)
        // Scriptlets first: swapping them re-attaches every script, which keeps the rule-list switch as it was.
        contentBlocker.setScriptlets(forHost: url?.host, isPrivate: isPrivate, on: controller)
        contentBlocker.setRuleListsEnabled(enabled, on: controller)
        contentBlocker.noteMainFrameLoad(in: self, blockingEnabled: enabled)
    }

    /// Toggle used by the page menu and Site Settings; reloads the page.
    func setContentBlockingForCurrentSite(_ enabled: Bool) {
        SiteContentBlocking.shared.setBlockingEnabled(enabled, forHost: currentPageHost, isPrivate: isPrivate)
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
            // `liveWebView`: never wake (create a web view for) a tab that went to sleep meanwhile.
            let pageURL = liveWebView?.url
            TrackerHostList.whenLoaded { [weak self] in
                guard let self, let pageURL, self.liveWebView?.url == pageURL else { return }
                self.recordUnloadedResources(urls)
            }
            return
        }
        let pageHost = liveWebView?.url?.host?.lowercased()
        var newHosts: [String] = []
        var changed = false
        var seenHosts = Set(blockedHosts)
        for raw in urls {
            guard blockedResourceURLs.count < 5000,
                  let host = URL(string: raw)?.host?.lowercased(), !host.isEmpty else { continue }
            // First-party resources aren't counted (they're rarely blocked and failures there are usually network).
            if let pageHost, PopupBlocking.isSameSite(pageHost, host) { continue }
            guard TrackerHostList.matches(host) else { continue }
            if blockedResourceURLs.insert(raw).inserted {
                changed = true
                if seenHosts.insert(host).inserted { newHosts.append(host) }
            }
        }
        guard changed else { return }
        if !newHosts.isEmpty { blockedHosts.append(contentsOf: newHosts) }
        let added = blockedResourceURLs.count - blockedCount
        blockedCount = blockedResourceURLs.count
        // Start Page Privacy Report (weekly tally; tracker hosts only for regular browsing).
        // Disappearing Tabs leave nothing on disk either: like Private tabs, only the count is kept.
        PrivacyReportStore.shared.record(count: max(0, added), hosts: newHosts, isPrivate: isPrivate || isDisappearing)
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
        if let webView = liveWebView, webView.url != nil { webView.reload() }
    }
}
