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

    /// Per-site choices made from Private tabs: memory only (never written to UserDefaults) and dropped when the
    /// last Private tab closes. They take precedence inside Private tabs.
    @Published private(set) var privateOverrides: [String: Bool] = [:]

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

    func mode(forHost host: String?, isPrivate: Bool = false) -> SiteMode {
        guard let site = Self.site(host) else { return .default }
        let forced = (isPrivate ? privateOverrides[site] : nil) ?? siteOverrides[site]
        guard let forced else { return .default }
        return forced ? .on : .off
    }

    func setMode(_ mode: SiteMode, forHost host: String?, isPrivate: Bool = false) {
        guard let site = Self.site(host) else { return }
        if isPrivate {
            var next = privateOverrides
            switch mode {
            case .default: next.removeValue(forKey: site)
            case .on: next[site] = true
            case .off: next[site] = false
            }
            guard next != privateOverrides else { return }
            privateOverrides = next
            changes.send()
            return
        }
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

    /// Page-menu toggle: forces the dark look on or off for this host only. Turning it on stores an explicit
    /// per-site override (persisted for regular tabs, memory-only for Private tabs), so the site stays on until
    /// it is toggled off again, without changing the global switch or other sites. Turning it off stores an
    /// explicit off while the global switch is on, and otherwise returns the site to the global default.
    func setEnabled(_ enabled: Bool, forHost host: String?, isPrivate: Bool = false) {
        if enabled {
            setMode(.on, forHost: host, isPrivate: isPrivate)
        } else {
            setMode(isGloballyEnabled ? .off : .default, forHost: host, isPrivate: isPrivate)
        }
    }

    /// Whether a page on this host gets the dark look.
    func applies(toHost host: String?, isPrivate: Bool = false) -> Bool {
        guard Self.isAvailable, let site = Self.site(host) else { return false }
        if isPrivate, let forced = privateOverrides[site] { return forced }
        return siteOverrides[site] ?? isGloballyEnabled
    }

    /// The last Private tab closed: its in-memory per-site choices go with it.
    func clearPrivateOverrides() {
        cachedScripts[true] = nil
        guard !privateOverrides.isEmpty else { return }
        privateOverrides.removeAll()
        changes.send()
    }

    /// Saved overrides plus Private-tab overrides (for Private tabs only).
    private func effectiveOverrides(isPrivate: Bool) -> [String: Bool] {
        guard isPrivate, !privateOverrides.isEmpty else { return siteOverrides }
        return siteOverrides.merging(privateOverrides) { _, privateValue in privateValue }
    }

    /// Call after the global switch changed (`BrowserFeatureHost` watches the `@AppStorage` value).
    func globalSettingChanged() {
        objectWillChange.send()
        changes.send()
    }

    // MARK: Injection

    /// Document-start script for the main frame: decides from the page's host (with the settings baked in) and only
    /// then evaluates the library. Nil when nothing would ever turn the dark look on, so pages pay nothing.
    func userScript(isPrivate: Bool = false) -> WKUserScript? {
        // Check the settings before touching the lazy library: most launches never use Dark Reader.
        let overrides = effectiveOverrides(isPrivate: isPrivate)
        guard isGloballyEnabled || overrides.values.contains(true) else {
            cachedScripts[isPrivate] = nil
            return nil
        }
        guard let library = Self.library else { return nil }
        let sites = (try? JSONSerialization.data(withJSONObject: overrides, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        // The library is large: build the script once per settings state, not once per tab.
        let cacheKey = "\(isGloballyEnabled)|\(sites)"
        if let cached = cachedScripts[isPrivate], cached.key == cacheKey { return cached.script }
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
        cachedScripts[isPrivate] = (cacheKey, script)
        return script
    }

    /// One slot per tab kind: with Private-only overrides the regular and Private scripts differ, and a single slot
    /// rebuilt the (large) library script on every alternating regular / Private controller.
    private var cachedScripts: [Bool: (key: String, script: WKUserScript)] = [:]

    /// Open background tabs whose loaded page still shows the previous choice. A live change runs Dark Reader only in
    /// the visible tab; these catch up when they're shown (`applyPendingLiveUpdate`).
    private var tabsNeedingLiveUpdate = Set<UUID>()

    /// Marks every tab in `ids` as needing the current choice applied once shown (replaces the previous set: every
    /// background tab is passed on each change).
    func markNeedsLiveUpdate(_ ids: [UUID]) {
        tabsNeedingLiveUpdate = Set(ids)
    }

    /// Applies the current choice to `tab` if a live change happened while it was in the background.
    func applyPendingLiveUpdate(to tab: BrowserTab, isPrivate: Bool = false) {
        guard tabsNeedingLiveUpdate.remove(tab.id) != nil else { return }
        applyLive(to: tab, isPrivate: isPrivate)
    }

    /// Applies the current choice to `tab`'s loaded page, then re-samples its background (side safe-area strips,
    /// status bar style), which Dark Reader has just changed.
    func applyLive(to tab: BrowserTab, isPrivate: Bool = false) {
        applyLive(to: tab.webView, isPrivate: isPrivate) { [weak tab] in
            tab?.refreshPageBackgroundColor()
            // Dark Reader restyles again once it has fetched cross-origin stylesheets.
            Task { @MainActor [weak tab] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                tab?.refreshPageBackgroundColor()
            }
        }
    }

    /// Applies the current choice to a loaded page without reloading it.
    func applyLive(to webView: WKWebView, isPrivate: Bool = false, completion: (@MainActor () -> Void)? = nil) {
        guard Self.isAvailable,
              let url = webView.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let script: String?
        if applies(toHost: url.host, isPrivate: isPrivate) {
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
    /// Weak per-store entry: Disappearing Tabs each get their own non-persistent store that is never passed to
    /// `clearCache`, so a strong `ObjectIdentifier` key leaked one entry per tab, and a new store allocated at a
    /// freed store's address inherited its "already seeded" domains (and skipped seeding the cookie).
    private final class SeededStore {
        weak var store: WKWebsiteDataStore?
        var domains: Set<String> = []
        init(_ store: WKWebsiteDataStore) { self.store = store }
    }

    private static var seededDomainsByStore: [ObjectIdentifier: SeededStore] = [:]

    static func clearCache(for store: WKWebsiteDataStore) {
        seededDomainsByStore.removeValue(forKey: ObjectIdentifier(store))
    }

    private static func isSeeded(_ domain: String, in store: WKWebsiteDataStore) -> Bool {
        guard let entry = seededDomainsByStore[ObjectIdentifier(store)], entry.store === store else { return false }
        return entry.domains.contains(domain)
    }

    private static func markSeeded(_ domain: String, in store: WKWebsiteDataStore) {
        let id = ObjectIdentifier(store)
        if let entry = seededDomainsByStore[id], entry.store === store {
            entry.domains.insert(domain)
            return
        }
        // New store: drop entries whose store is gone first.
        seededDomainsByStore = seededDomainsByStore.filter { $0.value.store != nil }
        let entry = SeededStore(store)
        entry.domains.insert(domain)
        seededDomainsByStore[id] = entry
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

    /// Google's dark-theme flag inside its `PREF` cookie (`f6=400`).
    static let darkThemeFlag = "f6=400"

    /// `PREF` cookies that apply to `domain` (`.google.com`, `google.com` or a subdomain host such as `www.google.com`).
    private static func prefCookies(_ cookies: [HTTPCookie], for domain: String) -> [HTTPCookie] {
        cookies.filter { cookie in
            guard cookie.name == "PREF" else { return false }
            let cd = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return cd == domain || cd.hasSuffix("." + domain)
        }
    }

    /// `existing` with its `f6` flag forced to `400` (Always Dark): other `PREF` fields are kept, a light `f6`
    /// value Google wrote earlier is replaced, and an empty value becomes just `f6=400`.
    private static func darkPrefValue(from existing: String) -> String {
        var fields = existing.split(separator: "&").map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("f6=") }
        fields.append(darkThemeFlag)
        return fields.joined(separator: "&")
    }

    private static func hasDarkFlag(_ cookie: HTTPCookie) -> Bool {
        cookie.value.split(separator: "&").contains { $0 == Substring(darkThemeFlag) }
    }

    /// The `PREF` cookies to write so every `PREF` Google can read for `domain` says `f6=400`:
    /// - each existing `PREF` without the flag (host-only `www.google.com`, `.google.com`, other paths) is rewritten in
    ///   place, keeping its domain, path, expiry, Secure / HttpOnly / SameSite and its other fields — a light host-only
    ///   cookie left beside a new `.google.com` one is sent first and wins, which kept Google white;
    /// - a domain-wide `.domain` / `path=/` cookie is added when none exists (brand-new or wiped store).
    /// Empty when the store is already fully dark.
    private static func darkCookies(replacing cookies: [HTTPCookie], for domain: String) -> [HTTPCookie] {
        let matching = prefCookies(cookies, for: domain)
        var result: [HTTPCookie] = []
        for cookie in matching where !hasDarkFlag(cookie) {
            var properties = cookie.properties ?? [:]
            properties[.value] = darkPrefValue(from: cookie.value)
            if let rewritten = HTTPCookie(properties: properties) { result.append(rewritten) }
        }
        let hasDomainWide = matching.contains { $0.domain.lowercased() == ".\(domain)" && $0.path == "/" }
        if !hasDomainWide {
            let base = matching.first { $0.domain.lowercased() == ".\(domain)" }?.value ?? matching.first?.value ?? ""
            let properties: [HTTPCookiePropertyKey: Any] = [
                .domain: ".\(domain)",
                .path: "/",
                .name: "PREF",
                .value: darkPrefValue(from: base),
                .expires: Date().addingTimeInterval(365 * 24 * 60 * 60),
                .secure: "TRUE"
            ]
            if let cookie = HTTPCookie(properties: properties) { result.append(cookie) }
        }
        return result
    }

    /// Commits `cookies` to `store` (each `setCookie` completion means WebKit's network process has it), marks
    /// `domain` seeded, then calls `completion` — never before every write landed.
    private static func write(_ cookies: [HTTPCookie], for domain: String, in store: WKWebsiteDataStore,
                              completion: @escaping @MainActor () -> Void) {
        guard !cookies.isEmpty else {
            markSeeded(domain, in: store)
            completion()
            return
        }
        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            store.httpCookieStore.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main) {
            Task { @MainActor in
                markSeeded(domain, in: store)
                completion()
            }
        }
    }

    /// Returns `true` if `webView.load` can proceed synchronously, or `false` if `completion` will run after checking/seeding `PREF`.
    /// Always Dark: whenever Prisim is dark (Private tabs always are), Google loads with `f6=400`, even on a brand-new
    /// or freshly cleared store — the first load per store reads its cookies, so a wiped store is seeded again.
    /// Also called from `decidePolicyFor navigationAction` so restored tabs, reloads, link taps and redirects to a
    /// (regional) Google host are covered, not only app-initiated loads. After the first check per store and domain
    /// it is a dictionary lookup.
    static func prepareIfNeeded(for url: URL, store: WKWebsiteDataStore, isPrivate: Bool, completion: @escaping @MainActor () -> Void) -> Bool {
        guard let domain = googleDomain(for: url),
              !isSeeded(domain, in: store),
              isEffectiveDarkMode(isPrivate: isPrivate) else {
            return true
        }
        store.httpCookieStore.getAllCookies { cookies in
            Task { @MainActor in
                write(darkCookies(replacing: cookies, for: domain), for: domain, in: store, completion: completion)
            }
        }
        return false
    }

    /// After Clear Browsing Data / Forget This Site wiped `store`: forgets what was seeded there and, when Prisim is
    /// dark, writes `PREF=f6=400` for `.google.com` right away so the very next Google load is dark too. Regional
    /// Google domains are seeded again lazily by `prepareIfNeeded` (the cache no longer lists them).
    static func reseedAfterClear(_ store: WKWebsiteDataStore, isPrivate: Bool) async {
        clearCache(for: store)
        guard isEffectiveDarkMode(isPrivate: isPrivate) else { return }
        let domain = "google.com"
        // A time-range clear can leave an older (possibly light) `PREF`: rewrite it, keeping its other fields.
        let cookies = darkCookies(replacing: await store.httpCookieStore.allCookies(), for: domain)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            write(cookies, for: domain, in: store) { continuation.resume() }
        }
    }
}
