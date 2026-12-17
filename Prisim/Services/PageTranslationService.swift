import Foundation
import NaturalLanguage
import WebKit
#if canImport(Translation)
import Translation
#endif

/// Per-tab webpage translation lifecycle.
enum PageTranslationState: Equatable {
    case idle
    case translating
    case translated(sourceLang: String, targetLang: String)
    case error(String)
}

/// Foreign page language detected via `NaturalLanguage` after `didFinish`.
struct DetectedPageLanguage: Equatable {
    let code: String
    let displayName: String
}

/// Backend-agnostic batch translation interface.
protocol PageTranslator {
    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)]
}

enum PageTranslatorError: LocalizedError {
    case emptyBatch
    case invalidEndpoint
    case httpError(Int)
    case invalidResponse
    case countMismatch(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .emptyBatch: return "No text to translate."
        case .invalidEndpoint: return "Invalid translation endpoint."
        case .httpError(let code): return "Translation service returned HTTP \(code)."
        case .invalidResponse: return "Could not read translation response."
        case .countMismatch(let expected, let actual):
            return "Translation count mismatch (\(actual) of \(expected))."
        }
    }
}

/// Splits a translation batch into non-empty items that need translation and whitespace-only passthrough items.
private func partitionTranslatableBatch(
    _ batch: [(id: String, text: String)]
) -> (translatable: [(id: String, text: String)], passthrough: [String: String]) {
    var translatable: [(id: String, text: String)] = []
    var passthrough: [String: String] = [:]
    translatable.reserveCapacity(batch.count)
    for item in batch {
        if item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            passthrough[item.id] = item.text
        } else {
            translatable.append(item)
        }
    }
    return (translatable, passthrough)
}

/// Reassembles translated non-empty items and passthrough items in the original batch order.
private func mergeTranslatedBatch(
    original: [(id: String, text: String)],
    translated: [(id: String, text: String)],
    passthrough: [String: String]
) -> [(id: String, text: String)] {
    var byID = passthrough
    for item in translated {
        byID[item.id] = item.text
    }
    return original.compactMap { item in
        guard let text = byID[item.id] else { return nil }
        return (id: item.id, text: text)
    }
}

#if canImport(Translation)
/// iOS 18+ on-device Apple `Translation` backend.
@available(iOS 18.0, *)
struct ApplePageTranslator: PageTranslator {
    let session: TranslationSession

    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)] {
        guard !batch.isEmpty else { return [] }
        let (translatable, passthrough) = partitionTranslatableBatch(batch)
        guard !translatable.isEmpty else { return batch }
        let requests = translatable.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
        }
        var byID: [String: String] = passthrough
        for try await response in session.translate(batch: requests) {
            if let id = response.clientIdentifier {
                byID[id] = response.targetText
            }
        }
        return batch.compactMap { item in
            guard let translated = byID[item.id] else { return nil }
            return (id: item.id, text: translated)
        }
    }

    func translateStreaming(
        batch: [(id: String, text: String)],
        onItem: @MainActor @escaping (String, String) -> Void
    ) async throws {
        guard !batch.isEmpty else { return }
        let (translatable, passthrough) = partitionTranslatableBatch(batch)
        for item in batch where passthrough[item.id] != nil {
            await onItem(item.id, item.text)
        }
        guard !translatable.isEmpty else { return }
        let requests = translatable.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
        }
        for try await response in session.translate(batch: requests) {
            guard !Task.isCancelled else { return }
            if let id = response.clientIdentifier {
                await onItem(id, response.targetText)
            }
        }
    }
}
#endif

/// iOS 15–17 primary backend: Microsoft Edge batch translation over `PrivacyNetwork.session`.
struct EdgePageTranslator: PageTranslator {
    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)] {
        guard !batch.isEmpty else { return [] }
        let (translatable, passthrough) = partitionTranslatableBatch(batch)
        guard !translatable.isEmpty else { return batch }

        var components = URLComponents(string: "https://edge.microsoft.com/translate/translatetext")
        var queryItems = [
            URLQueryItem(name: "to", value: target),
            URLQueryItem(name: "isEnterpriseClient", value: "false")
        ]
        if let source, !source.isEmpty {
            queryItems.append(URLQueryItem(name: "from", value: source))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw PageTranslatorError.invalidEndpoint }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: translatable.map(\.text))

        let (data, response) = try await PrivacyNetwork.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PageTranslatorError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw PageTranslatorError.httpError(http.statusCode) }

        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PageTranslatorError.invalidResponse
        }
        guard entries.count == translatable.count else {
            throw PageTranslatorError.countMismatch(expected: translatable.count, actual: entries.count)
        }
        let translated: [(id: String, text: String)] = try zip(translatable, entries).map { item, entry in
            guard let translations = entry["translations"] as? [[String: Any]],
                  let text = translations.first?["text"] as? String else {
                throw PageTranslatorError.invalidResponse
            }
            return (id: item.id, text: text)
        }
        return mergeTranslatedBatch(original: batch, translated: translated, passthrough: passthrough)
    }
}

/// iOS 15–17 fallback backend: Google Translate `gtx` endpoint over `PrivacyNetwork.session`.
struct GoogleGTXPageTranslator: PageTranslator {
    private static let separator = "\n§\n"

    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)] {
        guard !batch.isEmpty else { return [] }
        let (translatable, passthrough) = partitionTranslatableBatch(batch)
        guard !translatable.isEmpty else { return batch }

        let joined = translatable.map(\.text).joined(separator: Self.separator)
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: (source?.isEmpty == false) ? source : "auto"),
            URLQueryItem(name: "tl", value: target),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: joined)
        ]
        guard let url = components?.url else { throw PageTranslatorError.invalidEndpoint }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, response) = try await PrivacyNetwork.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PageTranslatorError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw PageTranslatorError.httpError(http.statusCode) }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = root.first as? [[Any]] else {
            throw PageTranslatorError.invalidResponse
        }
        let combined = segments.compactMap { $0.first as? String }.joined()
        let split = combined.components(separatedBy: "§").map {
            $0.trimmingCharacters(in: CharacterSet.newlines)
        }
        guard split.count == translatable.count else {
            throw PageTranslatorError.countMismatch(expected: translatable.count, actual: split.count)
        }
        let translated = zip(translatable, split).map { (id: $0.id, text: $1) }
        return mergeTranslatedBatch(original: batch, translated: translated, passthrough: passthrough)
    }
}

/// Tries Microsoft Edge batch translation first, falling back to Google `gtx`.
struct NetworkPageTranslator: PageTranslator {
    private let edge = EdgePageTranslator()
    private let google = GoogleGTXPageTranslator()

    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)] {
        do {
            return try await edge.translate(batch: batch, from: source, to: target)
        } catch {
            return try await google.translate(batch: batch, from: source, to: target)
        }
    }
}

/// Isolated `WKContentWorld` DOM walker, `MutationObserver`, session cache, and `NLLanguageRecognizer` helper.
enum PageTranslationBridge {
    static let world = WKContentWorld.world(name: "PageTranslator")
    static let handlerName = "prisimPageTranslator"

    /// Weak wrapper so `WKUserContentController` never retains `BrowserTab`.
    final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    static let targetLanguageKey = "ag_translateTargetLanguage"
    static let defaultTargetLanguageCode = "en"
    static let autoTranslateKey = "ag_autoTranslatePages"
    static let autoTranslateDefault = true

    static var isAutoTranslateEnabled: Bool {
        UserDefaults.standard.object(forKey: autoTranslateKey) == nil
            ? autoTranslateDefault
            : UserDefaults.standard.bool(forKey: autoTranslateKey)
    }

    static func hasExplicitHTMLLang(_ langCode: String?) -> Bool {
        guard let langCode else { return false }
        let base = baseLanguageCode(langCode)
        return !base.isEmpty && base != "und"
    }

    static func matchesPreferredTargetLanguage(_ langCode: String?) -> Bool {
        guard let langCode else { return false }
        let detectedBase = baseLanguageCode(langCode)
        let targetBase = baseLanguageCode(preferredTargetLanguage().code)
        return !detectedBase.isEmpty && !targetBase.isEmpty && detectedBase == targetBase
    }

    /// Detects the page's dominant language and returns it when it differs from the configured target language.
    static func detectLanguage(from sample: String, htmlLang: String? = nil) -> DetectedPageLanguage? {
        let targetBase = baseLanguageCode(preferredTargetLanguage().code)
        guard !targetBase.isEmpty else { return nil }

        if let htmlLang {
            let trimmedLang = htmlLang.trimmingCharacters(in: .whitespacesAndNewlines)
            let htmlBase = baseLanguageCode(trimmedLang)
            if !htmlBase.isEmpty && htmlBase != "und" {
                if htmlBase == targetBase {
                    return nil
                }
                let displayName = Locale.current.localizedString(forLanguageCode: trimmedLang)
                    ?? Locale.current.localizedString(forLanguageCode: htmlBase)
                    ?? trimmedLang.uppercased()
                return DetectedPageLanguage(code: trimmedLang, displayName: displayName)
            }
        }

        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonWhitespaceCount = trimmed.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }.count
        guard nonWhitespaceCount >= 35 else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(trimmed.prefix(1500)))
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)

        if hypotheses.contains(where: { baseLanguageCode($0.key.rawValue) == targetBase && $0.value >= 0.35 }) {
            return nil
        }
        guard let top = hypotheses.max(by: { $0.value < $1.value }),
              top.key != .undetermined,
              top.value >= 0.55 else {
            return nil
        }

        let detectedBase = baseLanguageCode(top.key.rawValue)
        guard !detectedBase.isEmpty, detectedBase != targetBase else { return nil }

        let displayName = Locale.current.localizedString(forLanguageCode: top.key.rawValue)
            ?? Locale.current.localizedString(forLanguageCode: detectedBase)
            ?? top.key.rawValue.uppercased()
        return DetectedPageLanguage(code: top.key.rawValue, displayName: displayName)
    }

    static func preferredTargetLanguage() -> (code: String, name: String) {
        let raw = UserDefaults.standard.string(forKey: targetLanguageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (raw?.isEmpty == false) ? raw! : defaultTargetLanguageCode
        if let match = targetLanguages.first(where: { $0.code.caseInsensitiveCompare(code) == .orderedSame }) {
            return match
        }
        let base = baseLanguageCode(code)
        let name = Locale.current.localizedString(forLanguageCode: code)
            ?? Locale.current.localizedString(forLanguageCode: base)
            ?? "English"
        return (code, name)
    }

    static let targetLanguages: [(code: String, name: String)] = [
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("zh-Hans", "Chinese (Simplified)"),
        ("ar", "Arabic"),
        ("ru", "Russian"),
        ("hi", "Hindi")
    ]

    private static func baseLanguageCode(_ identifier: String) -> String {
        identifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .first
            .map { String($0).lowercased() } ?? ""
    }

    /// Injected in `.world(name: "PageTranslator")` on the main frame.
    static let userScript = WKUserScript(
        source: scriptSource,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true,
        in: world
    )

    private static let scriptSource = #"""
    (function () {
      if (window.__prisimTranslator) return;

      var SKIP_TAGS = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, CODE: 1, PRE: 1, SVG: 1, TEXTAREA: 1, INPUT: 1 };
      var ATTRS = ["placeholder", "alt", "title", "aria-label"];
      var MAX_BATCH_ITEMS = 30;
      var MAX_BATCH_CHARS = 2500;

      var entries = new Map();
      var nodeKeyMap = new WeakMap();
      var sessionCache = new Map();
      var queuedIds = new Set();
      var pendingQueue = [];
      var activeSessionId = null;
      var activeTargetCode = "";
      var showingOriginal = false;
      var nextSeq = 1;
      var observer = null;
      var mutationTimer = null;
      var settleTimer = null;
      var pendingMutations = [];
      var flushScheduled = false;

      function cacheKey(text) {
        return (activeTargetCode || "") + "|" + text;
      }

      function isSkippedElement(el) {
        while (el && el.nodeType === 1) {
          if (SKIP_TAGS[el.tagName]) return true;
          if (el.getAttribute && el.getAttribute("translate") === "no") return true;
          el = el.parentElement;
        }
        return false;
      }

      function isTranslatableText(text) {
        if (!text) return false;
        var trimmed = text.trim();
        if (!trimmed) return false;
        return /[A-Za-z\u00C0-\u024F\u0400-\u04FF\u0600-\u06FF\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]/.test(trimmed);
      }

      function isInViewport(node) {
        try {
          var el = node.nodeType === 1 ? node : node.parentElement;
          if (!el || !el.getBoundingClientRect) return false;
          var r = el.getBoundingClientRect();
          return r.bottom >= -120 && r.top <= (window.innerHeight || 900) + 120 && r.width > 0 && r.height > 0;
        } catch (e) {
          return false;
        }
      }

      function registerEntry(node, attr, originalText) {
        var key = nodeKeyMap.get(node);
        if (!key) {
          key = {};
          nodeKeyMap.set(node, key);
        }
        var prop = attr || "__text__";
        var id = key[prop];
        var entry;
        if (id && entries.has(id)) {
          entry = entries.get(id);
        } else {
          id = "t" + (nextSeq++);
          key[prop] = id;
          entry = { node: node, attr: attr || null, originalText: originalText };
          entries.set(id, entry);
        }

        var cached = sessionCache.get(cacheKey(entry.originalText));
        if (cached !== undefined) {
          if (!showingOriginal) writeEntry(entry, cached);
          return id;
        }
        if (!queuedIds.has(id)) {
          queuedIds.add(id);
          pendingQueue.push({ id: id, text: entry.originalText, visible: isInViewport(node) });
        }
        return id;
      }

      function writeEntry(entry, text) {
        if (!entry || !entry.node) return;
        if (entry.attr) {
          if (entry.node.getAttribute && entry.node.getAttribute(entry.attr) !== text) {
            entry.node.setAttribute(entry.attr, text);
          }
        } else if (entry.node.nodeValue !== text) {
          entry.node.nodeValue = text;
        }
      }

      function collectRoot(root) {
        if (!root) return;
        if (root.nodeType === 3) {
          if (!isSkippedElement(root.parentElement) && isTranslatableText(root.nodeValue)) {
            registerEntry(root, null, root.nodeValue);
          }
          return;
        }
        if (root.nodeType !== 1 && root.nodeType !== 9) return;
        var baseEl = root.nodeType === 9 ? (root.body || root.documentElement) : root;
        if (!baseEl || isSkippedElement(baseEl)) return;

        var walker = document.createTreeWalker(baseEl, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, {
          acceptNode: function (node) {
            if (node.nodeType === 1) {
              return isSkippedElement(node) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
            }
            return isTranslatableText(node.nodeValue) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
          }
        });

        function handleElementAttrs(el) {
          for (var i = 0; i < ATTRS.length; i++) {
            var attr = ATTRS[i];
            if (el.hasAttribute && el.hasAttribute(attr)) {
              var val = el.getAttribute(attr);
              if (isTranslatableText(val)) registerEntry(el, attr, val);
            }
          }
        }

        if (baseEl.nodeType === 1) handleElementAttrs(baseEl);
        var current;
        while ((current = walker.nextNode())) {
          if (current.nodeType === 1) {
            handleElementAttrs(current);
          } else if (current.nodeType === 3 && !isSkippedElement(current.parentElement)) {
            registerEntry(current, null, current.nodeValue);
          }
        }
      }

      function postBatch(sessionId, items) {
        if (!items.length || !window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.prisimPageTranslator) return;
        window.webkit.messageHandlers.prisimPageTranslator.postMessage({
          type: "batch",
          sessionId: sessionId,
          items: items
        });
      }

      function postComplete(sessionId) {
        if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.prisimPageTranslator) return;
        window.webkit.messageHandlers.prisimPageTranslator.postMessage({
          type: "complete",
          sessionId: sessionId
        });
      }

      function flushQueue() {
        flushScheduled = false;
        if (!activeSessionId) return;
        if (!pendingQueue.length) {
          postComplete(activeSessionId);
          return;
        }
        pendingQueue.sort(function (a, b) {
          return (a.visible === b.visible) ? 0 : (a.visible ? -1 : 1);
        });
        var batch = [];
        var chars = 0;
        while (pendingQueue.length && batch.length < MAX_BATCH_ITEMS) {
          var next = pendingQueue[0];
          if (batch.length > 0 && chars + next.text.length > MAX_BATCH_CHARS) break;
          pendingQueue.shift();
          batch.push({ id: next.id, text: next.text });
          chars += next.text.length;
        }
        postBatch(activeSessionId, batch);
        if (pendingQueue.length) {
          flushScheduled = true;
          setTimeout(flushQueue, 0);
        } else {
          postComplete(activeSessionId);
        }
      }

      function startObserver() {
        stopObserver();
        if (typeof MutationObserver !== "function" || !document.body) return;
        observer = new MutationObserver(function (mutations) {
          if (!activeSessionId) return;
          for (var i = 0; i < mutations.length; i++) {
            var m = mutations[i];
            if (m.type === "childList") {
              for (var j = 0; j < m.addedNodes.length; j++) {
                pendingMutations.push(m.addedNodes[j]);
              }
            }
          }
          if (!pendingMutations.length) return;
          clearTimeout(mutationTimer);
          mutationTimer = setTimeout(function () {
            var roots = pendingMutations.splice(0, pendingMutations.length);
            for (var k = 0; k < roots.length; k++) collectRoot(roots[k]);
            if (pendingQueue.length && !flushScheduled) flushQueue();
          }, 250);
        });
        observer.observe(document.body, { childList: true, subtree: true });
      }

      function stopObserver() {
        clearTimeout(mutationTimer);
        mutationTimer = null;
        pendingMutations = [];
        if (observer) {
          observer.disconnect();
          observer = null;
        }
      }

      window.__prisimTranslator = {
        sampleText: function () {
          var lang = (document.documentElement && document.documentElement.lang) ? String(document.documentElement.lang).trim() : "";
          var base = lang.replace(/_/g, "-").split("-")[0].toLowerCase();
          if (base && base !== "und") {
            return { lang: lang, text: "" };
          }
          var text = (document.body && document.body.innerText) ? document.body.innerText : "";
          return { lang: lang, text: text.replace(/\s+/g, " ").trim().slice(0, 1500) };
        },
        start: function (sessionId, targetCode) {
          if (activeSessionId && activeSessionId !== sessionId) {
            this.restore();
          }
          clearTimeout(settleTimer);
          settleTimer = null;
          activeSessionId = sessionId;
          activeTargetCode = targetCode || "";
          showingOriginal = false;
          queuedIds.clear();
          pendingQueue = [];
          collectRoot(document.body);
          startObserver();
          var total = entries.size;
          if (pendingQueue.length) {
            flushQueue();
          } else if (total === 0) {
            settleTimer = setTimeout(function () {
              settleTimer = null;
              if (activeSessionId !== sessionId) return;
              collectRoot(document.body);
              if (pendingQueue.length) {
                flushQueue();
              } else {
                postComplete(sessionId);
              }
            }, 300);
          } else {
            postComplete(sessionId);
          }
          return total;
        },
        apply: function (sessionId, items) {
          if (!activeSessionId || activeSessionId !== sessionId || !Array.isArray(items)) return;
          for (var i = 0; i < items.length; i++) {
            var item = items[i];
            var entry = entries.get(item.id);
            if (!entry) continue;
            sessionCache.set(cacheKey(entry.originalText), item.text);
            if (!showingOriginal) writeEntry(entry, item.text);
          }
        },
        setShowingOriginal: function (flag) {
          showingOriginal = !!flag;
          entries.forEach(function (entry) {
            if (showingOriginal) {
              writeEntry(entry, entry.originalText);
            } else {
              var translated = sessionCache.get(cacheKey(entry.originalText));
              if (translated !== undefined) writeEntry(entry, translated);
            }
          });
        },
        rescan: function () {
          if (!activeSessionId || showingOriginal || !document.body) return;
          collectRoot(document.body);
          if (pendingQueue.length && !flushScheduled) flushQueue();
        },
        restore: function () {
          clearTimeout(settleTimer);
          settleTimer = null;
          stopObserver();
          activeSessionId = null;
          showingOriginal = true;
          queuedIds.clear();
          pendingQueue = [];
          entries.forEach(function (entry) {
            writeEntry(entry, entry.originalText);
          });
        },
        stop: function () {
          this.restore();
          entries.clear();
          sessionCache.clear();
          nodeKeyMap = new WeakMap();
          nextSeq = 1;
        }
      };
    })();
    """#
}
