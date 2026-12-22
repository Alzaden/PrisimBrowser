import Foundation
import WebKit

// MARK: - Clear Browsing Data by time range

/// Time ranges offered by Settings → Privacy → Clear Browsing Data.
enum BrowsingDataTimeRange: String, CaseIterable, Identifiable {
    case lastHour, today, allTime

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lastHour: return "Last Hour"
        case .today: return "Today"
        case .allTime: return "All Time"
        }
    }

    /// Start of the range; data modified at or after this date is removed.
    func cutoff(now: Date = Date()) -> Date {
        switch self {
        case .lastHour: return now.addingTimeInterval(-3_600)
        case .today: return Calendar.current.startOfDay(for: now)
        case .allTime: return .distantPast
        }
    }
}

@MainActor
enum BrowsingDataCleaner {
    /// Removes website data of every type (cookies, storage, caches, service workers...) modified since
    /// `cutoff`, plus the app's own URL cache, shared cookies, history entries and Privacy Report days from that period.
    /// Mayo chats, downloads and site settings are only removed by "All Time" (see `BrowserSettingsView`).
    /// Site icons cached in that period and tabs closed in it (Recently Closed, with their back/forward lists) too.
    static func clear(since cutoff: Date, historyManager: HistoryManager, tabManager: BrowserTabManager?) async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let store = WKWebsiteDataStore.default()
        await store.removeData(ofTypes: types, modifiedSince: cutoff)
        await GoogleDarkTheme.reseedAfterClear(store, isPrivate: false)
        if let privateStore = BrowserTab.existingSharedPrivateDataStore {
            await privateStore.removeData(ofTypes: types, modifiedSince: cutoff)
            await GoogleDarkTheme.reseedAfterClear(privateStore, isPrivate: true)
        }
        HTTPCookieStorage.shared.removeCookies(since: cutoff)
        URLCache.shared.removeCachedResponses(since: cutoff)
        historyManager.removeEntries(since: cutoff)
        // Start Page Privacy Report: its per-day tracker hosts were never cleared with the rest.
        PrivacyReportStore.shared.removeData(since: cutoff)
        tabManager?.clearRecentlyClosed(since: cutoff)
        if cutoff == .distantPast {
            FaviconStore.shared.removeAll()
        } else {
            FaviconStore.shared.removeAll(since: cutoff)
        }
    }
}

// MARK: - Forget This Site

/// "Forget This Site" (page menu): removes everything Prisim keeps about one site, its subdomains included:
/// WebKit website data records and cookies, history entries and every per-site setting.
@MainActor
enum SiteDataForgetter {
    /// Extra per-site stores to clear, called with the page's host. Features that keep their own per-site
    /// settings (e.g. Website Dark Mode) can append a closure here instead of editing this file.
    static var additionalCleanup: [@MainActor (String) -> Void] = []

    /// The registrable domain used to match data for `host` (`m.example.co.uk` → `example.co.uk`).
    static func site(of host: String) -> String {
        PopupBlocking.siteKey(host.lowercased())
    }

    /// True when a record/cookie domain belongs to `site` (the site itself or one of its subdomains).
    nonisolated static func domain(_ raw: String, belongsTo site: String) -> Bool {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        guard !name.isEmpty, !site.isEmpty else { return false }
        return name == site || name.hasSuffix("." + site)
    }

    /// Forgets the site the tab is showing, then sends the tab to the start page.
    static func forgetCurrentSite(of tab: BrowserTab, historyManager: HistoryManager?) async {
        guard let host = tab.currentPageHost?.lowercased(), !host.isEmpty else { return }
        // Leave the page first so it can't write anything back while its data is removed.
        tab.webView.stopLoading()
        if let start = URL(string: "https://www.google.com"), site(of: start.host ?? "") != site(of: host) {
            tab.navigate(to: start.absoluteString)
        } else {
            tab.navigate(to: "about:blank")
        }
        await forget(
            host: host,
            dataStore: tab.webView.configuration.websiteDataStore,
            historyManager: historyManager,
            siteSettingsManager: tab.siteSettingsManager,
            isPrivate: tab.isPrivate,
            tabManager: tab.tabManager
        )
        tab.resetBlockedResources()
    }

    static func forget(
        host: String,
        dataStore: WKWebsiteDataStore,
        historyManager: HistoryManager?,
        siteSettingsManager: SiteSettingsManager?,
        isPrivate: Bool = false,
        tabManager: BrowserTabManager? = nil
    ) async {
        let site = site(of: host)
        guard !site.isEmpty else { return }
        // Regular tabs: its icons (memory and disk cache) and Recently Closed entries. Private tabs never save
        // either, and leave regular browsing's data alone.
        if !isPrivate {
            FaviconStore.shared.removeIcons(belongingTo: site)
            tabManager?.clearRecentlyClosed(belongingTo: site)
        }

        // Website data records (local storage, IndexedDB, caches, service workers, cookies...).
        // A Private tab clears only its own non-persistent store: the default store is never touched.
        let stores: [WKWebsiteDataStore]
        if isPrivate {
            stores = [dataStore]
        } else {
            stores = dataStore === WKWebsiteDataStore.default() ? [dataStore] : [dataStore, WKWebsiteDataStore.default()]
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        for store in stores {
            let records = await store.dataRecords(ofTypes: types)
            let matching = records.filter { domain($0.displayName, belongsTo: site) }
            if !matching.isEmpty {
                await store.removeData(ofTypes: types, for: matching)
            }
            // Cookies set for the domain (records cover most, but cookie domains can differ from display names).
            let cookies = await store.httpCookieStore.allCookies()
            for cookie in cookies where domain(cookie.domain, belongsTo: site) {
                await store.httpCookieStore.deleteCookie(cookie)
            }
            // Its Google `PREF` cookie may be gone: the next Google load in this store checks and re-seeds `f6=400`.
            GoogleDarkTheme.clearCache(for: store)
        }
        if !isPrivate, let cookies = HTTPCookieStorage.shared.cookies {
            for cookie in cookies where domain(cookie.domain, belongsTo: site) {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }

        if !isPrivate {
            // History, and the "Forget in History" preference itself.
            historyManager?.removeEntries(forHost: host)
            historyManager?.setForgotten(false, host: host)
        }

        // Per-site settings: saved settings only for regular tabs; in-memory Private overrides always.
        if let siteSettingsManager {
            if !isPrivate {
                let keys = siteSettingsManager.siteConfigs.keys.filter { domain($0, belongsTo: site) }
                for key in keys {
                    siteSettingsManager.resetSite(key)
                }
            }
            let privateKeys = siteSettingsManager.privateSiteConfigs.keys.filter { domain($0, belongsTo: site) }
            for key in privateKeys {
                siteSettingsManager.resetSite(key, isPrivate: true)
            }
            siteSettingsManager.resetSite(host, isPrivate: true)
            siteSettingsManager.resetSite(site, isPrivate: true)
        }
        SiteContentBlocking.shared.removeSite(forHost: host, isPrivate: isPrivate)
        // Website Dark Mode per-site overrides (keyed by host without `www.`).
        let darkMode = WebsiteDarkMode.shared
        if isPrivate {
            for key in darkMode.privateOverrides.keys where domain(key, belongsTo: site) {
                darkMode.setMode(.default, forHost: key, isPrivate: true)
            }
        } else {
            for key in darkMode.siteOverrides.keys where domain(key, belongsTo: site) {
                darkMode.setMode(.default, forHost: key)
            }
        }

        if !isPrivate {
            for cleanup in additionalCleanup {
                cleanup(host)
            }
        }
    }
}

// MARK: - Close All Tabs & Clear Data

/// 1-tap "Close All Tabs & Clear Data" (Tab overview and Settings > Privacy): closes every regular and Private tab,
/// leaving one fresh start-page tab, then clears all website data, cookies, caches and history.
@MainActor
enum CloseAllTabsAndClearData {
    static let title = String(localized: "Close All Tabs & Clear Data?")
    static let confirmTitle = String(localized: "Close All & Clear")
    static let message = String(localized: "Closes every tab, including Private tabs, and removes all cookies, website data, caches and browsing history. Bookmarks, downloads and site settings are kept.")

    static func run(tabManager: BrowserTabManager, historyManager: HistoryManager) async {
        // Close first, so no page can write anything back while its data is removed.
        tabManager.closeAllTabs()
        await BrowsingDataCleaner.clear(since: .distantPast, historyManager: historyManager, tabManager: tabManager)
        DiagnosticsManager.shared.record("Closed all tabs and cleared browsing data", category: "Tabs")
    }
}
