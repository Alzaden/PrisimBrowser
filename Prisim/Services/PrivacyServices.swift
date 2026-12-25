import Foundation
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Keychain

/// Minimal generic-password Keychain wrapper. Items are only readable while the device is unlocked
/// and never leave this device (excluded from iCloud Keychain and encrypted backups).
enum KeychainHelper {
    private static let service = "com.alzaden.prisim.secrets"

    private static func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }

    static func string(forKey key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stores `value` (an empty string deletes the item). Returns false if the Keychain rejected the write.
    @discardableResult
    static func set(_ value: String, forKey key: String) -> Bool {
        guard !value.isEmpty else { return remove(key) }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(baseQuery(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(key)
            attributes.forEach { add[$0.key] = $0.value }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            print("[Keychain] Failed to store \(key): OSStatus \(status)")
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func remove(_ key: String) -> Bool {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// API keys and bridge token, backed by the Keychain (replaces the old plaintext `@AppStorage` keys).
/// Values that still live in UserDefaults are moved into the Keychain on first read and then deleted.
@MainActor
final class SecretStore: ObservableObject {
    static let shared = SecretStore()

    enum Key: String, CaseIterable {
        case deepseekAPIKey, openaiAPIKey, anthropicAPIKey, googleAPIKey, openrouterAPIKey, ollamaAPIKey, cloudBridgeToken

        /// Built-in fallback used when nothing (or an empty value) is stored.
        var defaultValue: String {
            switch self {
            case .deepseekAPIKey: return AgentDefaults.deepseekAPIKey
            case .cloudBridgeToken: return AgentDefaults.cloudBridgeToken
            case .openaiAPIKey, .anthropicAPIKey, .googleAPIKey, .openrouterAPIKey, .ollamaAPIKey: return ""
            }
        }
    }

    /// In-memory copy for the session, filled lazily: each key hits the Keychain (and migrates any legacy
    /// UserDefaults value) only on its first read, so launch no longer blocks main on 7 Keychain queries.
    /// May hold an empty string while the user is editing a field. Guarded by `lock`; not `@Published`, because
    /// a lazy fill happens inside view-body reads — writes call `objectWillChange.send()` explicitly instead.
    private var values: [Key: String] = [:]
    private let lock = NSLock()

    private init() {}

    /// Cached value, or the Keychain-backed value loaded (once) on first access.
    private func cachedValue(_ key: Key) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cached = values[key] { return cached }
        let stored = Self.loadMigrating(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolved = stored.isEmpty ? key.defaultValue : stored
        values[key] = resolved
        return resolved
    }

    /// Reads the Keychain item, migrating (and removing) any legacy plaintext UserDefaults value.
    private static func loadMigrating(_ key: Key) -> String? {
        let defaults = UserDefaults.standard
        let legacy = defaults.string(forKey: key.rawValue)
        if let stored = KeychainHelper.string(forKey: key.rawValue) {
            if legacy != nil { defaults.removeObject(forKey: key.rawValue) }
            return stored
        }
        guard let legacy else { return nil }
        let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || KeychainHelper.set(trimmed, forKey: key.rawValue) {
            // Only drop the plaintext copy once the Keychain holds it, so a failed write never loses a key.
            defaults.removeObject(forKey: key.rawValue)
        }
        return trimmed
    }

    func value(_ key: Key) -> String {
        cachedValue(key)
    }

    func set(_ newValue: String, for key: Key) {
        // Loading first also runs the one-time legacy migration, so a stale UserDefaults copy can't linger.
        guard cachedValue(key) != newValue else { return }
        objectWillChange.send()
        lock.lock()
        values[key] = newValue
        lock.unlock()
        // An empty (trimmed) value deletes the Keychain item; the next launch then falls back to `defaultValue`.
        KeychainHelper.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: key.rawValue)
    }

    func binding(_ key: Key) -> Binding<String> {
        // The store is an app-lifetime singleton, so capturing it strongly is fine.
        Binding(get: { self.value(key) }, set: { self.set($0, for: key) })
    }

    /// API key for a direct provider ("" for the bridges).
    func apiKey(for provider: AIProvider) -> String {
        switch provider {
        case .deepseek: return value(.deepseekAPIKey)
        case .openai: return value(.openaiAPIKey)
        case .anthropic: return value(.anthropicAPIKey)
        case .google: return value(.googleAPIKey)
        case .openrouter: return value(.openrouterAPIKey)
        case .ollama: return value(.ollamaAPIKey) // Optional; empty for keyless local servers.
        case .prisimFree, .appleOnDevice, .mac, .server: return ""
        }
    }

    static func key(for provider: AIProvider) -> Key? {
        switch provider {
        case .deepseek: return .deepseekAPIKey
        case .openai: return .openaiAPIKey
        case .anthropic: return .anthropicAPIKey
        case .google: return .googleAPIKey
        case .openrouter: return .openrouterAPIKey
        case .ollama: return .ollamaAPIKey
        case .prisimFree, .appleOnDevice, .mac, .server: return nil
        }
    }
}

// MARK: - Networking

enum PrivacyNetwork {
    /// Shared ephemeral session for AI providers, the bridge, translation and userscript downloads:
    /// no disk cache, no persistent cookies or credentials, nothing shared with `URLSession.shared`.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()
}

// MARK: - Pasteboard

enum SecurePasteboard {
    /// How long a privately copied item stays on the pasteboard.
    static let expiration: TimeInterval = 120

    /// Copies a link without syncing it to other devices via Universal Clipboard; it expires after two minutes.
    static func copyLink(_ string: String) {
        copy(string, expiring: true)
    }

    /// Copies text. Private-tab content is local-only and expires; otherwise it's a normal copy.
    static func copyText(_ string: String, isPrivate: Bool) {
        if isPrivate {
            copy(string, expiring: true)
        } else {
            UIPasteboard.general.string = string
        }
    }

    private static func copy(_ string: String, expiring: Bool) {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if expiring {
            options[.expirationDate] = Date().addingTimeInterval(expiration)
        }
        UIPasteboard.general.setItems([[UTType.plainText.identifier: string]], options: options)
    }
}

/// Whether the pasteboard holds text, cached for views: `UIPasteboard.hasStrings` is a synchronous call to the pasteboard
/// service, too slow to repeat on every redraw. Refreshed when the app becomes active (copied in another app) and when
/// the pasteboard changes in Prisim. Never reads the copied text, so it can't trigger the "Allow Paste" prompt.
@MainActor
final class PasteboardTextStatus: ObservableObject {
    static let shared = PasteboardTextStatus()

    @Published private(set) var hasStrings: Bool

    private init() {
        hasStrings = UIPasteboard.general.hasStrings
        // Lives as long as the app, so the observers are never removed.
        for name in [UIApplication.didBecomeActiveNotification, UIPasteboard.changedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in PasteboardTextStatus.shared.refresh() }
            }
        }
    }

    private func refresh() {
        let current = UIPasteboard.general.hasStrings
        if hasStrings != current { hasStrings = current }
    }
}

// MARK: - Open Copied Link

/// "Open Copied Link" offer: notices a newly copied web link (copied in Prisim or in another app) without ever reading
/// the pasteboard's contents, so iOS 16+ never shows its "Allow Paste" banner just because Prisim became active.
///
/// Only `changeCount`, `hasURLs`, `hasStrings` and `detectPatterns(for: [\\.probableWebURL])` are used to decide whether
/// to offer; none of them read the copied data. The link itself is read only in `takeURL()`, from the user's tap on Open.
/// Each pasteboard change (`changeCount`) is offered at most once, and the last seen count is kept across launches.
@MainActor
final class CopiedLinkOffer: ObservableObject {
    static let shared = CopiedLinkOffer()

    /// Changes on every new offer; nil while nothing is offered.
    @Published private(set) var offerID: Int?

    private static let lastSeenKey = "ag_copiedLinkLastChangeCount"
    private var lastSeenChangeCount: Int
    private var observers: [NSObjectProtocol] = []

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.lastSeenKey) != nil {
            lastSeenChangeCount = defaults.integer(forKey: Self.lastSeenKey)
        } else {
            // First run: whatever is already on the pasteboard isn't "newly copied".
            lastSeenChangeCount = UIPasteboard.general.changeCount
            defaults.set(lastSeenChangeCount, forKey: Self.lastSeenKey)
        }
    }

    /// Starts watching app activation (returning from another app) and pasteboard changes (copies inside Prisim).
    /// Idempotent; checks right away when the app is already active.
    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIPasteboard.changedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in CopiedLinkOffer.shared.check() }
            })
        }
        if UIApplication.shared.applicationState == .active { check() }
    }

    /// Offers the pasteboard once per change when it probably holds a web link. Never reads the copied data.
    func check() {
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastSeenChangeCount else { return }
        lastSeenChangeCount = count
        UserDefaults.standard.set(count, forKey: Self.lastSeenKey)
        if pasteboard.hasURLs {
            offer(count)
        } else if pasteboard.hasStrings {
            // Pattern detection (iOS 15 key-path API) reports only whether a web URL is likely present: no paste prompt.
            let webURL: PartialKeyPath<UIPasteboard.DetectedValues> = \.probableWebURL
            pasteboard.detectPatterns(for: [webURL]) { result in
                let hasWebURL: Bool
                if case .success(let patterns) = result, patterns.contains(webURL) {
                    hasWebURL = true
                } else {
                    hasWebURL = false
                }
                Task { @MainActor in
                    // Ignore a result that arrives after the pasteboard changed again.
                    guard UIPasteboard.general.changeCount == count else { return }
                    if hasWebURL {
                        CopiedLinkOffer.shared.offer(count)
                    } else if CopiedLinkOffer.shared.offerID != nil {
                        // The user copied something that isn't a URL: clear the previous offer.
                        CopiedLinkOffer.shared.dismiss()
                    }
                }
            }
        } else if offerID != nil {
            dismiss()
        }
    }

    func dismiss() {
        offerID = nil
    }

    /// Reads the copied link (call only from the user's tap on Open) and clears the offer. Returns nil unless the
    /// pasteboard holds an http(s) link with a host.
    func takeURL() -> URL? {
        dismiss()
        let pasteboard = UIPasteboard.general
        if let url = pasteboard.url, let valid = Self.webURL(url) { return valid }
        guard let string = pasteboard.string else { return nil }
        return Self.webURL(from: string)
    }

    private func offer(_ changeCount: Int) {
        withAnimation(.easeInOut(duration: 0.2)) { offerID = changeCount }
    }

    /// The copied text as a web link: the whole (trimmed) text, `example.com` style text, or the first link in it.
    nonisolated static func webURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 8192 else { return nil }
        if !trimmed.contains(where: \.isWhitespace) {
            if let url = URL(string: trimmed), url.scheme != nil { return webURL(url) }
            if trimmed.contains("."), let url = URL(string: "https://" + trimmed) { return webURL(url) }
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for match in detector.matches(in: trimmed, options: [], range: range) {
            if let url = match.url, let valid = webURL(url) { return valid }
        }
        return nil
    }

    /// `url` if it's an http(s) link with a host (scheme lowercased), else nil.
    nonisolated static func webURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = scheme
        return components.url
    }
}

// MARK: - Navigation privacy (tracking parameters, De-AMP & HTTPS-Only)

enum NavigationPrivacy {
    static let httpsOnlyKey = "ag_httpsOnly"

    static var isHTTPSOnlyEnabled: Bool {
        UserDefaults.standard.bool(forKey: httpsOnlyKey)
    }

    /// Query parameters removed from every top-level navigation before the request is sent.
    static let trackingParameters: Set<String> = [
        "gclid", "fbclid", "mc_cid", "mc_eid",
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "igshid", "si",
        // Brave's QueryStringFilter set: ad-click IDs, email-marketing and referral tokens.
        "yclid", "msclkid", "ttclid", "twclid", "wickedid", "oly_enc_id", "oly_anon_id",
        "_hsenc", "_hsmi", "mkt_tok", "vero_id", "vero_conv", "igsh", "ref_src", "ref_url",
        "spm", "scm", "dclid", "gbraid", "wbraid", "s_cid", "mc_tc", "_openstat", "rb_clickid"
    ]

    /// Returns `url` without known tracking parameters, or nil if there was nothing to strip.
    static func strippingTrackingParameters(from url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.percentEncodedQueryItems, !items.isEmpty else { return nil }
        // The percent-encoded items, so the kept ones go back byte for byte: re-encoding decoded `queryItems` turns
        // `%2B` into `+` (a space to the server: a search for "C++" became "C  ") and can alter `%26` / `%3D` too.
        let kept = items.filter { item in
            !trackingParameters.contains((item.name.removingPercentEncoding ?? item.name).lowercased())
        }
        guard kept.count != items.count else { return nil }
        components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return components.url
    }

    /// De-AMP: the publisher's own page behind a Google AMP viewer or AMP cache URL, or nil for any other URL.
    /// `https://www.google.<tld>/amp/s/<target>` and `https://<any>.cdn.ampproject.org/c/s/<target>` → `https://<target>`.
    static func deAMPed(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.percentEncodedPath
        let prefix: String
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if bareHost.hasPrefix("google."), !bareHost.dropFirst("google.".count).isEmpty, path.hasPrefix("/amp/s/") {
            prefix = "/amp/s/"
        } else if host == "cdn.ampproject.org" || host.hasSuffix(".cdn.ampproject.org"), path.hasPrefix("/c/s/") {
            prefix = "/c/s/"
        } else {
            return nil
        }
        var target = "https://" + path.dropFirst(prefix.count)
        if let query = components.percentEncodedQuery, !query.isEmpty { target += "?" + query }
        if let fragment = components.percentEncodedFragment, !fragment.isEmpty { target += "#" + fragment }
        guard let result = URL(string: target), let targetHost = result.host, targetHost.contains("."),
              targetHost.lowercased() != host else { return nil }
        return result
    }

    /// `https://` version of a plain-HTTP URL, or nil if it isn't plain HTTP.
    static func httpsUpgrade(of url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url
    }
}
