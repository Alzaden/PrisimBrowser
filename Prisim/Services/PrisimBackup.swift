import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Full Backup (Settings → Backup & Restore)

/// One portable JSON file with the user's setup (bookmarks / Favorites, regular Tab Groups, userscripts and
/// allowlisted preferences), so reinstalling or updating a sideloaded build never loses it.
///
/// Never included: Keychain items (AI API keys, bearer tokens, proxy credentials), Private or Disappearing tabs,
/// history, cookies / website data, downloads, Spark chats, diagnostics, and per-device or ephemeral state.
/// Every section is optional and decoded leniently, so partial or older backups still import.
struct PrisimBackup: Codable {
    static let currentFormatVersion = 1

    var formatVersion: Int
    var appVersion: String?
    var exportedAt: Date?
    var bookmarks: [Bookmark]?
    var tabGroups: [SavedTabGroup]?
    var userscripts: [Userscript]?
    var settings: Settings?

    struct Bookmark: Codable {
        var title: String
        var url: String
        var createdAt: Date?
    }

    struct SavedTabGroup: Codable {
        var name: String
        var tabs: [SavedTab]

        init(name: String, tabs: [SavedTab]) {
            self.name = name
            self.tabs = tabs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            tabs = (try? c.decodeIfPresent(LossyList<SavedTab>.self, forKey: .tabs))??.elements ?? []
        }
    }

    struct SavedTab: Codable {
        var url: String
        var title: String?
    }

    struct Userscript: Codable {
        var id: UUID?
        var name: String
        var matchPattern: String?
        var runAt: String?
        var code: String
        var sourceURL: String?
        var isEnabled: Bool?
    }

    /// Plain preference values by type (JSON alone can't tell a Bool from an Int).
    struct Settings: Codable {
        var bools: [String: Bool]?
        var integers: [String: Int]?
        var doubles: [String: Double]?
        var strings: [String: String]?

        var count: Int { (bools?.count ?? 0) + (integers?.count ?? 0) + (doubles?.count ?? 0) + (strings?.count ?? 0) }
    }

    init(formatVersion: Int, appVersion: String?, exportedAt: Date?, bookmarks: [Bookmark]?, tabGroups: [SavedTabGroup]?,
         userscripts: [Userscript]?, settings: Settings?) {
        self.formatVersion = formatVersion
        self.appVersion = appVersion
        self.exportedAt = exportedAt
        self.bookmarks = bookmarks
        self.tabGroups = tabGroups
        self.userscripts = userscripts
        self.settings = settings
    }

    /// Only `formatVersion` is required; a malformed section (or entry) is skipped instead of failing the import.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        appVersion = try? c.decodeIfPresent(String.self, forKey: .appVersion)
        exportedAt = try? c.decodeIfPresent(Date.self, forKey: .exportedAt)
        bookmarks = (try? c.decodeIfPresent(LossyList<Bookmark>.self, forKey: .bookmarks))??.elements
        tabGroups = (try? c.decodeIfPresent(LossyList<SavedTabGroup>.self, forKey: .tabGroups))??.elements
        userscripts = (try? c.decodeIfPresent(LossyList<Userscript>.self, forKey: .userscripts))??.elements
        settings = try? c.decodeIfPresent(Settings.self, forKey: .settings)
    }

    // MARK: Limits

    /// Largest backup file read into memory (userscripts may be up to `maxScriptBytes` each).
    static let maxFileBytes = 64 * 1024 * 1024
    static let maxScriptBytes = 5 * 1024 * 1024
    static let maxBookmarks = 10_000
    static let maxTabGroups = 200
    static let maxTabsPerGroup = 500
    static let maxUserscripts = 500
    static let maxSettingStringLength = 32_768
    static let maxURLLength = 8_192

    // MARK: Settings allowlist

    /// Non-secret preferences read straight from `UserDefaults` (`@AppStorage` / static readers), so a restore
    /// takes effect without a manager's in-memory copy writing the old value back.
    ///
    /// Deliberately left out: bookmarks / history / chats / privacy report data (own sections or never exported),
    /// diagnostics state and consent (`ag_diagnostics*`), clipboard counters, rule-list fingerprints and status,
    /// proxy relay connection settings (credentials live in the Keychain), App Lock switches (restoring them on a
    /// new device could lock the user out), and manager-owned lists (site settings, custom engines / models /
    /// blocklists, per-site exceptions, prompt macros, extension decisions).
    static let settingsAllowlist: Set<String> = [
        // Appearance & Liquid Glass
        "ag_appearance", "ag_liquidGlassEnabled", "ag_bottomBarEnabled", "ag_frostedGlassBlur", "ag_frostedGlassRim",
        "ag_frostedGlassTintHex", "ag_frostedGlassTintOpacity", "ag_websiteDarkMode", "ag_tabLayout",
        "ag_tabsStartFromBottom", "ag_toolbarActions", "ag_hideBarOnScroll", "ag_focusModeEnabled",
        // Start Page
        "ag_start_background", "ag_start_showFavorites", "ag_start_showFrequent", "ag_start_showPrivacy",
        "ag_startupBehavior",
        // Browsing
        "ag_searchEngine", "ag_privateSearchEngine", "ag_addressBarAutocorrect", "ag_autocompleteBookmarksHistory",
        "ag_autocompleteOpenTabs", "ag_autocompleteSearchSuggestions", "ag_autocompleteTopHits",
        "ag_showFullURLs", "ag_showUnicodeDomains", "ag_showKeyboardOnNewTab", "ag_openBookmarksInNewTab",
        "ag_openLinksInBackground", "ag_allowsLinkPreview", "ag_disableInputAutoZoom", "ag_pullToRefresh",
        "ag_shakeToUndoCloseTab", "ag_gestureEdgeSwipe", "ag_gesturePinchTabs", "ag_gestureToolbarSwipe",
        "ag_autoCloseTabsInterval", "ag_tabOrganize", "ag_splitViewEnabled", "ag_splitViewOutlineEnabled",
        "ag_backgroundPlayback", "ag_readingListUnreadOnly", "ag_cookieSortOrder", "ag_deeplinksPolicy",
        "ag_universalLinksPolicy", "ag_autoTranslatePages", "ag_translateTargetLanguage",
        "ag_dataSaverEnabled", "ag_dataSaverDisableJS", "ag_lowPowerModeEnabled",
        // Privacy & content blocking
        "ag_httpsOnly", "ag_ubolEnabled", "ag_ubolMode", "ag_blockAnnoyances", "ag_blockPopups", "ag_blockWebRTC",
        "ag_blockPingBeacons", "ag_blockThirdPartyFonts", "ag_strictMediaPrivacy", "ag_antiFingerprintingEnabled",
        "ag_maskScreenSize", "ag_maskTimezoneAndScreen", "ag_cookieBannerMode", "ag_autoconsentEnabled",
        "ag_customRulesEnabled", "ag_customBlocklistAutoUpdate", "ag_sponsorBlockEnabled",
        "ag_historyRetentionDays", "ag_allowExtensionsInPrivate",
        // Spark AI (switches and prompt only; API keys and tokens stay in the Keychain)
        "ag_aiEnabled", "ag_disableAIInPrivateTabs", "ag_browserUseEnabled", "ag_agentScreenshotWhenStuck",
        "ag_maxSteps", "ag_lastFiniteMaxSteps", "ag_systemPrompt", "ag_chatAutoClear", "ag_dontSaveChats",
    ]

    static func isAllowedSetting(_ key: String) -> Bool {
        settingsAllowlist.contains(key)
    }

    // MARK: Export

    static var appVersionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// Builds the backup from the live managers. Regular Tab Groups only (Private tabs never join a group, and
    /// Disappearing tabs are filtered out explicitly).
    @MainActor
    static func make(bookmarksManager: BookmarksManager, tabManager: BrowserTabManager,
                     userscriptManager: UserscriptManager, defaults: UserDefaults = .standard) -> PrisimBackup {
        userscriptManager.flushPendingSave()
        let bookmarks = bookmarksManager.bookmarks.compactMap { item -> Bookmark? in
            guard validatedWebURL(item.urlString) != nil else { return nil }
            return Bookmark(title: item.title, url: item.urlString, createdAt: item.createdAt)
        }
        let groups = tabManager.tabGroups.map { group -> SavedTabGroup in
            let tabs = tabManager.tabs(in: .group(group.id))
                .filter { !$0.isPrivate && !$0.isDisappearing }
                .compactMap { tab -> SavedTab? in
                    guard let url = tab.restorableURL, validatedWebURL(url.absoluteString) != nil else { return nil }
                    return SavedTab(url: url.absoluteString, title: tab.title)
                }
            return SavedTabGroup(name: group.name, tabs: tabs)
        }
        let scripts = userscriptManager.scripts.map {
            Userscript(id: $0.id, name: $0.name, matchPattern: $0.matchPattern, runAt: $0.runAt, code: $0.code,
                       sourceURL: $0.sourceURL, isEnabled: $0.isEnabled)
        }
        return PrisimBackup(
            formatVersion: currentFormatVersion,
            appVersion: appVersionString,
            exportedAt: Date(),
            bookmarks: bookmarks,
            tabGroups: groups,
            userscripts: scripts,
            settings: exportSettings(from: defaults)
        )
    }

    private static func exportSettings(from defaults: UserDefaults) -> Settings {
        var settings = Settings(bools: [:], integers: [:], doubles: [:], strings: [:])
        for key in settingsAllowlist {
            switch defaults.object(forKey: key) {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
                settings.bools?[key] = number.boolValue
            case let number as NSNumber where CFNumberIsFloatType(number):
                if number.doubleValue.isFinite { settings.doubles?[key] = number.doubleValue }
            case let number as NSNumber:
                settings.integers?[key] = number.intValue
            case let string as String where string.count <= maxSettingStringLength:
                settings.strings?[key] = string
            default:
                continue // Unset (default value) or an unexpected type: nothing to restore.
            }
        }
        return settings
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static var defaultFilename: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return "Prisim-Backup-\(formatter.string(from: Date()))"
    }

    // MARK: Import

    enum ImportError: LocalizedError {
        case unreadable, tooLarge, notABackup, unsupportedVersion(Int)

        var errorDescription: String? {
            switch self {
            case .unreadable: return "The file couldn't be read."
            case .tooLarge: return "The file is too large to be a Prisim backup."
            case .notABackup: return "This file isn't a Prisim backup."
            case .unsupportedVersion(let v):
                return "This backup uses format version \(v), which this version of Prisim can't read. Update Prisim and try again."
            }
        }
    }

    /// Reads and validates a backup file (call off the main thread). Handles security-scoped picker URLs.
    static func read(from url: URL) throws -> PrisimBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxFileBytes {
            throw ImportError.tooLarge
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw ImportError.unreadable }
        guard data.count <= maxFileBytes else { throw ImportError.tooLarge }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> PrisimBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(PrisimBackup.self, from: data) else { throw ImportError.notABackup }
        guard backup.formatVersion >= 1 else { throw ImportError.notABackup }
        guard backup.formatVersion <= currentFormatVersion else {
            throw ImportError.unsupportedVersion(backup.formatVersion)
        }
        return backup
    }

    struct ImportSummary {
        var bookmarks = 0
        var tabGroups = 0
        var userscripts = 0
        var settings = 0

        var message: String {
            func n(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
            return "Imported \(n(bookmarks, "bookmark")), \(n(tabGroups, "tab group")), \(n(userscripts, "userscript")), and \(n(settings, "setting"))."
        }
    }

    /// Merges the backup into the current setup: adds what's missing (bookmarks by address, Tab Groups by name and
    /// tab address, userscripts by ID / source / name + code) and applies allowlisted settings. Nothing is deleted.
    @MainActor
    func restore(bookmarksManager: BookmarksManager, tabManager: BrowserTabManager,
                 userscriptManager: UserscriptManager, defaults: UserDefaults = .standard) -> ImportSummary {
        var summary = ImportSummary()

        if let bookmarks {
            let entries = bookmarks.prefix(Self.maxBookmarks).compactMap { b -> (title: String, url: String, added: Date?)? in
                guard let url = Self.validatedWebURL(b.url) else { return nil }
                let title = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return (String((title.isEmpty ? (url.host ?? url.absoluteString) : title).prefix(500)),
                        url.absoluteString, b.createdAt)
            }
            summary.bookmarks = bookmarksManager.importBookmarks(entries)
        }

        if let tabGroups {
            for group in tabGroups.prefix(Self.maxTabGroups) {
                let pages = group.tabs.prefix(Self.maxTabsPerGroup).compactMap { tab -> (url: URL, title: String)? in
                    guard let url = Self.validatedWebURL(tab.url) else { return nil }
                    return (url, String((tab.title ?? "").prefix(500)))
                }
                let name = String(group.name.prefix(200))
                if tabManager.importTabGroup(named: name, pages: pages) > 0 { summary.tabGroups += 1 }
            }
        }

        if let userscripts {
            summary.userscripts = userscriptManager.importBackupScripts(Array(userscripts.prefix(Self.maxUserscripts)))
        }

        if let settings {
            summary.settings = Self.applySettings(settings, to: defaults)
        }
        return summary
    }

    private static func applySettings(_ settings: Settings, to defaults: UserDefaults) -> Int {
        var applied = 0
        for (key, value) in settings.bools ?? [:] where isAllowedSetting(key) {
            defaults.set(value, forKey: key); applied += 1
        }
        for (key, value) in settings.integers ?? [:] where isAllowedSetting(key) {
            defaults.set(value, forKey: key); applied += 1
        }
        for (key, value) in settings.doubles ?? [:] where isAllowedSetting(key) && value.isFinite {
            defaults.set(value, forKey: key); applied += 1
        }
        for (key, value) in settings.strings ?? [:] where isAllowedSetting(key) && value.count <= maxSettingStringLength {
            defaults.set(value, forKey: key); applied += 1
        }
        return applied
    }

    /// An http(s) address of reasonable length, or nil.
    static func validatedWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxURLLength,
              let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false
        else { return nil }
        return url
    }
}

// MARK: - Lenient arrays

/// Decodes the elements it can and skips malformed ones, so one bad entry doesn't fail a whole section.
struct LossyList<Element: Codable>: Codable {
    var elements: [Element]

    private struct Skip: Decodable {
        init(from decoder: Decoder) throws {}
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                out.append(element)
            } else if (try? container.decode(Skip.self)) == nil {
                break
            }
        }
        elements = out
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(elements)
    }
}

// MARK: - Userscripts

extension UserscriptManager {
    /// Adds the backup's userscripts that aren't installed yet (same ID, same source URL, or same name and code
    /// count as installed). Sizes, run-at values and source URLs are validated; returns how many were added.
    func importBackupScripts(_ incoming: [PrisimBackup.Userscript]) -> Int {
        var ids = Set(scripts.map(\.id))
        var sources = Set(scripts.compactMap { $0.sourceURL?.lowercased() })
        var signatures = Set(scripts.map { "\($0.name.lowercased())\u{0}\($0.code)" })
        var added: [UserscriptItem] = []
        for script in incoming {
            let code = script.code
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  code.utf8.count <= PrisimBackup.maxScriptBytes else { continue }
            let trimmedName = script.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = String((trimmedName.isEmpty ? "Custom Script" : trimmedName).prefix(200))
            let source = script.sourceURL.flatMap { PrisimBackup.validatedWebURL($0)?.absoluteString }
            let signature = "\(name.lowercased())\u{0}\(code)"
            if let id = script.id, ids.contains(id) { continue }
            if let source, sources.contains(source.lowercased()) { continue }
            guard signatures.insert(signature).inserted else { continue }

            let id = script.id ?? UUID()
            ids.insert(id)
            if let source { sources.insert(source.lowercased()) }
            let pattern = (script.matchPattern ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let runAt = script.runAt?.lowercased() == "document-start" ? "document-start" : "document-end"
            added.append(UserscriptItem(
                id: id,
                name: name,
                matchPattern: pattern.isEmpty || pattern.count > 4_096 ? "*://*/*" : pattern,
                runAt: runAt,
                code: code,
                sourceURL: source,
                isEnabled: script.isEnabled ?? true
            ))
        }
        if !added.isEmpty { scripts.append(contentsOf: added) }
        return added.count
    }
}

// MARK: - File document

/// The exported backup for `.fileExporter`.
struct PrisimBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
