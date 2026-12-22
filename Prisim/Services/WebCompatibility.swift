import Foundation
import WebKit

/// Web compatibility & diagnostics scripts attached to every tab's content controller (by
/// `ContentBlockerManager.applyCurrentRules`, after `LegacyWebKitPolyfills`):
///
/// - **JS error capture** (only while Settings → Diagnostics → Logging is on): `window` `error` (capture phase) and
///   `unhandledrejection` → `prisimDiagnostics` handler → `DiagnosticsManager`. URLs and hosts are replaced by
///   `[origin]` in the page *and* again in Swift (`WebTextSanitizer`); Private tabs are never logged.
/// - Polyfills, each tier attached only below the Safari release that shipped the feature (nothing at all on iOS
///   17.5+, so iOS 18–26+ pay zero overhead):
///   - `Pre164WebKitPolyfills` (`#unavailable(iOS 16.4)`): Array change-by-copy, `AbortSignal.timeout`,
///     `URL.canParse`, `requestIdleCallback`, constructable stylesheets + `adoptedStyleSheets`.
///   - `Pre17SetMethodsPolyfill` (`#unavailable(iOS 17.0)`): `Set.prototype.union`, `intersection`, `difference`,
///     `symmetricDifference`, `isSubsetOf`, `isSupersetOf`, `isDisjointFrom`.
///   - `Pre174WebKitPolyfills` (`#unavailable(iOS 17.4)`): `Promise.withResolvers`, `AbortSignal.any`.
/// - CSS compat bridge (only while `CSSCompatBridge.rewriteOptions` isn't empty, i.e. below iOS 17.5):
///   `<link rel=stylesheet>` sheets are re-fetched by Swift (ephemeral session: no cookies, no CORS), rewritten by
///   `CSSCompatRewriter` for exactly the features this system lacks (`overflow: clip` < 16.0, `color-mix()` < 16.2,
///   `light-dark()` < 17.5, small/large/dynamic viewport units < 15.4) and, when anything changed, added back after
///   the `<link>` as a `<style>`.
enum WebCompatibility {
    /// Isolated world for the CSS bridge (Prisim's shared helper world, state under `window.__prisim.cssCompat`): the
    /// page can't see or call its functions or post to its handler.
    static var world: WKContentWorld { PrisimContentWorld.helpers }

    /// iOS < 16.4: `Pre164WebKitPolyfills`.
    static var needsPre164Compat: Bool {
        if #unavailable(iOS 16.4) { return true }
        return DebugOverrides.simulateLegacyWebKit
    }

    /// iOS < 17.0 (Safari 17 shipped the ES2025 Set methods): `Pre17SetMethodsPolyfill`.
    static var needsSetMethods: Bool {
        if #unavailable(iOS 17.0) { return true }
        return DebugOverrides.simulateLegacyWebKit
    }

    /// iOS < 17.4 (Safari 17.4 shipped `Promise.withResolvers` and `AbortSignal.any`): `Pre174WebKitPolyfills`.
    static var needsPre174Compat: Bool {
        if #unavailable(iOS 17.4) { return true }
        return DebugOverrides.simulateLegacyWebKit
    }

    /// The CSS bridge runs while at least one rewrite applies (below iOS 17.5, where `light-dark()` arrived).
    static var needsCSSBridge: Bool { !CSSCompatBridge.rewriteOptions.isEmpty }

    /// Attaches the scripts and (re)registers their message handlers. User scripts must already have been cleared.
    @MainActor
    static func install(on controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: JavaScriptErrorReporter.handlerName, contentWorld: .page)
        if DiagnosticsManager.shared.isEnabled {
            controller.addUserScript(JavaScriptErrorReporter.userScript)
            controller.add(JavaScriptErrorReporter.shared, contentWorld: .page, name: JavaScriptErrorReporter.handlerName)
        }

        controller.removeScriptMessageHandler(forName: CSSCompatBridge.handlerName, contentWorld: world)
        if DebugOverrides.simulateLegacyWebKit {
            controller.addUserScript(DebugOverrides.stripNativesUserScript)
        }
        if needsPre164Compat { controller.addUserScript(Pre164WebKitPolyfills.userScript) }
        if needsSetMethods { controller.addUserScript(Pre17SetMethodsPolyfill.userScript) }
        if needsPre174Compat { controller.addUserScript(Pre174WebKitPolyfills.userScript) }
        if needsCSSBridge {
            controller.addUserScript(CSSCompatBridge.userScript)
            controller.add(CSSCompatBridge.shared, contentWorld: world, name: CSSCompatBridge.handlerName)
        }
    }
}

// MARK: - Debug overrides

/// DEBUG-only testing hook: `-AGSimulateLegacyWebKit YES` deletes the natives the polyfills replace (in the page,
/// before the polyfills run) and turns on the CSS bridge, so both can be exercised on an iOS 16.4+ simulator.
enum DebugOverrides {
    static var simulateLegacyWebKit: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "AGSimulateLegacyWebKit")
        #else
        return false
        #endif
    }

    static let stripNativesUserScript = WKUserScript(source: #"""
(function () {
  var AP = Array.prototype;
  ['toReversed', 'toSorted', 'toSpliced', 'with'].forEach(function (k) { delete AP[k]; });
  delete Promise.withResolvers;
  if (window.AbortSignal) { delete AbortSignal.timeout; delete AbortSignal.any; }
  ['union', 'intersection', 'difference', 'symmetricDifference', 'isSubsetOf', 'isSupersetOf', 'isDisjointFrom']
    .forEach(function (k) { delete Set.prototype[k]; });
  if (window.URL) delete URL.canParse;
  delete window.requestIdleCallback; delete window.cancelIdleCallback;
  delete Document.prototype.adoptedStyleSheets;
  if (window.ShadowRoot) delete ShadowRoot.prototype.adoptedStyleSheets;
  delete CSSStyleSheet.prototype.replace; delete CSSStyleSheet.prototype.replaceSync;
  var Native = CSSStyleSheet;
  var Fake = function CSSStyleSheet() { throw new TypeError('Illegal constructor'); };
  Fake.prototype = Native.prototype;
  Object.defineProperty(window, 'CSSStyleSheet', { value: Fake, writable: true, configurable: true });
  window.__prisimSimulatedLegacy = true;
})();
"""#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
}

// MARK: - JavaScript error capture (Diagnostics)

/// Records page `error` / `unhandledrejection` events in `DiagnosticsManager` (main frame, regular tabs only).
@MainActor
final class JavaScriptErrorReporter: NSObject, WKScriptMessageHandler {
    static let shared = JavaScriptErrorReporter()
    static let handlerName = "prisimDiagnostics"

    /// Per-document cap in the page (10) plus a per-session cap here, so a noisy page can't flood the ring buffer.
    private static let sessionLimit = 60
    private var recorded = 0

    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    // Every message is reduced to the error text, line/column and where the script came from (`same-origin`,
    // `cross-origin`, `inline`): file names are never sent, and URLs / hosts become `[origin]`.
    static let source = #"""
(function () {
  'use strict';
  var mh = window.webkit && window.webkit.messageHandlers;
  var handler = mh && mh.prisimDiagnostics;
  if (!handler || window.__prisimErrorReporter) return;
  try { Object.defineProperty(window, '__prisimErrorReporter', { value: true }); } catch (e) {}
  var post = handler.postMessage.bind(handler);
  var sent = 0, seen = {};
  var urlPattern = /\b[a-z][a-z0-9+.\-]*:\/\/[^\s'"<>()\[\]{}]*/gi;
  var wwwPattern = /\bwww\.[^\s'"<>()\[\]{}]+/gi;
  var hostPattern = /\b(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)+(?:com|net|org|edu|gov|mil|int|info|biz|io|dev|app|co|uk|us|ca|au|de|fr|es|it|nl|be|ch|at|se|no|dk|fi|pl|cz|ru|ua|jp|cn|kr|tw|hk|sg|in|br|mx|ar|eu|me|tv|ai|ly|gg|xyz|site|online|page|cloud|so|to|fm|news|blog|shop|store|tech)\b(?::\d+)?/gi;
  var ipPattern = /\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b/g;
  function scrub(text) {
    var s = String(text == null ? '' : text).slice(0, 600);
    try {
      var origin = location.origin, host = location.host, hostname = location.hostname;
      if (origin && origin !== 'null') s = s.split(origin).join('[origin]');
      if (host) s = s.split(host).join('[origin]');
      if (hostname) s = s.split(hostname).join('[origin]');
    } catch (e) {}
    return s.replace(urlPattern, '[origin]').replace(wwwPattern, '[origin]')
      .replace(hostPattern, '[origin]').replace(ipPattern, '[origin]').replace(/\[origin\]:\d+/g, '[origin]').slice(0, 300);
  }
  function sourceOf(filename) {
    if (!filename) return 'inline';
    try { return new URL(filename, location.href).origin === location.origin ? 'same-origin' : 'cross-origin'; }
    catch (e) { return 'unknown'; }
  }
  function send(kind, message, line, column, source) {
    if (sent >= 10) return;
    var text = scrub(message);
    if (seen[kind + text]) return;
    seen[kind + text] = 1;
    sent++;
    try { post({ kind: kind, message: text, line: line | 0, column: column | 0, source: source }); } catch (e) {}
  }
  window.addEventListener('error', function (event) {
    // Capture phase also sees failed <img>/<script> loads (plain Events): skipped, blocked ads would flood the log.
    if (typeof ErrorEvent === 'function' && !(event instanceof ErrorEvent)) return;
    var name = '';
    try { name = event.error && event.error.name ? event.error.name : ''; } catch (e) {}
    send('error', event.message || name || 'Script error', event.lineno, event.colno, sourceOf(event.filename));
  }, true);
  window.addEventListener('unhandledrejection', function (event) {
    var text;
    try {
      var r = event.reason;
      if (r instanceof Error || (r && typeof r.message === 'string' && typeof r.name === 'string')) text = r.name + ': ' + r.message;
      else if (typeof r === 'string') text = r;
      else text = r === null ? 'null' : (r && r.constructor && r.constructor.name) || typeof r;
    } catch (e) { text = 'unknown reason'; }
    send('rejection', text, 0, 0, '');
  });
})();
"""#

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let diagnostics = DiagnosticsManager.shared
        guard diagnostics.isEnabled, message.frameInfo.isMainFrame, recorded < Self.sessionLimit,
              let body = message.body as? [String: Any] else { return }
        // Private tabs: nothing from their pages is logged.
        guard let tab = BrowserTabRegistry.tab(for: message.webView), !tab.isPrivate, !tab.isDisappearing else { return }
        let pageHost = message.frameInfo.securityOrigin.host
        let kind = (body["kind"] as? String) == "rejection" ? "Unhandled promise rejection" : "JS error"
        let text = WebTextSanitizer.sanitize(body["message"] as? String ?? "", pageHost: pageHost)
        let line = (body["line"] as? NSNumber)?.intValue ?? 0
        let column = (body["column"] as? NSNumber)?.intValue ?? 0
        let allowedSources: Set<String> = ["same-origin", "cross-origin", "inline", "unknown"]
        let source = (body["source"] as? String).flatMap { allowedSources.contains($0) ? $0 : nil }
        var detail = "\(kind): \(text.isEmpty ? "(no message)" : text)"
        if line > 0 { detail += " (line \(line):\(column))" }
        if let source { detail += " [\(source) script]" }
        recorded += 1
        diagnostics.recordJavaScriptError(detail)
    }
}

// MARK: - CSS compat bridge (iOS < 16.4)

/// Re-fetches the page's `<link rel=stylesheet>` sheets in Swift, runs `CSSCompatRewriter` and adds the rewritten copy
/// right after the `<link>` (main frame only). Nothing about the page (URLs, hosts) reaches Diagnostics: only counts.
@MainActor
final class CSSCompatBridge: NSObject, WKScriptMessageHandler {
    static let shared = CSSCompatBridge()
    static let handlerName = "prisimCSSCompat"

    private static let maxBytes = 3_000_000
    /// Rewritten text (nil: nothing to rewrite) per stylesheet URL, regular tabs only.
    /// Bounded: rewritten sheets can be up to `maxBytes` each, so at most 48 entries / ~8 MB of CSS stay cached
    /// (NSCache also empties itself under memory pressure).
    private let cache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = 48
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private final class CacheEntry {
        let css: String?
        init(_ css: String?) { self.css = css }
    }

    /// Only the rewrites this system needs, at Safari's real support boundaries. Empty from iOS 17.5 on.
    nonisolated static var rewriteOptions: CSSCompatRewriter.Options {
        if DebugOverrides.simulateLegacyWebKit { return .all }
        var options: CSSCompatRewriter.Options = []
        // `dvh` / `svh` / `lvh` (and `vi`/`vb`) arrived in iOS 15.4.
        if #unavailable(iOS 15.4) { options.insert(.viewportUnits) }
        // `overflow: clip`: Safari 16.0.
        if #unavailable(iOS 16.0) { options.insert(.overflowClip) }
        // `color-mix()`: Safari 16.2.
        if #unavailable(iOS 16.2) { options.insert(.colorMix) }
        // `light-dark()`: Safari 17.5.
        if #unavailable(iOS 17.5) { options.insert(.lightDark) }
        return options
    }

    static let userScript = WKUserScript(
        source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: WebCompatibility.world
    )

    static let source = #"""
(function () {
  'use strict';
  var mh = window.webkit && window.webkit.messageHandlers;
  var handler = mh && mh.prisimCSSCompat;
  var P = window.__prisim = window.__prisim || {};
  if (!handler || P.cssCompat) return;
  var doc = Math.random().toString(36).slice(2);
  var nextID = 1, requested = 0, MAX = 30, pending = [], timer = 0, links = {};
  var RELS = /(^|\s)stylesheet(\s|$)/i, ALT = /(^|\s)alternate(\s|$)/i;
  function isSheetLink(node) {
    return node && node.nodeType === 1 && node.tagName === 'LINK' && RELS.test(node.rel || '') &&
      !ALT.test(node.rel || '') && /^https?:/i.test(node.href || '');
  }
  function flush() {
    timer = 0;
    var batch = pending; pending = [];
    if (batch.length) handler.postMessage({ sheets: batch });
  }
  function request(id, href) {
    pending.push({ id: id, href: href });
    if (!timer) timer = setTimeout(flush, 0);
  }
  function track(link) {
    if (link.__prisimCompatID || requested >= MAX) return;
    var id = doc + ':' + (nextID++);
    var href = link.href;
    link.__prisimCompatID = id; link.__prisimCompatHref = href;
    links[id] = link; requested++;
    // Only re-fetch a sheet WebKit actually loaded: a sheet a content rule list blocked (or that failed) fires
    // `error` and never gets a `sheet`, so Swift never fetches it behind the blocker's back.
    if (link.sheet) { request(id, href); return; }
    link.addEventListener('load', function () {
      if (link.__prisimCompatID === id && link.__prisimCompatHref === href) request(id, href);
    }, { once: true });
  }
  function untrack(link) {
    var id = link.__prisimCompatID;
    if (!id) return;
    if (link.__prisimCompatStyle && link.__prisimCompatStyle.parentNode) link.__prisimCompatStyle.parentNode.removeChild(link.__prisimCompatStyle);
    link.__prisimCompatStyle = null; link.__prisimCompatID = null;
    delete links[id];
  }
  function visit(node, added) {
    if (!node || node.nodeType !== 1) return;
    if (node.tagName === 'LINK') { if (added) { if (isSheetLink(node)) track(node); } else untrack(node); return; }
    var inner = node.getElementsByTagName ? node.getElementsByTagName('link') : [];
    for (var i = 0; i < inner.length; i++) visit(inner[i], added);
  }
  new MutationObserver(function (records) {
    for (var r = 0; r < records.length; r++) {
      var record = records[r];
      if (record.type === 'attributes') {
        var link = record.target;
        if (link.tagName !== 'LINK') continue;
        if (link.__prisimCompatID && link.__prisimCompatHref !== link.href) untrack(link);
        if (!link.__prisimCompatID && isSheetLink(link)) track(link);
        else if (link.__prisimCompatID && !isSheetLink(link)) untrack(link);
        else if (link.__prisimCompatStyle) link.__prisimCompatStyle.media = link.media || '';
        continue;
      }
      for (var a = 0; a < record.addedNodes.length; a++) visit(record.addedNodes[a], true);
      for (var d = 0; d < record.removedNodes.length; d++) {
        var removed = record.removedNodes[d];
        if (removed.isConnected) continue;
        visit(removed, false);
      }
    }
  }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['href', 'rel', 'media'] });
  var existing = document.getElementsByTagName('link');
  for (var i = 0; i < existing.length; i++) if (isSheetLink(existing[i])) track(existing[i]);

  Object.defineProperty(P, 'cssCompat', { value: {
    apply: function (id, css) {
      var link = links[id];
      if (!link || !link.isConnected || !link.parentNode || link.__prisimCompatStyle) return 'gone';
      var style = document.createElement('style');
      style.setAttribute('data-prisim-css-compat', '');
      if (link.media) style.media = link.media;
      style.textContent = css;
      link.parentNode.insertBefore(style, link.nextSibling);
      // A strict `style-src` CSP (no 'unsafe-inline') leaves the element without a sheet.
      if (!style.sheet) { style.parentNode.removeChild(style); return 'blocked'; }
      link.__prisimCompatStyle = style;
      return 'applied';
    }
  } });
})();
"""#

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let webView = message.webView,
              let body = message.body as? [String: Any], let sheets = body["sheets"] as? [[String: Any]] else { return }
        // Private / Disappearing tabs: never cached, and only counted (never logged with any detail).
        let tab = BrowserTabRegistry.tab(for: webView)
        let isPrivate = tab.map { $0.isPrivate || $0.isDisappearing }
            ?? !webView.configuration.websiteDataStore.isPersistent
        // The Swift re-fetch uses `PrivacyNetwork.session`, which doesn't go through the web view's proxy relay
        // (iOS 17.0–17.4 still need the bridge): skip it rather than reveal the real IP outside the relay.
        if ProxyRelayManager.shared.covers(isPrivate: isPrivate) { return }
        let userAgent = webView.customUserAgent
        for sheet in sheets.prefix(30) {
            guard let id = sheet["id"] as? String, id.count < 64,
                  let href = sheet["href"] as? String, let url = URL(string: href),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { continue }
            Task { [weak webView] in
                let css = await self.rewrittenCSS(for: url, isPrivate: isPrivate, userAgent: userAgent)
                guard let css, let webView else { return }
                await self.inject(css, id: id, into: webView)
            }
        }
    }

    private func rewrittenCSS(for url: URL, isPrivate: Bool, userAgent: String?) async -> String? {
        let key = url.absoluteString as NSString
        if !isPrivate, let cached = cache.object(forKey: key) { return cached.css }

        // The shared ephemeral, cookie-less session (no separate connection pool for stylesheets).
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("text/css,*/*;q=0.1", forHTTPHeaderField: "Accept")
        if let userAgent, !userAgent.isEmpty { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        let diagnostics = DiagnosticsManager.shared
        let data: Data
        do {
            let (body, response) = try await PrivacyNetwork.session.data(for: request)
            if let http = response as? HTTPURLResponse {
                let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "text/css").lowercased()
                guard (200..<300).contains(http.statusCode), type.contains("css") || type.contains("text/plain") else {
                    diagnostics.noteStylesheetCompat(.skipped)
                    return nil
                }
            }
            data = body
        } catch {
            diagnostics.noteStylesheetCompat(.fetchFailed)
            return nil
        }
        guard data.count <= Self.maxBytes,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            diagnostics.noteStylesheetCompat(.skipped)
            return nil
        }
        let options = Self.rewriteOptions
        let result = await Task.detached(priority: .utility) {
            CSSCompatRewriter.rewrite(text, baseURL: url, options: options)
        }.value
        let css = result.changes > 0 ? result.css : nil
        diagnostics.noteStylesheetCompat(css == nil ? .unchanged : .rewritten(rules: result.changes))
        if !isPrivate { cache.setObject(CacheEntry(css), forKey: key, cost: css?.utf8.count ?? 0) }
        return css
    }

    private func inject(_ css: String, id: String, into webView: WKWebView) async {
        // `callAsyncJavaScript` passes the text as an argument (no escaping) and runs in the bridge's own world,
        // so a page's script-src CSP doesn't apply.
        let result = try? await webView.callAsyncJavaScript(
            "var P = window.__prisim; return P && P.cssCompat ? P.cssCompat.apply(id, css) : 'missing';",
            arguments: ["id": id, "css": css], in: nil, contentWorld: WebCompatibility.world
        )
        switch result as? String {
        case "applied": DiagnosticsManager.shared.noteStylesheetCompat(.injected)
        case "blocked": DiagnosticsManager.shared.noteStylesheetCompat(.blockedByCSP)
        default: break
        }
    }
}

// MARK: - iOS < 16.4 polyfills

/// iOS < 16.4 built-ins, added only where missing. On iOS 15 this runs after `LegacyWebKitPolyfills` (which covers the
/// pre-16.0 gaps); the two don't overlap. `Promise.withResolvers` lives in `Pre174WebKitPolyfills` (its real boundary).
enum Pre164WebKitPolyfills {
    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    // BEGIN Pre164WebKitPolyfills
    static let source = #"""
(function () {
  'use strict';
  var G = typeof globalThis !== 'undefined' ? globalThis : window;
  var defineProperty = Object.defineProperty;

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
  function requireCallable(fn, method) {
    if (typeof fn !== 'function') throw new TypeError(method + ': argument is not a function');
  }
  function copyOf(o, len) {
    var a = new Array(len);
    for (var i = 0; i < len; i++) a[i] = o[i];
    return a;
  }
  function makeDOMException(message, name) {
    try { return new DOMException(message, name); } catch (e) { var error = new Error(message); error.name = name; return error; }
  }

  // Array.prototype: toReversed, toSorted, toSpliced, with
  var AP = Array.prototype;
  var arrayMethods = {
    toReversed: function () {
      var o = toObject(this, 'Array.prototype.toReversed');
      var len = lengthOf(o);
      var a = new Array(len);
      for (var i = 0; i < len; i++) a[i] = o[len - 1 - i];
      return a;
    },
    toSorted: function (compare) {
      if (compare !== undefined) requireCallable(compare, 'Array.prototype.toSorted');
      var o = toObject(this, 'Array.prototype.toSorted');
      return copyOf(o, lengthOf(o)).sort(compare);
    },
    toSpliced: function (start, skipCount) {
      var o = toObject(this, 'Array.prototype.toSpliced');
      var a = copyOf(o, lengthOf(o));
      AP.splice.apply(a, arguments);
      return a;
    },
    with: function (index, value) {
      var o = toObject(this, 'Array.prototype.with');
      var len = lengthOf(o);
      var k = toInt(index);
      if (k < 0) k += len;
      if (k < 0 || k >= len) throw new RangeError('Array.prototype.with: index out of range');
      var a = copyOf(o, len);
      a[k] = value;
      return a;
    }
  };
  Object.keys(arrayMethods).forEach(function (name) {
    if (name in AP) return;
    def(AP, name, arrayMethods[name]);
    try { var unscopables = AP[Symbol.unscopables]; if (unscopables) unscopables[name] = true; } catch (e) {}
  });

  // AbortSignal.timeout
  if (typeof AbortSignal === 'function' && typeof AbortController === 'function') {
    def(AbortSignal, 'timeout', function (milliseconds) {
      var ms = Number(milliseconds);
      if (!isFinite(ms) || ms < 0) throw new TypeError('AbortSignal.timeout: invalid timeout');
      var controller = new AbortController();
      setTimeout(function () {
        controller.abort(makeDOMException('The operation timed out.', 'TimeoutError'));
      }, ms);
      return controller.signal;
    });
  }

  // URL.canParse
  if (typeof URL === 'function') {
    def(URL, 'canParse', function (url) {
      try {
        if (arguments.length > 1 && arguments[1] !== undefined) new URL(String(url), String(arguments[1]));
        else new URL(String(url));
        return true;
      } catch (e) {
        return false;
      }
    });
  }

  // requestIdleCallback / cancelIdleCallback: a macrotask with a 50 ms budget.
  if (typeof G.requestIdleCallback !== 'function' && typeof setTimeout === 'function') {
    def(G, 'requestIdleCallback', function (callback, options) {
      requireCallable(callback, 'requestIdleCallback');
      var timeout = options && Number(options.timeout) > 0 ? Number(options.timeout) : 0;
      var queued = Date.now();
      return setTimeout(function () {
        var started = Date.now();
        callback({
          didTimeout: timeout > 0 && started - queued >= timeout,
          timeRemaining: function () { return Math.max(0, 50 - (Date.now() - started)); }
        });
      }, 1);
    });
    def(G, 'cancelIdleCallback', function (id) { clearTimeout(id); });
  }

  // Constructable stylesheets + adoptedStyleSheets: adopted sheets are mirrored into <style data-prisim-adopted>
  // elements at the end of the document's <head> / the shadow root, and re-rendered whenever a sheet changes.
  if (typeof document !== 'undefined' && typeof Document === 'function' && typeof CSSStyleSheet === 'function' &&
      !('adoptedStyleSheets' in Document.prototype)) {
    (function () {
      var NativeSheet = CSSStyleSheet;
      var nativeProto = NativeSheet.prototype;
      var canConstruct = false;
      try { new NativeSheet(); canConstruct = true; } catch (e) {}
      var inert = document.implementation.createHTMLDocument('');
      var sheets = new WeakMap();   // constructed sheet -> { style, disabled, roots }
      var adopted = new WeakMap();  // Document / ShadowRoot -> { list, rendered, styles, observer }
      var ATTR = 'data-prisim-adopted';

      function sheetState(sheet) {
        var s = sheets.get(sheet);
        if (!s) throw new TypeError('Illegal invocation');
        return s;
      }
      function textOf(sheet) {
        var s = sheets.get(sheet);
        if (s && s.disabled) return '';
        var css = s ? s.style.sheet : sheet;
        var out = [];
        try { for (var i = 0; i < css.cssRules.length; i++) out.push(css.cssRules[i].cssText); } catch (e) {}
        return out.join('\n');
      }
      function mediaOf(sheet) {
        try { var s = sheets.get(sheet); return (s ? s.style.sheet : sheet).media.mediaText || ''; } catch (e) { return ''; }
      }
      function refresh(sheet) {
        var s = sheets.get(sheet);
        if (!s) return;
        s.roots = s.roots.filter(function (root) {
          var a = adopted.get(root);
          if (!a || a.list.indexOf(sheet) < 0) return false;
          render(root);
          return true;
        });
      }

      if (!canConstruct) {
        var constructedProto = Object.create(nativeProto);
        var getter = function (name, fn) { defineProperty(constructedProto, name, { get: fn, configurable: true, enumerable: true }); };
        // Not `def`: these names already exist on the inherited native prototype.
        var method = function (name, fn) {
          try { defineProperty(fn, 'name', { value: name, configurable: true }); } catch (e) {}
          defineProperty(constructedProto, name, { value: fn, writable: true, configurable: true, enumerable: true });
        };
        getter('cssRules', function () { return sheetState(this).style.sheet.cssRules; });
        getter('rules', function () { return sheetState(this).style.sheet.cssRules; });
        getter('media', function () { return sheetState(this).style.sheet.media; });
        getter('ownerNode', function () { return null; });
        getter('ownerRule', function () { return null; });
        getter('parentStyleSheet', function () { return null; });
        getter('href', function () { return null; });
        getter('title', function () { return null; });
        getter('type', function () { return 'text/css'; });
        defineProperty(constructedProto, 'disabled', {
          get: function () { return sheetState(this).disabled; },
          set: function (value) { sheetState(this).disabled = !!value; refresh(this); },
          configurable: true, enumerable: true
        });
        method('insertRule', function (rule, index) {
          var result = sheetState(this).style.sheet.insertRule(rule, index === undefined ? 0 : index);
          refresh(this);
          return result;
        });
        method('deleteRule', function (index) {
          sheetState(this).style.sheet.deleteRule(index);
          refresh(this);
        });
        method('addRule', function (selector, block, index) {
          var css = sheetState(this).style.sheet;
          var at = index === undefined ? css.cssRules.length : index;
          css.insertRule(selector + '{' + (block || '') + '}', at);
          refresh(this);
          return -1;
        });
        method('removeRule', function (index) { this.deleteRule(index === undefined ? 0 : index); });
        method('replaceSync', function (text) {
          // @import isn't allowed in constructed sheets.
          sheetState(this).style.textContent = String(text).replace(/@import[^;]*;/gi, '');
          refresh(this);
        });
        method('replace', function (text) {
          try { this.replaceSync(text); return Promise.resolve(this); } catch (e) { return Promise.reject(e); }
        });

        var ConstructableSheet = function CSSStyleSheet(options) {
          if (!(this instanceof ConstructableSheet)) {
            throw new TypeError("Failed to construct 'CSSStyleSheet': Please use the 'new' operator.");
          }
          var style = inert.createElement('style');
          if (options && options.media) style.media = String(options.media.mediaText || options.media);
          (inert.head || inert.documentElement).appendChild(style);
          var sheet = Object.create(constructedProto);
          sheets.set(sheet, { style: style, disabled: !!(options && options.disabled), roots: [] });
          return sheet;
        };
        // `x instanceof CSSStyleSheet` keeps working for the page's own sheets.
        ConstructableSheet.prototype = nativeProto;
        try { defineProperty(G, 'CSSStyleSheet', { value: ConstructableSheet, writable: true, configurable: true }); } catch (e) {}
        var notAllowed = function () { throw makeDOMException("Can't call replace on non-constructed CSSStyleSheets.", 'NotAllowedError'); };
        def(nativeProto, 'replaceSync', function (text) { notAllowed(); });
        def(nativeProto, 'replace', function (text) { return Promise.reject(makeDOMException("Can't call replace on non-constructed CSSStyleSheets.", 'NotAllowedError')); });
      }

      function containerOf(root) {
        return root.nodeType === 9 ? (root.head || root.documentElement) : root;
      }
      function needsMove(a, container) {
        if (!a.styles.length) return false;
        for (var i = 0; i < a.styles.length; i++) if (a.styles[i].parentNode !== container) return true;
        // Adopted sheets come after the root's own: move them back behind any <style>/<link> added later.
        for (var node = a.styles[a.styles.length - 1].nextSibling; node; node = node.nextSibling) {
          if (node.nodeType === 1 && (node.tagName === 'STYLE' || node.tagName === 'LINK') && !node.hasAttribute(ATTR)) return true;
        }
        return false;
      }
      function render(root) {
        var a = adopted.get(root);
        if (!a) return;
        var container = containerOf(root);
        if (!container) return;
        var owner = root.nodeType === 9 ? root : root.ownerDocument;
        a.styles.forEach(function (style) { if (style.parentNode) style.parentNode.removeChild(style); });
        a.rendered = a.list.slice();
        a.styles = a.rendered.map(function (sheet) {
          var style = owner.createElement('style');
          style.setAttribute(ATTR, '');
          var media = mediaOf(sheet);
          if (media) style.media = media;
          style.textContent = textOf(sheet);
          container.appendChild(style);
          return style;
        });
        if (!a.observer && typeof MutationObserver === 'function') {
          a.observer = new MutationObserver(function () {
            var c = containerOf(root);
            if (c && needsMove(a, c)) a.styles.forEach(function (style) { c.appendChild(style); });
          });
          a.observer.observe(root.nodeType === 9 ? root.documentElement || root : root, { childList: true, subtree: root.nodeType === 9 });
        }
      }
      function syncLater(root) {
        var a = adopted.get(root);
        if (!a || a.scheduled) return;
        a.scheduled = true;
        Promise.resolve().then(function () {
          a.scheduled = false;
          var same = a.list.length === a.rendered.length && a.list.every(function (s, i) { return s === a.rendered[i]; });
          if (!same) { link(root, a.list); render(root); }
        });
      }
      function link(root, list) {
        list.forEach(function (sheet) {
          var s = sheets.get(sheet);
          if (s && s.roots.indexOf(root) < 0) s.roots.push(root);
        });
      }
      var descriptor = {
        configurable: true,
        enumerable: true,
        get: function () {
          var a = adopted.get(this);
          if (!a) {
            if (!this || (this.nodeType !== 9 && this.nodeType !== 11)) return [];
            a = { list: [], rendered: [], styles: [], observer: null, scheduled: false };
            adopted.set(this, a);
          }
          // The returned array is live: push/splice are picked up after the current task.
          syncLater(this);
          return a.list;
        },
        set: function (value) {
          if (value === null || value === undefined || typeof value.length !== 'number') {
            throw new TypeError('Failed to set adoptedStyleSheets: value is not a sequence');
          }
          var list = Array.prototype.slice.call(value);
          list.forEach(function (sheet) {
            if (!sheets.has(sheet) && !(canConstruct && sheet instanceof NativeSheet)) {
              throw makeDOMException('Failed to set adoptedStyleSheets: sheet is not a constructed CSSStyleSheet', 'NotAllowedError');
            }
          });
          var a = adopted.get(this);
          if (!a) { a = { list: [], rendered: [], styles: [], observer: null, scheduled: false }; adopted.set(this, a); }
          a.list = list;
          link(this, list);
          render(this);
        }
      };
      try { defineProperty(Document.prototype, 'adoptedStyleSheets', descriptor); } catch (e) {}
      if (typeof ShadowRoot === 'function') {
        try { defineProperty(ShadowRoot.prototype, 'adoptedStyleSheets', descriptor); } catch (e) {}
      }
    })();
  }
})();
"""#
    // END Pre164WebKitPolyfills
}

// MARK: - iOS < 17.0 polyfills

/// ES2025 Set methods (Safari 17.0), added only where missing. Arguments are "set-like" (`size`, `has`, `keys`), as in
/// the spec; the receiver must be a real Set. Must stay ES2020 (runs on iOS 15).
enum Pre17SetMethodsPolyfill {
    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    // BEGIN Pre17SetMethodsPolyfill
    static let source = #"""
(function () {
  'use strict';
  if (typeof Set !== 'function') return;
  var SP = Set.prototype;
  if (typeof SP.union === 'function' && typeof SP.isDisjointFrom === 'function') return;
  var has = SP.has, add = SP.add, del = SP['delete'], forEach = SP.forEach;
  var sizeOf = Object.getOwnPropertyDescriptor(SP, 'size').get;

  function def(name, fn) {
    if (name in SP) return;
    try { Object.defineProperty(fn, 'name', { value: name, configurable: true }); } catch (e) {}
    try { Object.defineProperty(SP, name, { value: fn, writable: true, configurable: true, enumerable: false }); } catch (e) {}
  }
  function requireSet(o, method) {
    try { sizeOf.call(o); } catch (e) { throw new TypeError('Set.prototype.' + method + ' called on incompatible receiver'); }
    return o;
  }
  function toIntegerOrInfinity(n) {
    if (n !== n || n === 0) return 0;
    if (n === Infinity || n === -Infinity) return n;
    return n < 0 ? Math.ceil(n) : Math.floor(n);
  }
  function setRecord(other, method) {
    if (other === null || (typeof other !== 'object' && typeof other !== 'function')) {
      throw new TypeError('Set.prototype.' + method + ': argument must be set-like');
    }
    var num = Number(other.size);
    if (num !== num) throw new TypeError('Set.prototype.' + method + ': size is not a number');
    var size = toIntegerOrInfinity(num);
    if (size < 0) throw new RangeError('Set.prototype.' + method + ': size must not be negative');
    var h = other.has, k = other.keys;
    if (typeof h !== 'function') throw new TypeError('Set.prototype.' + method + ': has is not a function');
    if (typeof k !== 'function') throw new TypeError('Set.prototype.' + method + ': keys is not a function');
    return { set: other, size: size, has: h, keys: k };
  }
  function otherHas(rec, value) { return !!rec.has.call(rec.set, value); }
  // Iterates the other set's keys; `fn` returning true stops early (closing the iterator).
  function eachKey(rec, fn) {
    var it = rec.keys.call(rec.set);
    if (it === null || typeof it !== 'object') throw new TypeError('keys() did not return an object');
    var next = it.next;
    for (;;) {
      var step = next.call(it);
      if (step === null || typeof step !== 'object') throw new TypeError('iterator result is not an object');
      if (step.done) return false;
      if (fn(step.value)) {
        if (typeof it['return'] === 'function') it['return']();
        return true;
      }
    }
  }
  function elements(set) { var out = []; forEach.call(set, function (v) { out.push(v); }); return out; }
  function copy(set) { var out = new Set(); forEach.call(set, function (v) { add.call(out, v); }); return out; }
  function canonical(v) { return v === 0 ? 0 : v; } // -0 → +0

  def('union', function union(other) {
    var O = requireSet(this, 'union'), rec = setRecord(other, 'union');
    var result = copy(O);
    eachKey(rec, function (v) { add.call(result, canonical(v)); return false; });
    return result;
  });
  def('intersection', function intersection(other) {
    var O = requireSet(this, 'intersection'), rec = setRecord(other, 'intersection');
    var result = new Set();
    if (sizeOf.call(O) <= rec.size) {
      elements(O).forEach(function (v) { if (otherHas(rec, v)) add.call(result, v); });
    } else {
      eachKey(rec, function (v) { v = canonical(v); if (has.call(O, v)) add.call(result, v); return false; });
    }
    return result;
  });
  def('difference', function difference(other) {
    var O = requireSet(this, 'difference'), rec = setRecord(other, 'difference');
    var result = copy(O);
    if (sizeOf.call(O) <= rec.size) {
      elements(O).forEach(function (v) { if (otherHas(rec, v)) del.call(result, v); });
    } else {
      eachKey(rec, function (v) { v = canonical(v); if (has.call(O, v)) del.call(result, v); return false; });
    }
    return result;
  });
  def('symmetricDifference', function symmetricDifference(other) {
    var O = requireSet(this, 'symmetricDifference'), rec = setRecord(other, 'symmetricDifference');
    var result = copy(O);
    eachKey(rec, function (v) {
      v = canonical(v);
      if (has.call(O, v)) del.call(result, v); else add.call(result, v);
      return false;
    });
    return result;
  });
  def('isSubsetOf', function isSubsetOf(other) {
    var O = requireSet(this, 'isSubsetOf'), rec = setRecord(other, 'isSubsetOf');
    if (sizeOf.call(O) > rec.size) return false;
    var list = elements(O);
    for (var i = 0; i < list.length; i++) if (!otherHas(rec, list[i])) return false;
    return true;
  });
  def('isSupersetOf', function isSupersetOf(other) {
    var O = requireSet(this, 'isSupersetOf'), rec = setRecord(other, 'isSupersetOf');
    if (sizeOf.call(O) < rec.size) return false;
    return !eachKey(rec, function (v) { return !has.call(O, v); });
  });
  def('isDisjointFrom', function isDisjointFrom(other) {
    var O = requireSet(this, 'isDisjointFrom'), rec = setRecord(other, 'isDisjointFrom');
    if (sizeOf.call(O) <= rec.size) {
      var list = elements(O);
      for (var i = 0; i < list.length; i++) if (otherHas(rec, list[i])) return false;
      return true;
    }
    return !eachKey(rec, function (v) { return has.call(O, v); });
  });
})();
"""#
    // END Pre17SetMethodsPolyfill
}

// MARK: - iOS < 17.4 polyfills

/// `Promise.withResolvers` and `AbortSignal.any` (both Safari 17.4), added only where missing. Must stay ES2020.
enum Pre174WebKitPolyfills {
    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    // BEGIN Pre174WebKitPolyfills
    static let source = #"""
(function () {
  'use strict';
  function def(target, name, fn) {
    if (!target || name in target) return;
    try { Object.defineProperty(fn, 'name', { value: name, configurable: true }); } catch (e) {}
    try { Object.defineProperty(target, name, { value: fn, writable: true, configurable: true, enumerable: false }); } catch (e) {}
  }

  // Promise.withResolvers
  if (typeof Promise === 'function') {
    def(Promise, 'withResolvers', function () {
      var C = typeof this === 'function' ? this : Promise;
      var resolve, reject;
      var promise = new C(function (res, rej) { resolve = res; reject = rej; });
      return { promise: promise, resolve: resolve, reject: reject };
    });
  }

  // AbortSignal.any: a signal that aborts (with the first source's reason) as soon as any source aborts.
  if (typeof AbortSignal === 'function' && typeof AbortController === 'function') {
    def(AbortSignal, 'any', function (signals) {
      if (signals === null || signals === undefined || typeof signals[Symbol.iterator] !== 'function') {
        throw new TypeError('AbortSignal.any: argument is not iterable');
      }
      var list = Array.from(signals);
      for (var i = 0; i < list.length; i++) {
        if (!(list[i] instanceof AbortSignal)) throw new TypeError('AbortSignal.any: element is not an AbortSignal');
      }
      var controller = new AbortController();
      for (var j = 0; j < list.length; j++) {
        if (list[j].aborted) { controller.abort(list[j].reason); return controller.signal; }
      }
      var handlers = [];
      function cleanup() {
        for (var k = 0; k < handlers.length; k++) list[k].removeEventListener('abort', handlers[k]);
        handlers = [];
      }
      list.forEach(function (signal) {
        var onAbort = function () { cleanup(); controller.abort(signal.reason); };
        handlers.push(onAbort);
        signal.addEventListener('abort', onAbort, { once: true });
      });
      return controller.signal;
    });
  }
})();
"""#
    // END Pre174WebKitPolyfills
}

// BEGIN WebCompatPure
// Pure Foundation code (no WebKit/UIKit): compiled on its own by scripts/test_ios15_polyfills.sh.

/// Rewrites CSS that iOS < 16.4 WebKit can't parse into equivalents it can. Only declaration values are touched
/// (selectors such as `.h-\[100dvh\]` stay intact); comments and strings are left alone; relative `url(…)` and
/// `@import "…"` references are made absolute (the text moves from the stylesheet into the document).
enum CSSCompatRewriter {
    struct Options: OptionSet {
        let rawValue: Int
        /// `overflow(-x|-y|-inline|-block): clip` → `hidden` (iOS 16).
        static let overflowClip = Options(rawValue: 1 << 0)
        /// `100dvh` / `svh` / `lvh` (+ `w`, `min`, `max`) → `100vh` … (iOS 15.4).
        static let viewportUnits = Options(rawValue: 1 << 1)
        /// `color-mix(in <space>, a [p%], b [p%])` → an `rgba()` when both colours are literal, else the first one (iOS 16.2).
        static let colorMix = Options(rawValue: 1 << 2)
        /// `light-dark(a, b)` → `a` (iOS 17.5).
        static let lightDark = Options(rawValue: 1 << 3)
        static let all: Options = [.overflowClip, .viewportUnits, .colorMix, .lightDark]
    }

    struct Result {
        var css: String
        /// Number of rewritten declarations (0: the text is returned unchanged).
        var changes: Int
    }

    static func rewrite(_ css: String, baseURL: URL?, options: Options) -> Result {
        guard needsWork(css, options: options) else { return Result(css: css, changes: 0) }
        let (code, segments) = protect(css, baseURL: baseURL)
        var changes = 0
        let rewritten = replaceMatches(of: declarationPattern, in: code) { groups in
            let property = groups[1], colon = groups[2], value = groups[3]
            let newValue = rewriteValue(value, property: property, options: options)
            if newValue == value { return nil }
            changes += 1
            return property + colon + newValue
        }
        guard changes > 0 else { return Result(css: css, changes: 0) }
        return Result(css: restore(rewritten, segments: segments), changes: changes)
    }

    // MARK: Prefilter

    private static func needsWork(_ css: String, options: Options) -> Bool {
        func has(_ needle: String) -> Bool { css.range(of: needle, options: .caseInsensitive) != nil }
        if options.contains(.overflowClip) && has("clip") { return true }
        if options.contains(.colorMix) && has("color-mix(") { return true }
        if options.contains(.lightDark) && has("light-dark(") { return true }
        if options.contains(.viewportUnits) {
            for unit in ["dvh", "svh", "lvh", "dvw", "svw", "lvw", "dvmin", "svmin", "lvmin", "dvmax", "svmax", "lvmax"] where has(unit) {
                return true
            }
        }
        return false
    }

    // MARK: Declarations

    /// Compiled regex, or nil for an invalid pattern (a bad pattern leaves the CSS untouched instead of trapping).
    private static func regex(pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    /// `property: value` followed by `;` or `}` (a selector such as `a:hover {` ends in `{`, so it never matches).
    private static let declarationPattern = regex(
        pattern: #"(?<![\w-])(-{0,2}[A-Za-z][\w-]*)(\s*:)([^;{}]*)(?=[;}])"#
    )
    private static let clipKeyword = regex(pattern: #"(?<![\w-])clip(?![\w-])"#, options: .caseInsensitive)
    private static let viewportUnit = regex(
        pattern: #"(?<![\w.\\-])([+-]?(?:\d*\.)?\d+(?:e[+-]?\d+)?)[dsl](v(?:w|h|min|max))(?![\w-])"#, options: .caseInsensitive
    )

    private static let overflowProperties: Set<String> = ["overflow", "overflow-x", "overflow-y", "overflow-inline", "overflow-block"]

    private static func rewriteValue(_ value: String, property: String, options: Options) -> String {
        // Cheap substring checks first: most declarations need nothing.
        let lower = value.lowercased()
        var out = value
        if options.contains(.overflowClip), lower.contains("clip"), overflowProperties.contains(property.lowercased()),
           let clipKeyword {
            out = clipKeyword.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "hidden")
        }
        if options.contains(.viewportUnits), lower.contains("dv") || lower.contains("sv") || lower.contains("lv"),
           let viewportUnit {
            out = viewportUnit.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1$2")
        }
        if options.contains(.lightDark), lower.contains("light-dark(") {
            out = replaceFunction("light-dark", in: out) { args in
                args.count == 2 ? args[0].trimmingCharacters(in: .whitespaces) : nil
            }
        }
        if options.contains(.colorMix), lower.contains("color-mix(") {
            out = replaceFunction("color-mix", in: out, transform: colorMixFallback)
        }
        return out
    }

    // MARK: Functions

    /// Replaces every `name(…)` (innermost first) with `transform(arguments)`; nil leaves that call as it is.
    /// Iterative with an explicit stack, so deeply nested CSS can never overflow the call stack.
    static func replaceFunction(_ name: String, in text: String, transform: ([String]) -> String?) -> String {
        let chars = Array(text)
        let lowerName = Array(name.lowercased())
        let nameCount = lowerName.count
        var out = ""
        out.reserveCapacity(chars.count)
        // Each frame holds the output before the call, the `name(` text and the index of its closing `)`;
        // `out` holds the call's arguments. Other parentheses (e.g. `rgb(…)`) stay part of the text.
        var frames: [(outer: String, prefix: String, close: Int)] = []
        var i = 0
        while i < chars.count {
            if let top = frames.last, i == top.close {
                let frame = frames.removeLast()
                let inner = out
                if let replacement = transform(splitTopLevel(inner)) {
                    out = frame.outer + replacement
                } else {
                    out = frame.outer + frame.prefix + inner + ")"
                }
                i += 1
                continue
            }
            if matchesName(chars, at: i, name: lowerName),
               i + nameCount < chars.count, chars[i + nameCount] == "(" {
                let open = i + nameCount
                if let close = matchingParen(chars, open: open), frames.last.map({ close < $0.close }) ?? true {
                    frames.append((outer: out, prefix: String(chars[i...open]), close: close))
                    out = ""
                    i = open + 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func matchesName(_ chars: [Character], at index: Int, name: [Character]) -> Bool {
        guard index + name.count <= chars.count else { return false }
        if index > 0 {
            let previous = chars[index - 1]
            if previous.isLetter || previous.isNumber || previous == "-" || previous == "_" { return false }
        }
        for (offset, c) in name.enumerated() where chars[index + offset].lowercased() != String(c) { return false }
        return true
    }

    private static func matchingParen(_ chars: [Character], open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < chars.count {
            if chars[i] == "(" { depth += 1 }
            if chars[i] == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func splitTopLevel(_ text: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for c in text {
            if c == "(" { depth += 1 }
            if c == ")" { depth -= 1 }
            if c == "," && depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(c)
            }
        }
        parts.append(current)
        return parts
    }

    // MARK: color-mix()

    struct RGBA: Equatable {
        var r, g, b, a: Double
    }

    private static let percentToken = regex(pattern: #"(?<![\w.#])(\d*\.?\d+)%(?![\w])"#)

    /// `color-mix(in <space>, <color> [<p>%], <color> [<p>%])`: mixed in sRGB (an approximation for other spaces)
    /// when both colours are literals, else the first colour.
    static func colorMixFallback(_ args: [String]) -> String? {
        guard args.count == 3, args[0].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("in ") else { return nil }
        let first = colorStop(args[1]), second = colorStop(args[2])
        guard !first.color.isEmpty, !second.color.isEmpty else { return nil }
        if let c1 = parseColor(first.color), let c2 = parseColor(second.color),
           let mixed = mix(c1, first.percent, c2, second.percent) {
            return format(mixed)
        }
        return first.color
    }

    private static func colorStop(_ text: String) -> (color: String, percent: Double?) {
        var color = text
        guard let percentToken else { return (color.trimmingCharacters(in: .whitespaces), nil) }
        var percent: Double?
        let range = NSRange(color.startIndex..., in: color)
        // The stop's own percentage is outside any parentheses (not the alpha inside rgb()/hsl()).
        for match in percentToken.matches(in: color, range: range).reversed() {
            guard let r = Range(match.range, in: color), let valueRange = Range(match.range(at: 1), in: color) else { continue }
            let depth = color[..<r.lowerBound].reduce(0) { $0 + ($1 == "(" ? 1 : $1 == ")" ? -1 : 0) }
            guard depth == 0 else { continue }
            percent = Double(color[valueRange])
            color.removeSubrange(r)
            break
        }
        return (color.trimmingCharacters(in: .whitespaces), percent)
    }

    private static func mix(_ c1: RGBA, _ p1: Double?, _ c2: RGBA, _ p2: Double?) -> RGBA? {
        var w1: Double, w2: Double
        switch (p1, p2) {
        case (nil, nil): (w1, w2) = (50, 50)
        case let (a?, nil): (w1, w2) = (a, 100 - a)
        case let (nil, b?): (w1, w2) = (100 - b, b)
        case let (a?, b?): (w1, w2) = (a, b)
        }
        guard w1 >= 0, w2 >= 0, w1 <= 100, w2 <= 100 else { return nil }
        let sum = w1 + w2
        guard sum > 0 else { return nil }
        let alphaMultiplier = sum < 100 ? sum / 100 : 1
        w1 /= sum
        w2 /= sum
        let alpha = c1.a * w1 + c2.a * w2
        func channel(_ x: Double, _ y: Double) -> Double {
            alpha == 0 ? 0 : (x * c1.a * w1 + y * c2.a * w2) / alpha
        }
        return RGBA(r: channel(c1.r, c2.r), g: channel(c1.g, c2.g), b: channel(c1.b, c2.b), a: alpha * alphaMultiplier)
    }

    static func format(_ c: RGBA) -> String {
        func byte(_ v: Double) -> Int { Int(min(255, max(0, v)).rounded()) }
        let alpha = (min(1, max(0, c.a)) * 1000).rounded() / 1000
        if alpha >= 1 { return "rgb(\(byte(c.r)), \(byte(c.g)), \(byte(c.b)))" }
        return "rgba(\(byte(c.r)), \(byte(c.g)), \(byte(c.b)), \(formatNumber(alpha)))"
    }

    private static func formatNumber(_ value: Double) -> String {
        var text = String(format: "%.3f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private static let namedColors: [String: RGBA] = [
        "transparent": RGBA(r: 0, g: 0, b: 0, a: 0),
        "black": RGBA(r: 0, g: 0, b: 0, a: 1), "white": RGBA(r: 255, g: 255, b: 255, a: 1),
        "red": RGBA(r: 255, g: 0, b: 0, a: 1), "green": RGBA(r: 0, g: 128, b: 0, a: 1),
        "blue": RGBA(r: 0, g: 0, b: 255, a: 1), "gray": RGBA(r: 128, g: 128, b: 128, a: 1),
        "grey": RGBA(r: 128, g: 128, b: 128, a: 1), "silver": RGBA(r: 192, g: 192, b: 192, a: 1),
        "yellow": RGBA(r: 255, g: 255, b: 0, a: 1), "orange": RGBA(r: 255, g: 165, b: 0, a: 1),
    ]

    /// `#rgb[a]`, `#rrggbb[aa]`, `rgb()/rgba()` (comma or space syntax, `/ alpha`) and a few named colours.
    static func parseColor(_ text: String) -> RGBA? {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let named = namedColors[s] { return named }
        if s.hasPrefix("#") {
            let hex = Array(s.dropFirst())
            guard hex.allSatisfy(\.isHexDigit) else { return nil }
            func value(_ chars: ArraySlice<Character>) -> Double { Double(Int(String(chars), radix: 16) ?? 0) }
            switch hex.count {
            case 3, 4:
                let v = hex.map { value([$0, $0][...]) }
                return RGBA(r: v[0], g: v[1], b: v[2], a: hex.count == 4 ? v[3] / 255 : 1)
            case 6, 8:
                return RGBA(r: value(hex[0..<2]), g: value(hex[2..<4]), b: value(hex[4..<6]),
                            a: hex.count == 8 ? value(hex[6..<8]) / 255 : 1)
            default:
                return nil
            }
        }
        guard s.hasPrefix("rgb"), let open = s.firstIndex(of: "("), s.hasSuffix(")") else { return nil }
        let body = s[s.index(after: open)..<s.index(before: s.endIndex)]
        let parts = body.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ",", with: " ")
            .split(separator: " ").map(String.init)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        func number(_ token: String, scale: Double) -> Double? {
            if token.hasSuffix("%") { return Double(token.dropLast()).map { $0 / 100 * scale } }
            return Double(token)
        }
        guard let r = number(parts[0], scale: 255), let g = number(parts[1], scale: 255),
              let b = number(parts[2], scale: 255) else { return nil }
        let a = parts.count == 4 ? number(parts[3], scale: 1) : 1
        guard let a else { return nil }
        return RGBA(r: r, g: g, b: b, a: a)
    }

    // MARK: Comments, strings and url()

    private static let open: Unicode.Scalar = "\u{E000}"
    private static let close: Unicode.Scalar = "\u{E001}"

    /// Replaces comments, strings and `url(…)` with numbered placeholders (absolutising URLs on the way).
    /// Works on unicode scalars: a few MB of CSS stays cheap (no grapheme breaking).
    private static func protect(_ css: String, baseURL: URL?) -> (String, [String]) {
        let chars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        var segments: [String] = []
        func text(_ range: Range<Int>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: chars[range])
            return String(view)
        }
        func placeholder(_ segment: String) {
            out.append(open)
            out.append(contentsOf: String(segments.count).unicodeScalars)
            out.append(close)
            segments.append(segment)
        }
        func isIdent(_ c: Unicode.Scalar) -> Bool {
            if c.isASCII { return (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "-" || c == "_" }
            return CharacterSet.alphanumerics.contains(c)
        }
        func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\n" || c == "\t" || c == "\r" || c == "\u{0C}" }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                var end = i + 2
                while end + 1 < chars.count, !(chars[end] == "*" && chars[end + 1] == "/") { end += 1 }
                end = min(chars.count, end + 2)
                placeholder(text(i..<end))
                i = end
                continue
            }
            if c == "\"" || c == "'" {
                let end = stringEnd(chars, from: i)
                if let base = baseURL, end - i >= 2, endsWithImport(out) {
                    placeholder(quoted(absolute(text((i + 1)..<(end - 1)), base: base)))
                } else {
                    placeholder(text(i..<end))
                }
                i = end
                continue
            }
            if c == "u" || c == "U", i + 3 < chars.count, text(i..<(i + 4)).lowercased() == "url(",
               i == 0 || !isIdent(chars[i - 1]) {
                var j = i + 4
                while j < chars.count, isSpace(chars[j]) { j += 1 }
                let raw: String
                if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                    let end = stringEnd(chars, from: j)
                    raw = text((j + 1)..<max(j + 1, end - 1))
                    j = end
                    while j < chars.count, chars[j] != ")" { j += 1 }
                } else {
                    let start = j
                    while j < chars.count, chars[j] != ")" { j += 1 }
                    raw = text(start..<j).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let end = min(chars.count, j + 1)
                if let base = baseURL {
                    placeholder("url(" + quoted(absolute(raw, base: base)) + ")")
                } else {
                    placeholder(text(i..<end))
                }
                i = end
                continue
            }
            out.append(c)
            i += 1
        }
        return (String(out), segments)
    }

    private static func stringEnd(_ chars: [Unicode.Scalar], from start: Int) -> Int {
        let quote = chars[start]
        var i = start + 1
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == quote || chars[i] == "\n" { return i + 1 }
            i += 1
        }
        return chars.count
    }

    private static func endsWithImport(_ text: String.UnicodeScalarView) -> Bool {
        let trimmed = text.reversed().drop(while: { CharacterSet.whitespacesAndNewlines.contains($0) })
        var view = String.UnicodeScalarView()
        view.append(contentsOf: trimmed.prefix(7).reversed())
        return String(view).lowercased() == "@import"
    }

    private static func absolute(_ raw: String, base: URL) -> String {
        let lower = raw.lowercased()
        if raw.isEmpty || raw.hasPrefix("#") || lower.hasPrefix("data:") { return raw }
        return URL(string: raw, relativeTo: base)?.absoluteURL.absoluteString ?? raw
    }

    private static func quoted(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\a ")
        return "\"" + escaped + "\""
    }

    private static let placeholderPattern = regex(pattern: "\u{E000}(\\d+)\u{E001}")

    private static func restore(_ text: String, segments: [String]) -> String {
        replaceMatches(of: placeholderPattern, in: text) { groups in
            Int(groups[1]).flatMap { $0 < segments.count ? segments[$0] : nil }
        }
    }

    // MARK: Regex helpers

    /// Replaces each match with `transform(groups)` (group 0 = whole match); nil keeps the match.
    private static func replaceMatches(of regex: NSRegularExpression?, in text: String, transform: ([String]) -> String?) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let r = match.range(at: index)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            guard let replacement = transform(groups) else { continue }
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            out += replacement
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}

/// Last line of defence for text that came from a web page or WebKit before it reaches Diagnostics: URLs, `www.`
/// names, host names (common TLDs), IPv4 addresses, quoted host names and the page's own host become `[origin]`.
enum WebTextSanitizer {
    private static let patterns: [NSRegularExpression] = [
        #"(?i)\b[a-z][a-z0-9+.\-]*://[^\s'"<>()\[\]{}]*"#,
        #"(?i)\bwww\.[^\s'"<>()\[\]{}]+"#,
        #"(?i)\b(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)+(?:com|net|org|edu|gov|mil|int|info|biz|io|dev|app|co|uk|us|ca|au|de|fr|es|it|nl|be|ch|at|se|no|dk|fi|pl|cz|ru|ua|jp|cn|kr|tw|hk|sg|in|br|mx|ar|eu|me|tv|ai|ly|gg|xyz|site|online|page|cloud|so|to|fm|news|blog|shop|store|tech)\b(?::\d+)?"#,
        #"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#,
        // “host.name” (Apple's localized errors, e.g. certificate errors, quote the server name in curly quotes).
        #"[“‘][^“”‘’\s]*\.[^“”‘’\s]+[”’]"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func sanitize(_ text: String, pageHost: String?, maxLength: Int = 300) -> String {
        var s = String(text.prefix(maxLength * 2))
        if let host = pageHost?.lowercased(), !host.isEmpty {
            s = s.replacingOccurrences(of: host, with: "[origin]", options: .caseInsensitive)
            if host.hasPrefix("www.") {
                s = s.replacingOccurrences(of: String(host.dropFirst(4)), with: "[origin]", options: .caseInsensitive)
            }
        }
        for regex in patterns {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "[origin]")
        }
        // A port left behind by the page-host replacement.
        s = s.replacingOccurrences(of: #"\[origin\]:\d+"#, with: "[origin]", options: .regularExpression)
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s.count > maxLength ? String(s.prefix(maxLength)) + "…" : s
    }
}
// END WebCompatPure
