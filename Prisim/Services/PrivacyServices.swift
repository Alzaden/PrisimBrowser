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

    /// In-memory copy for the session. May be empty while the user is editing a field.
    @Published private var values: [Key: String] = [:]

    private init() {
        var loaded: [Key: String] = [:]
        for key in Key.allCases {
            let stored = Self.loadMigrating(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            loaded[key] = stored.isEmpty ? key.defaultValue : stored
        }
        values = loaded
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
        values[key] ?? key.defaultValue
    }

    func set(_ newValue: String, for key: Key) {
        guard values[key] != newValue else { return }
        values[key] = newValue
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
