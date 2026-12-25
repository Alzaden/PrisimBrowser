import Foundation
import LocalAuthentication
import UIKit
import WebKit

// MARK: - Bookmarks

struct BookmarkItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var urlString: String
    let createdAt: Date
}

@MainActor
final class BookmarksManager: ObservableObject {
    @Published var bookmarks: [BookmarkItem] = [] {
        didSet {
            version &+= 1
            if !isRestoring { save() }
        }
    }
    /// Bumped on every bookmark change, so views can cache derived summaries (Start Page Frequently Visited).
    private(set) var version = 0
    /// True while `load()` assigns what it just read: writing it straight back (JSON encode + UserDefaults write on
    /// the main thread during launch) is wasted work.
    private var isRestoring = false

    private static let storageKey = "ag_bookmarks_v1"
    private static let seededKey = "ag_bookmarks_seeded_v1"

    init() {
        load()
    }

    func isBookmarked(_ urlString: String) -> Bool {
        let norm = normalize(urlString)
        return bookmarks.contains { normalize($0.urlString) == norm }
    }

    func toggleBookmark(title: String, urlString: String) {
        let norm = normalize(urlString)
        if let idx = bookmarks.firstIndex(where: { normalize($0.urlString) == norm }) {
            bookmarks.remove(at: idx)
        } else {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            bookmarks.insert(
                BookmarkItem(
                    id: UUID(),
                    title: cleanTitle.isEmpty ? (URL(string: urlString)?.host ?? urlString) : cleanTitle,
                    urlString: urlString,
                    createdAt: Date()
                ),
                at: 0
            )
        }
    }

    /// Adds a bookmark unless the URL is already bookmarked; returns the (new or existing) item.
    @discardableResult
    func addBookmark(title: String, urlString: String) -> BookmarkItem {
        let norm = normalize(urlString)
        if let existing = bookmarks.first(where: { normalize($0.urlString) == norm }) { return existing }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = BookmarkItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? (URL(string: urlString)?.host ?? urlString) : cleanTitle,
            urlString: urlString,
            createdAt: Date()
        )
        bookmarks.insert(item, at: 0)
        return item
    }

    func delete(at offsets: IndexSet) {
        bookmarks.remove(atOffsets: offsets)
    }

    /// Edits a Favorite in place (Start Page → Edit Favorites). An empty title falls back to the URL's host.
    /// Returns false (and changes nothing) when `id` is gone or another Favorite already has that URL.
    @discardableResult
    func updateBookmark(id: UUID, title: String, urlString: String) -> Bool {
        guard let idx = bookmarks.firstIndex(where: { $0.id == id }) else { return false }
        let norm = normalize(urlString)
        guard !bookmarks.contains(where: { $0.id != id && normalize($0.urlString) == norm }) else { return false }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var item = bookmarks[idx]
        item.title = cleanTitle.isEmpty ? (URL(string: urlString)?.host ?? urlString) : cleanTitle
        item.urlString = urlString
        guard item != bookmarks[idx] else { return true }
        bookmarks[idx] = item
        return true
    }

    func removeBookmark(id: UUID) {
        bookmarks.removeAll { $0.id == id }
    }

    func move(from source: IndexSet, to destination: Int) {
        bookmarks.move(fromOffsets: source, toOffset: destination)
    }

    private func normalize(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func load() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([BookmarkItem].self, from: data) {
            isRestoring = true
            bookmarks = decoded
            isRestoring = false
        }
        if !defaults.bool(forKey: Self.seededKey) {
            defaults.set(true, forKey: Self.seededKey)
            if bookmarks.isEmpty {
                bookmarks = [
                    BookmarkItem(id: UUID(), title: "Google", urlString: "https://www.google.com", createdAt: Date()),
                    BookmarkItem(id: UUID(), title: "Wikipedia", urlString: "https://en.wikipedia.org", createdAt: Date()),
                    BookmarkItem(id: UUID(), title: "GitHub", urlString: "https://github.com", createdAt: Date()),
                    BookmarkItem(id: UUID(), title: "YouTube", urlString: "https://m.youtube.com", createdAt: Date())
                ]
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - History

struct HistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var urlString: String
    var visitedAt: Date
}

/// How long browsing history is kept (Settings → Privacy), persisted as `ag_historyRetentionDays`.
enum HistoryRetention: Int, CaseIterable, Identifiable {
    case forever = 0
    case oneDay = 1
    case sevenDays = 7
    case thirtyDays = 30

    static let storageKey = "ag_historyRetentionDays"

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .forever: return "Keep"
        case .oneDay: return "1 Day"
        case .sevenDays: return "7 Days"
        case .thirtyDays: return "30 Days"
        }
    }

    static var current: HistoryRetention {
        HistoryRetention(rawValue: UserDefaults.standard.integer(forKey: storageKey)) ?? .forever
    }
}

@MainActor
final class HistoryManager: ObservableObject {
    /// Every change is written to disk after a short quiet period (`saveDelay`), so a burst of visits / title
    /// updates while browsing costs one JSON encode + write instead of one per change. User deletions and the app
    /// going to the background (or terminating) write immediately.
    @Published var entries: [HistoryEntry] = [] {
        didSet {
            version &+= 1
            if !isRestoring { scheduleSave() }
        }
    }
    /// Bumped on every history change, so views can cache derived summaries (Start Page Frequently Visited).
    private(set) var version = 0
    /// True while `load()` assigns the saved history (re-saving it 2 s into launch would only rewrite the same data).
    private var isRestoring = false

    private static let saveDelay: UInt64 = 2_000_000_000 // 2 s
    private var pendingSave: Task<Void, Never>?
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// Sites whose visits leave the history once no tab shows them (Z-Browser's `HistoryAutoDelete`): when their
    /// last tab closes, when the app goes to the background, and at launch. A site covers its subdomains.
    @Published private(set) var forgetSites: Set<String> = [] {
        didSet {
            guard !isRestoring else { return }
            UserDefaults.standard.set(forgetSites.sorted(), forKey: Self.forgetSitesKey)
        }
    }

    private static let storageKey = "ag_history_v1"
    private static let forgetSitesKey = "ag_historyForgetSites"
    /// The oldest visits beyond this are dropped (stated in Settings → Privacy → History).
    static let maxEntries = 300

    init() {
        load()
        isRestoring = true
        forgetSites = Set(UserDefaults.standard.stringArray(forKey: Self.forgetSitesKey) ?? [])
        isRestoring = false
        // At launch no tab shows anything yet (an app ended from the app switcher is never told).
        cleanForgottenSites()
        pruneExpired()
        // Never lose a pending (debounced) save when the app leaves the foreground or is terminated.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingSave() }
            })
        }
    }

    // MARK: Persistence (debounced)

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.saveDelay)
            guard !Task.isCancelled else { return }
            guard let snapshot = self?.entries else { return }
            let data = await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(snapshot)
            }.value
            // A newer edit or a synchronous privacy/background flush supersedes this snapshot.
            guard !Task.isCancelled, let self else { return }
            guard let data else { self.saveNow(); return }
            self.pendingSave = nil
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    /// Writes any change still waiting on the debounce right away.
    func flushPendingSave() {
        guard pendingSave != nil else { return }
        saveNow()
    }

    private func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        save()
    }

    // MARK: Auto-delete

    /// Removes entries older than the retention period chosen in Settings → Privacy.
    func pruneExpired(now: Date = Date()) {
        let days = HistoryRetention.current.rawValue
        guard days > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        if entries.contains(where: { $0.visitedAt < cutoff }) {
            entries.removeAll { $0.visitedAt < cutoff }
        }
    }

    static func site(of host: String?) -> String? {
        guard let host, !host.isEmpty else { return nil }
        let key = PopupBlocking.siteKey(host)
        return key.hasPrefix("www.") ? String(key.dropFirst(4)) : key
    }

    func isForgotten(host: String?) -> Bool {
        guard let site = Self.site(of: host) else { return false }
        return forgetSites.contains(site)
    }

    func setForgotten(_ on: Bool, host: String?) {
        guard let site = Self.site(of: host) else { return }
        if on { forgetSites.insert(site) } else { forgetSites.remove(site) }
    }

    /// Removes the chosen sites from history, except those a page in `open` still shows.
    func cleanForgottenSites(keepingOpen open: [URL?] = []) {
        guard !forgetSites.isEmpty else { return }
        let stillOpen = Set(open.compactMap { Self.site(of: $0?.host) })
        let gone = forgetSites.subtracting(stillOpen)
        guard !gone.isEmpty else { return }
        let matches: (HistoryEntry) -> Bool = { entry in
            guard let site = Self.site(of: URL(string: entry.urlString)?.host) else { return false }
            return gone.contains(site)
        }
        if entries.contains(where: matches) {
            entries.removeAll(where: matches)
            flushPendingSave()
        }
    }

    /// Gives the latest visit to `urlString` the page's real title (it may arrive after the visit was recorded).
    /// Never adds a visit: a title change alone (a page updating its own title) isn't one.
    func updateTitle(_ title: String, urlString: String, isPrivate: Bool) {
        guard !isPrivate else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty,
              let index = entries.firstIndex(where: { $0.urlString == trimmed }),
              entries[index].title != cleanTitle else { return }
        entries[index].title = cleanTitle
    }

    func recordVisit(title: String, urlString: String, isPrivate: Bool) {
        guard !isPrivate else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "about:blank" else { return }
        // Offline Reading List / Downloads pages load from the app's own container: not a site visit, and the path
        // (which changes with every reinstall) means nothing in History.
        guard !trimmed.lowercased().hasPrefix("file:") else { return }
        pruneExpired()

        if let first = entries.first, first.urlString == trimmed {
            if !title.isEmpty && first.title != title {
                entries[0].title = title
                entries[0].visitedAt = Date()
            }
            return
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.insert(
            HistoryEntry(
                id: UUID(),
                title: cleanTitle.isEmpty ? (URL(string: trimmed)?.host ?? trimmed) : cleanTitle,
                urlString: trimmed,
                visitedAt: Date()
            ),
            at: 0
        )
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
    }

    // Deletions are privacy actions: they reach disk right away instead of waiting for the debounce.

    func delete(at offsets: IndexSet) {
        entries.remove(atOffsets: offsets)
        flushPendingSave()
    }

    func delete(ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        flushPendingSave()
    }

    func clearAll() {
        entries.removeAll()
        pendingSave?.cancel()
        pendingSave = nil
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    /// Removes visits made at or after `cutoff` (Clear Browsing Data → Last Hour / Today).
    func removeEntries(since cutoff: Date) {
        if entries.contains(where: { $0.visitedAt >= cutoff }) {
            entries.removeAll { $0.visitedAt >= cutoff }
            flushPendingSave()
        }
    }

    /// Removes every visit to the host's site, subdomains included (Forget This Site).
    func removeEntries(forHost host: String?) {
        guard let site = Self.site(of: host) else { return }
        let matches: (HistoryEntry) -> Bool = { entry in
            guard let entryHost = URL(string: entry.urlString)?.host?.lowercased() else { return false }
            return Self.site(of: entryHost) == site || entryHost == site || entryHost.hasSuffix("." + site)
        }
        if entries.contains(where: matches) {
            entries.removeAll(where: matches)
            flushPendingSave()
        }
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            isRestoring = true
            entries = decoded
            isRestoring = false
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Custom AI Prompt Macros

struct PromptMacro: Identifiable, Codable, Equatable {
    let id: UUID
    var label: String
    var prompt: String
}

@MainActor
final class PromptMacroManager: ObservableObject {
    @Published var macros: [PromptMacro] = [] {
        didSet { if !isRestoring { save() } }
    }
    /// True while `load()` assigns the saved macros (no need to write them straight back at launch).
    private var isRestoring = false

    private static let storageKey = "ag_prompt_macros_v1"
    private static let seededKey = "ag_prompt_macros_seeded_v1"

    init() {
        load()
    }

    func addMacro(label: String, prompt: String) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else { return }
        macros.append(PromptMacro(
            id: UUID(),
            label: cleanLabel.isEmpty ? String(cleanPrompt.prefix(24)) : cleanLabel,
            prompt: cleanPrompt
        ))
    }

    func delete(_ macro: PromptMacro) {
        macros.removeAll { $0.id == macro.id }
    }

    private func load() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([PromptMacro].self, from: data) {
            isRestoring = true
            macros = decoded
            isRestoring = false
        }
        if !defaults.bool(forKey: Self.seededKey) {
            defaults.set(true, forKey: Self.seededKey)
            if macros.isEmpty {
                macros = [
                    PromptMacro(id: UUID(), label: "Summarize this page", prompt: "Summarize this page"),
                    PromptMacro(id: UUID(), label: "Extract key points", prompt: "Extract key points"),
                    PromptMacro(id: UUID(), label: "Find sign in or search", prompt: "Find sign in or search"),
                    PromptMacro(id: UUID(), label: "Scroll down & read more", prompt: "Scroll down and read more")
                ]
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(macros) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Biometric Lock (Private Tabs & whole app)

@MainActor
final class BiometricAuthManager: ObservableObject {
    /// What an unlock opens.
    enum Scope {
        /// Private tabs only ("Lock Private Tabs").
        case privateTabs
        /// The whole app ("Lock Prisim"); also unlocks Private tabs so launch needs a single prompt.
        case app
    }

    @Published var isPrivateUnlocked: Bool = false
    /// Whole-app lock ("ag_lockApp"). Starts locked, so a fresh launch always asks first.
    @Published private(set) var isAppUnlocked: Bool = false
    /// Why the last unlock attempt failed (shown on the lock screen), nil after success.
    @Published var lastError: String?
    /// True while the system Face ID / passcode sheet is up (it makes the scene inactive, so callers use this
    /// to avoid re-prompting in a loop).
    @Published private(set) var isAuthenticating: Bool = false

    /// Face ID / Touch ID with passcode fallback. Fails closed: if the device can't authenticate
    /// (no passcode set, biometrics locked out, etc.) everything stays locked.
    func authenticate(reason: String = "Unlock Private Tabs", scope: Scope = .privateTabs) async -> Bool {
        guard !isAuthenticating else { return false }
        let context = LAContext()
        var error: NSError?
        let canBiometric = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        guard canBiometric || context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if scope == .app { isAppUnlocked = false }
            isPrivateUnlocked = false
            let setting = scope == .app ? "Lock Prisim" : "Lock Private Tabs"
            lastError = "Face ID and passcode are unavailable on this device. Set a device passcode, "
                + "or turn off \"\(setting)\" in Settings → Privacy."
            return false
        }
        isAuthenticating = true
        return await withCheckedContinuation { continuation in
            // `.deviceOwnerAuthentication` tries biometrics first and falls back to the device passcode.
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evalError in
                let code = (evalError as? LAError)?.code
                let cancelled = code == .userCancel || code == .appCancel || code == .systemCancel
                Task { @MainActor in
                    self.isAuthenticating = false
                    if scope == .app { self.isAppUnlocked = success }
                    self.isPrivateUnlocked = success
                    self.lastError = (success || cancelled) ? nil : "Authentication failed. Try again."
                    continuation.resume(returning: success)
                }
            }
        }
    }

    /// Re-arms the Private Browsing lock.
    func lock() {
        if isPrivateUnlocked { isPrivateUnlocked = false }
    }

    /// Re-arms the whole-app lock (and the Private Browsing lock with it).
    func lockApp() {
        if isAppUnlocked { isAppUnlocked = false }
        if isPrivateUnlocked { isPrivateUnlocked = false }
    }

    /// The user just turned "Lock Prisim" on from inside the unlocked app: don't lock them out mid-session.
    func markAppUnlocked() {
        if !isAppUnlocked { isAppUnlocked = true }
    }

    /// Both lock settings were turned off: drop any stale locked state and error so no lock screen can linger.
    /// Re-arming happens through `lock()` / `lockApp()` once a setting is back on.
    func clearLockState() {
        isAppUnlocked = true
        isPrivateUnlocked = true
        lastError = nil
    }
}

// MARK: - Per-Site Permissions & Settings

enum SitePermissionState: String, Codable, CaseIterable, Identifiable {
    case ask
    case allow
    case deny

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ask: return "Ask"
        case .allow: return "Allow"
        case .deny: return "Block"
        }
    }

    var wkDecision: WKPermissionDecision {
        switch self {
        case .ask: return .prompt
        case .allow: return .grant
        case .deny: return .deny
        }
    }
}

struct SitePermissionConfig: Codable, Equatable, Identifiable {
    var host: String
    var camera: SitePermissionState = .ask
    var microphone: SitePermissionState = .ask
    var popups: SitePermissionState = .allow
    var javascriptEnabled: Bool = true
    /// Location (geolocation pre-prompt). Optional so older saved settings still decode; nil means Ask.
    var location: SitePermissionState? = nil
    /// Anti-Anti-Adblock (experimental, Page Tools). Optional so older saved settings still decode; nil means off.
    var antiAdblock: Bool? = nil

    var id: String { host }
}

/// Manages per-site permissions (camera, microphone, pop-ups, JavaScript) and global defaults.
@MainActor
final class SiteSettingsManager: ObservableObject {
    @Published var siteConfigs: [String: SitePermissionConfig] = [:] {
        didSet { if !isRestoring { save() } }
    }
    @Published var defaultCamera: SitePermissionState = .ask {
        didSet { if !isRestoring { saveDefaults() } }
    }
    @Published var defaultMicrophone: SitePermissionState = .ask {
        didSet { if !isRestoring { saveDefaults() } }
    }
    @Published var defaultPopups: SitePermissionState = .allow {
        didSet { if !isRestoring { saveDefaults() } }
    }
    /// True while `load()` assigns the saved settings (they'd otherwise be encoded and written back at launch).
    private var isRestoring = false

    /// Site settings changed from Private tabs: kept in memory only (never written to UserDefaults)
    /// and dropped when the last Private tab closes. They take precedence inside Private tabs.
    @Published private(set) var privateSiteConfigs: [String: SitePermissionConfig] = [:]

    private static let storageKey = "ag_site_settings_v1"
    private static let defaultsKey = "ag_site_defaults_v1"

    init() {
        load()
    }

    static func normalizedHost(from urlString: String) -> String {
        guard let url = URL(string: urlString), let host = url.host?.lowercased(), !host.isEmpty else {
            return ""
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func normalize(_ rawHost: String) -> String {
        let lower = rawHost.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    func config(forHost rawHost: String, isPrivate: Bool = false) -> SitePermissionConfig {
        let host = Self.normalize(rawHost)
        if isPrivate, let ephemeral = privateSiteConfigs[host] {
            return ephemeral
        }
        if let existing = siteConfigs[host] {
            return existing
        }
        return SitePermissionConfig(
            host: host,
            camera: defaultCamera,
            microphone: defaultMicrophone,
            popups: defaultPopups,
            javascriptEnabled: true
        )
    }

    /// Saves a site's settings. Changes made from a Private tab stay in memory and are never persisted.
    func updateConfig(_ config: SitePermissionConfig, isPrivate: Bool = false) {
        let host = Self.normalize(config.host)
        guard !host.isEmpty else { return }
        var normalized = config
        normalized.host = host
        if isPrivate {
            privateSiteConfigs[host] = normalized
        } else {
            siteConfigs[host] = normalized
        }
    }

    func resetSite(_ host: String, isPrivate: Bool = false) {
        let normalized = Self.normalize(host)
        if isPrivate {
            privateSiteConfigs.removeValue(forKey: normalized)
        } else {
            siteConfigs.removeValue(forKey: normalized)
        }
    }

    /// Forgets every Private-tab override (called when Private Browsing ends).
    func clearPrivateConfigs() {
        privateSiteConfigs.removeAll()
    }

    /// Removes all saved per-site settings (Clear Data).
    func removeAllSites() {
        siteConfigs.removeAll()
        privateSiteConfigs.removeAll()
    }

    func decision(forHost rawHost: String, type: WKMediaCaptureType, isPrivate: Bool = false) -> WKPermissionDecision {
        let cfg = config(forHost: rawHost, isPrivate: isPrivate)
        switch type {
        case .camera:
            return cfg.camera.wkDecision
        case .microphone:
            return cfg.microphone.wkDecision
        case .cameraAndMicrophone:
            if cfg.camera == .deny || cfg.microphone == .deny {
                return .deny
            }
            if cfg.camera == .allow && cfg.microphone == .allow {
                return .grant
            }
            return .prompt
        @unknown default:
            return .prompt
        }
    }

    func allowsPopups(forHost rawHost: String, isPrivate: Bool = false) -> Bool {
        config(forHost: rawHost, isPrivate: isPrivate).popups != .deny
    }

    /// True when the site has its own saved settings (Website Settings), which take precedence over global modes
    /// such as Data Saver's Disable JavaScript.
    func hasExplicitConfig(forHost rawHost: String, isPrivate: Bool = false) -> Bool {
        let host = Self.normalize(rawHost)
        if isPrivate, privateSiteConfigs[host] != nil { return true }
        return siteConfigs[host] != nil
    }

    func isJavaScriptEnabled(forHost rawHost: String, isPrivate: Bool = false) -> Bool {
        config(forHost: rawHost, isPrivate: isPrivate).javascriptEnabled
    }

    /// Per-site Anti-Anti-Adblock (off unless switched on for this exact site, `www.` aside).
    func isAntiAdblockEnabled(forHost rawHost: String, isPrivate: Bool = false) -> Bool {
        config(forHost: rawHost, isPrivate: isPrivate).antiAdblock ?? false
    }

    /// From a Private tab the change stays in memory only (`updateConfig(_:isPrivate:)`).
    func setAntiAdblockEnabled(_ enabled: Bool, forHost rawHost: String, isPrivate: Bool = false) {
        var cfg = config(forHost: rawHost, isPrivate: isPrivate)
        cfg.antiAdblock = enabled ? true : nil
        updateConfig(cfg, isPrivate: isPrivate)
    }

    var sortedSites: [SitePermissionConfig] {
        siteConfigs.values.sorted { $0.host < $1.host }
    }

    private func load() {
        isRestoring = true
        defer { isRestoring = false }
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: SitePermissionConfig].self, from: data) {
            siteConfigs = decoded
        }
        if let defData = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String] {
            if let cam = defData["camera"], let state = SitePermissionState(rawValue: cam) {
                defaultCamera = state
            }
            if let mic = defData["microphone"], let state = SitePermissionState(rawValue: mic) {
                defaultMicrophone = state
            }
            if let pop = defData["popups"], let state = SitePermissionState(rawValue: pop) {
                defaultPopups = state
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(siteConfigs) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private func saveDefaults() {
        let dict: [String: String] = [
            "camera": defaultCamera.rawValue,
            "microphone": defaultMicrophone.rawValue,
            "popups": defaultPopups.rawValue
        ]
        UserDefaults.standard.set(dict, forKey: Self.defaultsKey)
    }
}
