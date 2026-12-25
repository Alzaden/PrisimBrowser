import Foundation
import NaturalLanguage
import SwiftUI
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
) throws -> [(id: String, text: String)] {
    var byID = passthrough
    for item in translated {
        byID[item.id] = item.text
    }
    let merged: [(id: String, text: String)] = original.compactMap { item in
        guard let text = byID[item.id] else { return nil }
        return (id: item.id, text: text)
    }
    guard merged.count == original.count else {
        throw PageTranslatorError.countMismatch(expected: original.count, actual: merged.count)
    }
    return merged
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
        var translated: [(id: String, text: String)] = []
        for try await response in session.translate(batch: requests) {
            guard let id = response.clientIdentifier else { continue }
            translated.append((id: id, text: response.targetText))
        }
        return try mergeTranslatedBatch(original: batch, translated: translated, passthrough: passthrough)
    }
}

/// Owns the SwiftUI `.translationTask` that supplies the on-device `TranslationSession` (iOS 18+). A
/// `TranslationSession` can only be created by `.translationTask`, so `BrowserView` hosts
/// `PageTranslationHostView`; tabs borrow the shared session for a batch and fall back to
/// `NetworkPageTranslator` when the language pair isn't installed or no session is available.
@available(iOS 18.0, *)
@MainActor
final class AppleTranslationBridge: ObservableObject {
    static let shared = AppleTranslationBridge()

    /// Read by `AppleTranslationHostView`; changing it starts a new `.translationTask` with a fresh session.
    @Published private(set) var configuration: TranslationSession.Configuration?

    private var activeToken: UUID?
    private var hostToken: UUID?
    private var session: TranslationSession?
    private var activeSource: String?
    private var activeTarget: String?
    private var inFlight = 0
    private var idleTask: Task<Void, Never>?
    private var availabilityCache: [String: (installed: Bool, checkedAt: Date)] = [:]
    private var waiters: [UUID: CheckedContinuation<TranslationSession?, Never>] = [:]
    private var waiterTimeouts: [UUID: Task<Void, Never>] = [:]

    private static let sessionTimeoutNanoseconds: UInt64 = 5_000_000_000
    private static let idleTimeoutNanoseconds: UInt64 = 30_000_000_000
    private static let availabilityLifetime: TimeInterval = 60

    private init() {}

    /// Translates one batch on device when the pair is installed and the session is free. Returns nil so the
    /// caller falls back to `NetworkPageTranslator` when on-device translation can't take this batch.
    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)]? {
        guard !batch.isEmpty else { return [] }
        guard let session = await acquireSession(source: source, target: target, sample: batch[0].text) else {
            return nil
        }
        inFlight += 1
        idleTask?.cancel()
        idleTask = nil
        defer {
            inFlight = max(0, inFlight - 1)
            if inFlight == 0 { scheduleIdleTeardown() }
        }
        do {
            return try await ApplePageTranslator(session: session).translate(batch: batch, from: source, to: target)
        } catch {
            // Interrupted or model unavailable: drop this session; the caller uses the network backend.
            if activeTarget == target { endSession() }
            return nil
        }
    }

    /// Called by the host view for the configuration's `.translationTask`. Keeps the task (and therefore the
    /// session) alive until the session is ended or SwiftUI cancels it.
    func host(session: TranslationSession) async {
        guard let token = activeToken else { return }
        hostToken = token
        self.session = session
        for id in Array(waiters.keys) { resumeWaiter(id, with: session) }
        while !Task.isCancelled && hostToken == token {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if hostToken == token {
            hostToken = nil
            self.session = nil
            for id in Array(waiters.keys) { resumeWaiter(id, with: nil) }
        }
    }

    // MARK: Session lifecycle

    private func acquireSession(source: String?, target: String, sample: String) async -> TranslationSession? {
        let samePair = activeTarget == target && (activeSource == source || activeSource == nil || source == nil)
        if let session, samePair { return session }
        if let token = activeToken {
            // Join a session that is starting for the same pair; a different pair stays on the network backend.
            guard samePair else { return nil }
            return await waitForSession(token: token)
        }
        guard await isInstalled(source: source, target: target, sample: sample) else { return nil }
        // Another batch may have started (or finished starting) a session during the availability check: join it
        // instead of replacing its token, which would orphan that batch's waiter and send it to the network.
        if activeToken != nil || session != nil {
            return await acquireSession(source: source, target: target, sample: sample)
        }
        let token = UUID()
        activeToken = token
        activeSource = source
        activeTarget = target
        configuration = TranslationSession.Configuration(
            source: source.flatMap { $0.isEmpty ? nil : Locale.Language(identifier: $0) },
            target: Locale.Language(identifier: target)
        )
        let acquired = await waitForSession(token: token)
        if acquired == nil, activeToken == token { endSession() }
        return acquired
    }

    private func waitForSession(token: UUID) async -> TranslationSession? {
        if hostToken == token, let session { return session }
        guard activeToken == token else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TranslationSession?, Never>) in
                if Task.isCancelled || activeToken != token {
                    continuation.resume(returning: nil)
                    return
                }
                waiters[waiterID] = continuation
                waiterTimeouts[waiterID] = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: Self.sessionTimeoutNanoseconds)
                    guard !Task.isCancelled else { return }
                    self?.resumeWaiter(waiterID, with: nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter(waiterID, with: nil) }
        }
    }

    private func resumeWaiter(_ id: UUID, with session: TranslationSession?) {
        waiterTimeouts.removeValue(forKey: id)?.cancel()
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: session)
    }

    private func endSession() {
        idleTask?.cancel()
        idleTask = nil
        activeToken = nil
        hostToken = nil
        session = nil
        activeSource = nil
        activeTarget = nil
        if configuration != nil { configuration = nil }
        for id in Array(waiters.keys) { resumeWaiter(id, with: nil) }
        for task in waiterTimeouts.values { task.cancel() }
        waiterTimeouts.removeAll()
    }

    private func scheduleIdleTeardown() {
        idleTask?.cancel()
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleTimeoutNanoseconds)
            guard !Task.isCancelled, let self, self.inFlight == 0 else { return }
            self.endSession()
        }
    }

    /// Only `.installed` pairs use on-device translation: a supported-but-not-downloaded pair would make the
    /// system show a download prompt during page translation, so it stays on the network backend.
    private func isInstalled(source: String?, target: String, sample: String) async -> Bool {
        let key = "\(source ?? "auto")|\(target)"
        if let cached = availabilityCache[key],
           Date().timeIntervalSince(cached.checkedAt) < Self.availabilityLifetime {
            return cached.installed
        }
        let availability = LanguageAvailability()
        let targetLanguage = Locale.Language(identifier: target)
        let status: LanguageAvailability.Status?
        if let source, !source.isEmpty {
            status = await availability.status(from: Locale.Language(identifier: source), to: targetLanguage)
        } else {
            status = try? await availability.status(for: String(sample.prefix(200)), to: targetLanguage)
        }
        let installed = status == .installed
        availabilityCache[key] = (installed, Date())
        return installed
    }
}

/// Hidden host for `AppleTranslationBridge`: `.translationTask` supplies the on-device session.
@available(iOS 18.0, *)
private struct AppleTranslationHostView: View {
    @ObservedObject private var bridge = AppleTranslationBridge.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .translationTask(bridge.configuration) { session in
                await bridge.host(session: session)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif

/// Zero-size host kept in `BrowserView` so iOS 18+ can use the on-device `TranslationSession`; a no-op on
/// older systems.
struct PageTranslationHostView: View {
    var body: some View {
        Group {
            #if canImport(Translation)
            if #available(iOS 18.0, *) {
                AppleTranslationHostView()
            }
            #endif
        }
    }
}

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
        return try mergeTranslatedBatch(original: batch, translated: translated, passthrough: passthrough)
    }
}

/// iOS 15–17 fallback backend: Google Translate `gtx` endpoint over `PrivacyNetwork.session`.
struct GoogleGTXPageTranslator: PageTranslator {
    /// U+241E (SYMBOL FOR RECORD SEPARATOR): unlike `§` it never appears in real page text (German / legal pages
    /// are full of `§`, which split the response into too many parts and failed the batch).
    private static let marker = "\u{241E}"
    private static let separator = "\n" + marker + "\n"

    func translate(
        batch: [(id: String, text: String)],
        from source: String?,
        to target: String
    ) async throws -> [(id: String, text: String)] {
        guard !batch.isEmpty else { return [] }
        let (translatable, passthrough) = partitionTranslatableBatch(batch)
        guard !translatable.isEmpty else { return batch }

        // A marker already in the text would split it: dropped (it carries no meaning on a page).
        let joined = translatable.map { $0.text.replacingOccurrences(of: Self.marker, with: " ") }
            .joined(separator: Self.separator)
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
        let split = combined.components(separatedBy: Self.marker).map {
            $0.trimmingCharacters(in: CharacterSet.newlines)
        }
        guard split.count == translatable.count else {
            throw PageTranslatorError.countMismatch(expected: translatable.count, actual: split.count)
        }
        let translated = zip(translatable, split).map { (id: $0.id, text: $1) }
        return try mergeTranslatedBatch(original: batch, translated: translated, passthrough: passthrough)
    }
}

/// Caps concurrent network translation requests. The page script posts every batch of a long page at once and each
/// becomes its own task; unthrottled, hundreds of requests queue inside URLSession, where the later ones hit their
/// 20 s timeout before they even start and one such failure aborts the whole page translation.
actor NetworkTranslationLimiter {
    static let shared = NetworkTranslationLimiter(limit: 3)

    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the slot straight to the next waiter (FIFO), or frees it.
    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            waiters.removeFirst().resume()
        }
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
        let limiter = NetworkTranslationLimiter.shared
        await limiter.acquire()
        do {
            // A batch from a page the user already left (session reset) gives its slot back without a request.
            try Task.checkCancellation()
            let result: [(id: String, text: String)]
            do {
                result = try await edge.translate(batch: batch, from: source, to: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                result = try await google.translate(batch: batch, from: source, to: target)
            }
            await limiter.release()
            return result
        } catch {
            await limiter.release()
            throw error
        }
    }
}

/// Shared Private Browsing AI gate: "Allow AI in Private Tabs" off (the default) blocks translation in Private tabs.
/// One place for the setting key and check, used by auto-translate, translation starts and the Top Bar actions.
enum AIPrivacyGate {
    static let disableAIInPrivateTabsKey = "ag_disableAIInPrivateTabs"

    static var isAIBlockedInPrivateTabs: Bool {
        UserDefaults.standard.object(forKey: disableAIInPrivateTabsKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: disableAIInPrivateTabsKey)
    }

    static func blocksAI(isPrivate: Bool, aiDisabledInPrivateTabs: Bool = isAIBlockedInPrivateTabs) -> Bool {
        isPrivate && aiDisabledInPrivateTabs
    }
}

/// The one receiver of translation messages, for every tab. A pop-up shares its opener's content controller, so a
/// handler per tab replaced the opener's (its translation then hung); messages go to the tab that owns the web view
/// they came from instead. Holds no tab.
@MainActor
final class PageTranslationMessageHandler: NSObject, WKScriptMessageHandler {
    static let shared = PageTranslationMessageHandler()
    /// Controllers that already have the handler. It's never taken off again: other tabs may share the controller.
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()

    func install(on controller: WKUserContentController) {
        guard !controllers.contains(controller) else { return }
        controllers.add(controller)
        // Adding a name twice raises an exception.
        controller.removeScriptMessageHandler(forName: PageTranslationBridge.handlerName, contentWorld: PageTranslationBridge.world)
        controller.add(self, contentWorld: PageTranslationBridge.world, name: PageTranslationBridge.handlerName)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == PageTranslationBridge.handlerName else { return }
        BrowserTabRegistry.tab(for: message.webView)?.handleTranslationScriptMessage(message.body)
    }
}

/// Isolated `WKContentWorld` DOM walker, `MutationObserver`, session cache, and `NLLanguageRecognizer` helper.
enum PageTranslationBridge {
    static let world = WKContentWorld.world(name: "PageTranslator")
    static let handlerName = "prisimPageTranslator"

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
      var MAX_PENDING_MUTATIONS = 400;
      var mutationOverflow = false;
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
          var visible = pendingQueue.length < 200 ? isInViewport(node) : false;
          pendingQueue.push({ id: id, text: entry.originalText, visible: visible });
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

      // Drops entries whose nodes left the document, so removed SPA content doesn't stay pinned in memory and
      // doesn't keep re-queuing dead text. Called before each mutation pass and re-scan.
      function pruneDisconnected() {
        entries.forEach(function (entry, id) {
          if (!entry || !entry.node || entry.node.isConnected === false) {
            entries.delete(id);
            queuedIds.delete(id);
          }
        });
        if (pendingQueue.length) {
          pendingQueue = pendingQueue.filter(function (item) { return entries.has(item.id); });
        }
      }

      function collectRoot(root) {
        if (!root) return;
        // A node queued by the mutation observer may be removed again before the debounce fires.
        if (root.isConnected === false) return;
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
          var sawRemoval = false;
          for (var i = 0; i < mutations.length; i++) {
            var m = mutations[i];
            if (m.type === "childList") {
              if (!mutationOverflow) {
                for (var j = 0; j < m.addedNodes.length; j++) {
                  if (pendingMutations.length >= MAX_PENDING_MUTATIONS) {
                    // Too many roots: drop them and re-scan the body once instead of holding every node.
                    mutationOverflow = true;
                    pendingMutations = [];
                    break;
                  }
                  pendingMutations.push(m.addedNodes[j]);
                }
              }
              if (m.removedNodes.length) sawRemoval = true;
            }
          }
          // A removal-only mutation still schedules a pass so disconnected entries are pruned.
          if (!pendingMutations.length && !sawRemoval && !mutationOverflow) return;
          // Throttle, not debounce: a page that mutates continuously (clocks, tickers, live feeds) must not
          // postpone the pass forever while `pendingMutations` keeps growing.
          if (mutationTimer) return;
          mutationTimer = setTimeout(function () {
            mutationTimer = null;
            var roots = pendingMutations.splice(0, pendingMutations.length);
            var fullScan = mutationOverflow;
            mutationOverflow = false;
            pruneDisconnected();
            if (fullScan) {
              collectRoot(document.body);
            } else {
              for (var k = 0; k < roots.length; k++) collectRoot(roots[k]);
            }
            if (pendingQueue.length && !flushScheduled) flushQueue();
          }, 250);
        });
        observer.observe(document.body, { childList: true, subtree: true });
      }

      function stopObserver() {
        clearTimeout(mutationTimer);
        mutationTimer = null;
        pendingMutations = [];
        mutationOverflow = false;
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
          pruneDisconnected();
          collectRoot(document.body);
          if (pendingQueue.length && !flushScheduled) flushQueue();
        },
        restore: function () {
          clearTimeout(settleTimer);
          settleTimer = null;
          stopObserver();
          activeSessionId = null;
          showingOriginal = true;
          entries.forEach(function (entry) {
            writeEntry(entry, entry.originalText);
          });
          // Release every node reference: a restored page keeps no translator state between sessions.
          entries.clear();
          queuedIds.clear();
          pendingQueue = [];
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
