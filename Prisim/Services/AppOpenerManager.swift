import Foundation
import UIKit

/// What happens when a page links to something another app can open.
enum AppOpenPolicy: String, CaseIterable, Identifiable {
    case ask, allow, deny

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .allow: return "Allow"
        case .deny: return "Don't Allow"
        }
    }
}

/// App Links (Settings → Privacy → App Links): decides whether web links may open in an installed app (Universal
/// Links) and whether custom-scheme links (`mailto:`, `tel:`, `spotify:`, …) may leave the browser.
///
/// - Universal Links default to **Don't Allow**: links stay in the tab (the page menu's "Open in App" still works).
///   **Ask** keeps the page in the tab and offers an "Open in App" bar; **Allow** tries the app first and falls back
///   to the tab when no app claims the link.
/// - Deeplinks default to **Ask** (the existing confirmation); **Allow** opens them after a tap without asking;
///   **Don't Allow** drops them.
/// - "Always Allow" on a prompt remembers the site (Universal Links) or scheme (deeplinks); Reset Allowed Apps forgets them.
@MainActor
final class AppOpenerManager: ObservableObject {
    static let shared = AppOpenerManager()

    static let universalLinksPolicyKey = "ag_universalLinksPolicy"
    static let deeplinksPolicyKey = "ag_deeplinksPolicy"
    private static let allowedHostsKey = "ag_appOpenerAllowedHosts"
    private static let allowedSchemesKey = "ag_appOpenerAllowedSchemes"

    @Published var universalLinksPolicy: AppOpenPolicy {
        didSet { UserDefaults.standard.set(universalLinksPolicy.rawValue, forKey: Self.universalLinksPolicyKey) }
    }

    @Published var deeplinksPolicy: AppOpenPolicy {
        didSet { UserDefaults.standard.set(deeplinksPolicy.rawValue, forKey: Self.deeplinksPolicyKey) }
    }

    /// Sites (registrable domains) whose links may open their app without asking.
    @Published private(set) var allowedHosts: Set<String> {
        didSet { UserDefaults.standard.set(Array(allowedHosts).sorted(), forKey: Self.allowedHostsKey) }
    }

    /// URL schemes that may open their app without asking.
    @Published private(set) var allowedSchemes: Set<String> {
        didSet { UserDefaults.standard.set(Array(allowedSchemes).sorted(), forKey: Self.allowedSchemesKey) }
    }

    private init() {
        let defaults = UserDefaults.standard
        universalLinksPolicy = defaults.string(forKey: Self.universalLinksPolicyKey).flatMap(AppOpenPolicy.init) ?? .deny
        deeplinksPolicy = defaults.string(forKey: Self.deeplinksPolicyKey).flatMap(AppOpenPolicy.init) ?? .ask
        allowedHosts = Set(defaults.stringArray(forKey: Self.allowedHostsKey) ?? [])
        allowedSchemes = Set(defaults.stringArray(forKey: Self.allowedSchemesKey) ?? [])
    }

    var allowedCount: Int { allowedHosts.count + allowedSchemes.count }

    // MARK: Decisions

    /// The effective policy for a custom-scheme link (an allowed scheme always opens).
    func deeplinkPolicy(for url: URL) -> AppOpenPolicy {
        if let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) { return .allow }
        return deeplinksPolicy
    }

    /// The effective policy for a tapped web link (an allowed site always tries its app).
    func universalLinkPolicy(for url: URL) -> AppOpenPolicy {
        if let host = url.host, allowedHosts.contains(Self.siteKey(host)) { return .allow }
        return universalLinksPolicy
    }

    // MARK: Allow list

    /// "Always Allow" from a prompt: remembers the link's scheme (deeplinks) or site (Universal Links).
    func alwaysAllow(_ url: URL) {
        guard let scheme = url.scheme?.lowercased() else { return }
        if scheme == "http" || scheme == "https" {
            if let host = url.host { allowedHosts.insert(Self.siteKey(host)) }
        } else {
            allowedSchemes.insert(scheme)
        }
    }

    func removeAllowedHost(_ host: String) { allowedHosts.remove(host) }
    func removeAllowedScheme(_ scheme: String) { allowedSchemes.remove(scheme) }

    func resetAllowedApps() {
        allowedHosts = []
        allowedSchemes = []
    }

    private static func siteKey(_ host: String) -> String {
        PopupBlocking.siteKey(host)
    }

    // MARK: Opening

    /// Opens a web link in the app that claims it; `completion(false)` when no installed app does.
    static func openUniversalLink(_ url: URL, completion: @escaping @MainActor (Bool) -> Void) {
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            Task { @MainActor in completion(opened) }
        }
    }
}
