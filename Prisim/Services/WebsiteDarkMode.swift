import Combine
import Foundation
import WebKit

/// Dark mode for websites, built on Dark Reader's dynamic theme engine (MIT, https://github.com/darkreader/darkreader),
/// bundled as `darkreader.js` (ported from Z-Browser's `WebsiteDarkMode`). Without the bundled file every call here is
/// a no-op.
///
/// One global switch (`ag_websiteDarkMode`, Settings → Customization) plus a per-site override (Default / On / Off)
/// from the page menu or Site Settings. The library runs in its own content world, so page scripts can't see or
/// break it, and only on pages that get the dark look.
@MainActor
final class WebsiteDarkMode: ObservableObject {
    static let shared = WebsiteDarkMode()

    /// Global switch, also bound with `@AppStorage` in Settings.
    nonisolated static let globalKey = "ag_websiteDarkMode"
    /// Off for a fresh install: sites (Google included) keep their own look. No theme cookie is injected.
    nonisolated static let defaultEnabled = false
    private static let overridesKey = "ag_websiteDarkModeSites"

    /// Its own world: the page can't tamper with Dark Reader or read its state.
    static let world = WKContentWorld.world(name: "PrisimDarkMode")

    /// Per-site choice.
    enum SiteMode: String, CaseIterable, Identifiable {
        case `default`, on, off

        var id: String { rawValue }

        var title: String {
            switch self {
            case .default: return "Default"
            case .on: return "On"
            case .off: return "Off"
            }
        }
    }

    /// Normalised site (`www.` dropped) → forced on (`true`) / off (`false`).
    @Published private(set) var siteOverrides: [String: Bool]

    /// Fires after any change (global switch or a site), so open tabs can be updated live.
    let changes = PassthroughSubject<Void, Never>()

    private init() {
        let raw = UserDefaults.standard.dictionary(forKey: Self.overridesKey) as? [String: Bool]
        siteOverrides = raw ?? [:]
    }

    // MARK: Library

    /// The bundled library, or nil when the build doesn't include it. Read once, lazily.
    nonisolated static let library: String? = Bundle.main
        .url(forResource: "darkreader", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// Whether the build has the library, without reading it (the page menu asks while it draws).
    nonisolated static let isAvailable: Bool = Bundle.main.url(forResource: "darkreader", withExtension: "js") != nil

    /// Turns Dark Reader on; the fetch method lets it read cross-origin stylesheets with the page's own origin.
    private nonisolated static let bootstrap = """
    (function () {
      if (!window.DarkReader) { return; }
      try { DarkReader.setFetchMethod(window.fetch.bind(window)); } catch (e) {}
      try { DarkReader.enable({ brightness: 100, contrast: 90, sepia: 10 }); } catch (e) {}
    })();
    """

    /// Library (once per document) + enable, for applying live to a loaded page.
    private nonisolated static let liveEnableScript: String? =
        library.map { "if (!window.DarkReader) {\n" + $0 + "\n}\n" + bootstrap + "\ntrue;" }

    static let disableScript = "if (window.DarkReader) { try { DarkReader.disable(); } catch (e) {} }\ntrue;"

    // MARK: Settings

    var isGloballyEnabled: Bool {
        (UserDefaults.standard.object(forKey: Self.globalKey) as? Bool) ?? Self.defaultEnabled
    }

    /// `www.example.com` and `example.com` are one site.
    static func site(_ host: String?) -> String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func mode(forHost host: String?) -> SiteMode {
        guard let site = Self.site(host), let forced = siteOverrides[site] else { return .default }
        return forced ? .on : .off
    }

    func setMode(_ mode: SiteMode, forHost host: String?) {
        guard let site = Self.site(host) else { return }
        var next = siteOverrides
        switch mode {
        case .default: next.removeValue(forKey: site)
        case .on: next[site] = true
        case .off: next[site] = false
        }
        guard next != siteOverrides else { return }
        siteOverrides = next
        UserDefaults.standard.set(next, forKey: Self.overridesKey)
        changes.send()
    }

    /// Page-menu toggle: turns the dark look on or off for this site, dropping the override when it matches the
    /// global switch.
    func setEnabled(_ enabled: Bool, forHost host: String?) {
        setMode(enabled == isGloballyEnabled ? .default : (enabled ? .on : .off), forHost: host)
    }

    /// Whether a page on this host gets the dark look.
    func applies(toHost host: String?) -> Bool {
        guard Self.isAvailable, let site = Self.site(host) else { return false }
        return siteOverrides[site] ?? isGloballyEnabled
    }

    /// Call after the global switch changed (`BrowserFeatureHost` watches the `@AppStorage` value).
    func globalSettingChanged() {
        objectWillChange.send()
        changes.send()
    }

    // MARK: Injection

    /// Document-start script for the main frame: decides from the page's host (with the settings baked in) and only
    /// then evaluates the library. Nil when nothing would ever turn the dark look on, so pages pay nothing.
    func userScript() -> WKUserScript? {
        // Check the settings before touching the lazy library: most launches never use Dark Reader.
        guard isGloballyEnabled || siteOverrides.values.contains(true) else {
            cachedScript = nil
            cachedScriptKey = nil
            return nil
        }
        guard let library = Self.library else { return nil }
        let sites = (try? JSONSerialization.data(withJSONObject: siteOverrides, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        // The library is large: build the script once per settings state, not once per tab.
        let cacheKey = "\(isGloballyEnabled)|\(sites)"
        if let cachedScript, cachedScriptKey == cacheKey { return cachedScript }
        let source = """
        (function () {
          var GLOBAL = \(isGloballyEnabled ? "true" : "false");
          var SITES = \(sites);
          var h = String(location.hostname || '').toLowerCase().replace(/^www\\./, '');
          if (!h) { return; }
          var on = Object.prototype.hasOwnProperty.call(SITES, h) ? !!SITES[h] : GLOBAL;
          if (!on) { return; }
          if (!window.DarkReader) {
        \(library)
          }
        \(Self.bootstrap)
        })();
        """
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world)
        cachedScript = script
        cachedScriptKey = cacheKey
        return script
    }

    private var cachedScript: WKUserScript?
    private var cachedScriptKey: String?

    /// Open background tabs whose loaded page still shows the previous choice. A live change runs Dark Reader only in
    /// the visible tab; these catch up when they're shown (`applyPendingLiveUpdate`).
    private var tabsNeedingLiveUpdate = Set<UUID>()

    /// Marks every tab in `ids` as needing the current choice applied once shown (replaces the previous set: every
    /// background tab is passed on each change).
    func markNeedsLiveUpdate(_ ids: [UUID]) {
        tabsNeedingLiveUpdate = Set(ids)
    }

    /// Applies the current choice to `tab` if a live change happened while it was in the background.
    func applyPendingLiveUpdate(to tab: BrowserTab) {
        guard tabsNeedingLiveUpdate.remove(tab.id) != nil else { return }
        applyLive(to: tab)
    }

    /// Applies the current choice to `tab`'s loaded page, then re-samples its background (side safe-area strips,
    /// status bar style), which Dark Reader has just changed.
    func applyLive(to tab: BrowserTab) {
        applyLive(to: tab.webView) { [weak tab] in
            tab?.refreshPageBackgroundColor()
            // Dark Reader restyles again once it has fetched cross-origin stylesheets.
            Task { @MainActor [weak tab] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                tab?.refreshPageBackgroundColor()
            }
        }
    }

    /// Applies the current choice to a loaded page without reloading it.
    func applyLive(to webView: WKWebView, completion: (@MainActor () -> Void)? = nil) {
        guard Self.isAvailable,
              let url = webView.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let script: String?
        if applies(toHost: url.host) {
            script = Self.liveEnableScript
        } else {
            script = Self.disableScript
        }
        guard let script else { return }
        webView.evaluateJavaScript(script, in: nil, in: Self.world) { _ in
            Task { @MainActor in completion?() }
        }
    }
}

/// Seeds Google's native dark-theme `PREF=f6=400` cookie before app-initiated Google loads when Prisim is in dark mode.
@MainActor
enum GoogleDarkTheme {
    private static var seededDomainsByStore: [ObjectIdentifier: Set<String>] = [:]

    static func clearCache(for store: WKWebsiteDataStore) {
        seededDomainsByStore.removeValue(forKey: ObjectIdentifier(store))
    }

    static func isEffectiveDarkMode(isPrivate: Bool) -> Bool {
        if isPrivate { return true }
        #if canImport(UIKit)
        let raw = UserDefaults.standard.string(forKey: AppDefaults.appearanceKey)
        let appearance = raw.flatMap(AppAppearance.init(rawValue:)) ?? AppDefaults.appearance
        switch appearance {
        case .dark:
            return true
        case .light:
            return false
        case .system:
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                return window.traitCollection.userInterfaceStyle == .dark
            }
            return UIScreen.main.traitCollection.userInterfaceStyle == .dark
        }
        #else
        return isPrivate
        #endif
    }

    /// Extracts the registrable `google.<tld>` (or `google.<sld>.<tld>`) domain if `url` is a Google site.
    static func googleDomain(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased() else { return nil }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return nil }
        if labels[labels.count - 2] == "google" {
            return labels.suffix(2).joined(separator: ".")
        }
        if labels.count >= 3 && labels[labels.count - 3] == "google" {
            let sld = labels[labels.count - 2]
            if ["co", "com", "org", "ne", "ac", "net", "edu", "gov"].contains(sld) {
                return labels.suffix(3).joined(separator: ".")
            }
        }
        return nil
    }

    /// Returns `true` if `webView.load` can proceed synchronously, or `false` if `completion` will run after checking/seeding `PREF`.
    static func prepareIfNeeded(for url: URL, store: WKWebsiteDataStore, isPrivate: Bool, completion: @escaping @MainActor () -> Void) -> Bool {
        guard isEffectiveDarkMode(isPrivate: isPrivate),
              let domain = googleDomain(for: url) else {
            return true
        }
        let storeID = ObjectIdentifier(store)
        if seededDomainsByStore[storeID]?.contains(domain) == true {
            return true
        }
        let cookieStore = store.httpCookieStore
        cookieStore.getAllCookies { cookies in
            Task { @MainActor in
                let matching = cookies.filter { cookie in
                    guard cookie.name == "PREF" else { return false }
                    let cd = cookie.domain.lowercased()
                    return cd == domain || cd == ".\(domain)" || ".\(domain)".hasSuffix(cd.hasPrefix(".") ? cd : ".\(cd)")
                }
                if let existing = matching.first(where: { cookie in
                    cookie.value.split(separator: "&").contains { $0.hasPrefix("f6=") }
                }) {
                    _ = existing
                    seededDomainsByStore[storeID, default: []].insert(domain)
                    completion()
                    return
                }
                let existingValue = matching.first?.value ?? ""
                let newValue = existingValue.isEmpty ? "f6=400" : "\(existingValue)&f6=400"
                let properties: [HTTPCookiePropertyKey: Any] = [
                    .domain: ".\(domain)",
                    .path: "/",
                    .name: "PREF",
                    .value: newValue,
                    .expires: Date().addingTimeInterval(365 * 24 * 60 * 60),
                    .secure: "TRUE"
                ]
                if let cookie = HTTPCookie(properties: properties) {
                    cookieStore.setCookie(cookie) {
                        Task { @MainActor in
                            seededDomainsByStore[storeID, default: []].insert(domain)
                            completion()
                        }
                    }
                } else {
                    seededDomainsByStore[storeID, default: []].insert(domain)
                    completion()
                }
            }
        }
        return false
    }
}
