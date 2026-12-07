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
    /// Off for a fresh install: sites keep their own look. Google gets its native dark theme instead
    /// (see `GoogleDarkTheme`).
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
        guard let library = Self.library,
              isGloballyEnabled || siteOverrides.values.contains(true) else { return nil }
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
        applyLive(to: tab.webView)
    }

    /// Applies the current choice to a loaded page without reloading it.
    func applyLive(to webView: WKWebView) {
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
        webView.evaluateJavaScript(script, in: nil, in: Self.world, completionHandler: nil)
    }
}

/// Google's own (native) dark theme, without Dark Reader. Google keeps the theme choice in its `PREF` cookie
/// (`f6=400` = dark), so before the app loads a Google page the tab's cookie store gets that flag, unless the
/// user already made a choice on Google (any `PREF` cookie with an `f6=` value is left alone).
@MainActor
enum GoogleDarkTheme {
    static let cookieName = "PREF"
    static let darkFlag = "f6=400"

    /// Registrable Google site of the URL (`google.com`, `google.co.uk`, `google.de`), or nil for other sites.
    static func googleSite(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let site = PopupBlocking.siteKey(host)
        return site.split(separator: ".").first == "google" ? site : nil
    }

    /// Writes `PREF=f6=400` for the URL's Google site into `dataStore` if no theme choice is stored yet.
    /// Other values already in an existing `PREF` cookie are kept. No-op for non-Google URLs.
    static func ensureDarkTheme(for url: URL, in dataStore: WKWebsiteDataStore) async {
        guard let site = googleSite(for: url) else { return }
        let store = dataStore.httpCookieStore
        let prefs = await store.allCookies().filter {
            $0.name == cookieName && $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == site
        }
        let hasThemeChoice = prefs.contains { cookie in
            cookie.value.split(separator: "&").contains { $0.hasPrefix("f6=") }
        }
        guard !hasThemeChoice else { return }
        let existing = prefs.first?.value ?? ""
        let value = existing.isEmpty ? darkFlag : existing + "&" + darkFlag
        guard let cookie = HTTPCookie(properties: [
            .name: cookieName,
            .value: value,
            .domain: "." + site,
            .path: "/",
            .expires: Date().addingTimeInterval(365 * 86_400)
        ]) else { return }
        await store.setCookie(cookie)
    }
}
