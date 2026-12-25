import Foundation
import UIKit
import WebKit
import Compression

// MARK: - Model

/// An unpacked WebExtension installed under `Application Support/Prisim/Extensions/<id>/`.
struct InstalledWebExtension: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var version: String
    var summary: String?
    var isEnabled: Bool
    /// Folder name inside the extensions directory (the container path changes between installs, so it's relative).
    var folderName: String
    var installedAt: Date
    /// Extension Hub entry this was installed from (drives the Hub's "Installed" badge).
    var hubID: String?
    /// Permissions the Manifest Sanitizer removed because WebKit on iOS can't grant them (nil: never sanitized).
    var sanitizedPermissions: [String]?
    /// `side_panel.default_path`, stripped from the manifest; `chrome.sidePanel.open` shows it in a sheet.
    var sidePanelPath: String?
    /// `chrome_url_overrides.newtab`, stripped from the manifest (recorded for diagnostics).
    var newTabOverridePath: String?
}

/// A runtime permission request from an extension, handed to `WebExtensionManager.permissionPrompt`.
struct WebExtensionPermissionRequest {
    let extensionName: String
    /// Human-readable permissions / hosts / match patterns being requested.
    let items: [String]
}

extension Notification.Name {
    /// Posted (object: `WebExtensionManager`) whenever extensions are installed, enabled, disabled or removed.
    static let webExtensionsDidChange = Notification.Name("PrisimWebExtensionsDidChange")
}

// MARK: - Manager

/// Installs, persists and runs WebExtensions. Running requires iOS 18.4 (`WKWebExtensionController`); on older
/// systems the class still compiles and keeps its (empty) list, but nothing is loaded.
@MainActor
final class WebExtensionManager: ObservableObject {
    static let shared = WebExtensionManager()

    /// True when this OS can run WebExtensions (iOS 18.4+).
    static var isSupported: Bool {
        if #available(iOS 18.4, *) { return true }
        return false
    }

    @Published private(set) var extensions: [InstalledWebExtension] = []
    /// Last load error per extension id (shown in the Extensions settings list).
    @Published private(set) var loadErrors: [String: String] = [:]
    /// Permissions granted automatically or through prompts, most recent last.
    @Published private(set) var permissionLog: [String] = []

    /// Hook for runtime permission prompts (`chrome.permissions.request`, host access). When nil, a system alert is
    /// shown from the key window's top view controller. Call the completion with `true` to grant everything requested.
    var permissionPrompt: ((WebExtensionPermissionRequest, @escaping (Bool) -> Void) -> Void)?

    /// Type-erased `WebExtensionRuntime` (iOS 18.4+ only) so this class compiles on iOS 16.
    private var runtimeStorage: Any?

    /// Settings → Extensions → "Allow Extensions in Private Mode" (off by default).
    nonisolated static let allowPrivateKey = "ag_allowExtensionsInPrivate"

    /// Read by `BrowserTab` when it builds a Private tab's configuration.
    nonisolated static var allowsPrivateAccess: Bool {
        UserDefaults.standard.bool(forKey: allowPrivateKey)
    }

    /// Lets extensions reach Private tabs (`WKWebExtensionContext.hasAccessToPrivateData`). Private tabs opened
    /// after turning this on get the extension controller; already-open ones keep their configuration.
    @Published var allowInPrivate: Bool = WebExtensionManager.allowsPrivateAccess {
        didSet {
            guard allowInPrivate != oldValue else { return }
            UserDefaults.standard.set(allowInPrivate, forKey: Self.allowPrivateKey)
            if #available(iOS 18.4, *) { existingRuntime?.setPrivateAccess(allowInPrivate) }
            notifyChange()
        }
    }

    /// Prisim's bookmarks and history, for the Gap API bridge (`chrome.bookmarks` / `chrome.history`).
    /// Set by `BrowserView`, which owns them.
    weak var bookmarksManager: BookmarksManager?
    weak var historyManager: HistoryManager?

    nonisolated static var extensionsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Prisim/Extensions", isDirectory: true)
    }

    private nonisolated static var indexURL: URL {
        extensionsDirectory.appendingPathComponent("extensions.json", isDirectory: false)
    }

    private init() {
        guard #available(iOS 18.4, *) else {
            // WebExtensions can't run here, so nothing at launch needs the index (no tab gets a controller and
            // installs are refused). Read it off the launch path purely so the list stays informative; never
            // replaces a list that changed in the meantime.
            Task.detached(priority: .utility) {
                let loaded = Self.loadIndex()
                guard !loaded.isEmpty else { return }
                await MainActor.run {
                    let manager = WebExtensionManager.shared
                    if manager.extensions.isEmpty { manager.extensions = loaded }
                }
            }
            return
        }
        // iOS 18.4+: read synchronously, because the first tab's configuration (`hasEnabledExtensions` → shared
        // controller) is built right after this.
        extensions = Self.loadIndex()
        // The extension controller (and its web view configuration) is only built once an extension is switched on:
        // with none enabled, launch and every tab skip it entirely.
        if hasEnabledExtensions {
            _ = runtime
            Task { await self.loadEnabledExtensions() }
        }
    }

    /// True when at least one installed extension is switched on. New tabs skip attaching the extension controller
    /// (and its per-page work) when none is.
    var hasEnabledExtensions: Bool {
        extensions.contains(where: \.isEnabled)
    }

    func folderURL(for item: InstalledWebExtension) -> URL {
        Self.extensionsDirectory.appendingPathComponent(item.folderName, isDirectory: true)
    }

    // MARK: Runtime access

    /// The tab manager to announce once the runtime exists (it's created lazily, after the tab manager).
    private weak var attachedTabManager: BrowserTabManager?

    /// Created on first need (an enabled extension, an install, a Hub link): it owns a `WKWebExtensionController`.
    @available(iOS 18.4, *)
    private var runtime: WebExtensionRuntime {
        if let existing = existingRuntime { return existing }
        let created = WebExtensionRuntime(manager: self)
        runtimeStorage = created
        if let attachedTabManager { created.attach(attachedTabManager) }
        return created
    }

    /// The runtime if it was already created (never creates one).
    @available(iOS 18.4, *)
    private var existingRuntime: WebExtensionRuntime? { runtimeStorage as? WebExtensionRuntime }

    /// The single controller shared by every (non-private) tab's web view configuration.
    @available(iOS 18.4, *)
    var controller: WKWebExtensionController { runtime.controller }

    // MARK: Tab manager wiring

    /// Lets extensions see the browser's tabs (`tabs.query`, `tabs.create`, ...). Called by `BrowserTabManager`.
    func attach(tabManager: BrowserTabManager) {
        attachedTabManager = tabManager
        if #available(iOS 18.4, *) { existingRuntime?.attach(tabManager) }
    }

    /// Announces opened / closed tabs to the controller. Called by `BrowserTabManager` when `tabs` changes.
    func tabsDidChange(from old: [BrowserTab], to new: [BrowserTab]) {
        if #available(iOS 18.4, *) { existingRuntime?.tabsDidChange(from: old, to: new) }
    }

    /// Announces the newly active tab. Called by `BrowserTabManager` when the selection changes.
    func activeTabDidChange(from oldID: UUID?, to newID: UUID) {
        if #available(iOS 18.4, *) { existingRuntime?.activeTabDidChange(from: oldID, to: newID) }
    }

    // MARK: Install / toggle / delete

    /// Imports an extension from an unpacked folder or a `.zip` / `.xpi` / `.crx` archive (security-scoped URLs
    /// from the file importer are fine). The extension is enabled right away.
    ///
    /// Extensions on the Hub's discouraged list (Dark Reader) throw `.discouraged` unless `allowDiscouraged` is set.
    func importExtension(from sourceURL: URL, hubID: String? = nil, allowDiscouraged: Bool = false) async throws {
        guard #available(iOS 18.4, *) else { throw WebExtensionInstallError.unsupportedOS }
        let id = UUID().uuidString
        let destination = Self.extensionsDirectory.appendingPathComponent(id, isDirectory: true)
        let manifest = try await Task.detached(priority: .userInitiated) {
            try WebExtensionInstaller.install(from: sourceURL, to: destination)
        }.value

        if !allowDiscouraged,
           let entry = ExtensionHubCatalog.shared.discouragedEntry(matching: [manifest.name, manifest.geckoID]) {
            try? FileManager.default.removeItem(at: destination)
            throw WebExtensionInstallError.discouraged(name: entry.name, warning: entry.warning)
        }

        var item = InstalledWebExtension(
            id: id,
            name: manifest.name ?? sourceURL.deletingPathExtension().lastPathComponent,
            version: manifest.version ?? "",
            summary: manifest.summary,
            isEnabled: true,
            folderName: id,
            installedAt: Date(),
            hubID: hubID,
            sanitizedPermissions: manifest.sanitizer.removedPermissions,
            sidePanelPath: manifest.sanitizer.sidePanelPath,
            newTabOverridePath: manifest.sanitizer.newTabOverridePath
        )
        if !manifest.sanitizer.removedPermissions.isEmpty {
            log("\(item.name): removed unsupported permissions \(manifest.sanitizer.removedPermissions.joined(separator: ", "))")
        }
        logBackgroundNotes(manifest.sanitizer, name: item.name)
        do {
            let info = try await runtime.load(item, folder: destination)
            if let name = info.name, !name.isEmpty { item.name = name }
            if let version = info.version, !version.isEmpty { item.version = version }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw WebExtensionInstallError.invalidExtension(error.localizedDescription)
        }
        extensions.append(item)
        saveIndex()
        notifyChange()
    }

    /// Downloads and installs an extension from a pasted link: a Chrome Web Store page, a Firefox Add-ons page,
    /// or a direct `.zip` / `.crx` / `.xpi` download. The downloaded package is removed once installed.
    func installFromURL(_ rawURL: String, hubID: String? = nil, allowDiscouraged: Bool = false) async throws {
        guard #available(iOS 18.4, *) else { throw WebExtensionInstallError.unsupportedOS }
        let link = try WebExtensionLink(parsing: rawURL)
        // Refuse known-bad extensions before downloading anything (checked again against the manifest).
        if !allowDiscouraged {
            let key: String?
            switch link {
            case .chromeWebStore(let id): key = id
            case .firefoxAddons(let slug): key = slug
            case .direct: key = nil
            }
            if let entry = ExtensionHubCatalog.shared.discouragedEntry(matching: [key]) {
                throw WebExtensionInstallError.discouraged(name: entry.name, warning: entry.warning)
            }
        }
        let package: URL
        switch link {
        case .chromeWebStore(let id):
            let crxURL = URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=131.0.0.0&acceptformat=crx2,crx3&x=id%3D\(id)%26uc")!
            package = try await downloadPackage(from: crxURL, fileName: "\(id).crx")
        case .firefoxAddons(let slug):
            let xpiURL = try await firefoxDownloadURL(forSlug: slug)
            package = try await downloadPackage(from: xpiURL, fileName: "\(slug).xpi")
        case .direct(let url):
            package = try await downloadPackage(from: url, fileName: Self.packageFileName(for: url))
        }
        // `downloadPackage` puts the file in its own temporary folder.
        defer { try? FileManager.default.removeItem(at: package.deletingLastPathComponent()) }
        try await importExtension(from: package, hubID: hubID, allowDiscouraged: allowDiscouraged)
    }

    /// True when an extension installed from this Hub entry is present.
    func isInstalled(hubID: String) -> Bool {
        extensions.contains { $0.hubID == hubID }
    }

    /// Opens `url` in a new regular tab (e.g. a Hub link that isn't a downloadable package). False with no browser window.
    @discardableResult
    func openInNewTab(_ url: URL) -> Bool {
        if #available(iOS 18.4, *) { return runtime.openTab(url) }
        return false
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id }), extensions[index].isEnabled != enabled else { return }
        extensions[index].isEnabled = enabled
        saveIndex()
        if #available(iOS 18.4, *) {
            if enabled {
                let item = extensions[index]
                Task { await self.loadOne(item) }
            } else {
                existingRuntime?.unload(id: id)
                loadErrors[id] = nil
            }
        }
        notifyChange()
    }

    func delete(id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id }) else { return }
        let item = extensions.remove(at: index)
        if #available(iOS 18.4, *) { existingRuntime?.unload(id: id) }
        // An unpacked extension can hold thousands of files: delete off the main thread (the folder is a unique
        // UUID, never reused, and the index below no longer references it).
        let folder = folderURL(for: item)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        loadErrors[id] = nil
        saveIndex()
        notifyChange()
    }

    func delete(atOffsets offsets: IndexSet) {
        offsets.map { extensions[$0].id }.forEach { delete(id: $0) }
    }

    /// The configuration for a tab's web view showing pages at `webkit-extension://<host>/...`; nil if no loaded
    /// extension lives there.
    @available(iOS 18.4, *)
    func pageConfiguration(forHost host: String) -> WKWebViewConfiguration? {
        existingRuntime?.pageConfiguration(forHost: host)
    }

    /// WebKit relates an extension page's configuration to another open page of that extension, and raises an exception
    /// (a crash) in `WKWebView.init` when the two have different data stores: a Private or Disappearing tab next to a
    /// regular one. Drops the relation in that case; each page then gets its own process. Returns false when the
    /// configuration can't be used safely.
    static func unlinkPageWithOtherDataStore(_ configuration: WKWebViewConfiguration) -> Bool {
        let getter = NSSelectorFromString("_relatedWebView")
        let setter = NSSelectorFromString("_setRelatedWebView:")
        guard configuration.responds(to: getter), configuration.responds(to: setter) else {
            return configuration.websiteDataStore.isPersistent
        }
        guard let related = configuration.perform(getter)?.takeUnretainedValue() as? WKWebView,
              related.configuration.websiteDataStore !== configuration.websiteDataStore else { return true }
        _ = configuration.perform(setter, with: nil)
        return true
    }

    /// The options page of a loaded extension, if it has one.
    func optionsPageURL(for id: String) -> URL? {
        if #available(iOS 18.4, *) { return existingRuntime?.optionsPageURL(id: id) }
        return nil
    }

    /// Performs the extension's toolbar action for the active tab (opens its popup if it has one).
    func performAction(for id: String) {
        if #available(iOS 18.4, *) { existingRuntime?.performAction(id: id) }
    }

    /// Whether the extension is currently loaded into the controller.
    func isLoaded(_ id: String) -> Bool {
        if #available(iOS 18.4, *) { return existingRuntime?.isLoaded(id: id) ?? false }
        return false
    }

    // MARK: Link downloads

    /// Resolves an addons.mozilla.org slug to the current version's `.xpi` URL via the public AMO API.
    private func firefoxDownloadURL(forSlug slug: String) async throws -> URL {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let encodedSlug = slug.addingPercentEncoding(withAllowedCharacters: allowed) ?? slug
        guard let apiURL = URL(string: "https://addons.mozilla.org/api/v5/addons/addon/\(encodedSlug)/") else {
            throw WebExtensionInstallError.invalidLink
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await PrivacyNetwork.session.data(from: apiURL)
        } catch {
            throw WebExtensionInstallError.downloadFailed(error.localizedDescription)
        }
        try Self.validate(response)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WebExtensionInstallError.unexpectedStoreResponse
        }
        if let type = json["type"] as? String, type != "extension" {
            throw WebExtensionInstallError.notAnExtension(type)
        }
        guard let version = json["current_version"] as? [String: Any],
              let file = version["file"] as? [String: Any],
              let urlString = file["url"] as? String,
              let url = URL(string: urlString) else {
            throw WebExtensionInstallError.unexpectedStoreResponse
        }
        return url
    }

    /// Downloads `url` into a fresh temporary folder and returns the file's location inside it.
    private func downloadPackage(from url: URL, fileName: String) async throws -> URL {
        let fm = FileManager.default
        let tempFile: URL
        let response: URLResponse
        do {
            (tempFile, response) = try await PrivacyNetwork.session.download(from: url)
        } catch {
            throw WebExtensionInstallError.downloadFailed(error.localizedDescription)
        }
        let folder = fm.temporaryDirectory.appendingPathComponent("ext-download-\(UUID().uuidString)", isDirectory: true)
        do {
            try Self.validate(response)
            if let http = response as? HTTPURLResponse,
               http.expectedContentLength > Int64(WebExtensionInstaller.maxArchiveBytes) {
                throw WebExtensionInstallError.archiveTooLarge
            }
            let size = (try? tempFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else { throw WebExtensionInstallError.extensionNotFound }
            guard size <= WebExtensionInstaller.maxArchiveBytes else { throw WebExtensionInstallError.archiveTooLarge }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(fileName, isDirectory: false)
            try fm.moveItem(at: tempFile, to: destination)
            return destination
        } catch {
            try? fm.removeItem(at: tempFile)
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// Maps HTTP failures (and HTML pages served instead of a package) to readable errors.
    private static func validate(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200..<300: break
            case 404, 410: throw WebExtensionInstallError.extensionNotFound
            default: throw WebExtensionInstallError.downloadFailed("HTTP \(http.statusCode)")
            }
        }
        if response.mimeType?.lowercased() == "text/html" {
            throw WebExtensionInstallError.notAPackageLink
        }
    }

    /// A safe local file name for a direct download (the archive format is sniffed from its bytes anyway).
    private static func packageFileName(for url: URL) -> String {
        let name = url.lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        guard !name.isEmpty, name != ".", name != ".." else { return "extension.zip" }
        return name
    }

    // MARK: Internals

    @available(iOS 18.4, *)
    private func loadEnabledExtensions() async {
        for item in extensions where item.isEnabled {
            await loadOne(item)
        }
        notifyChange()
    }

    @available(iOS 18.4, *)
    private func loadOne(_ item: InstalledWebExtension) async {
        var item = item
        // Extensions installed before the Manifest Sanitizer existed are sanitized once, on their next load.
        if item.sanitizedPermissions == nil {
            let folder = folderURL(for: item)
            let report = await Task.detached(priority: .utility) { ManifestSanitizer.sanitize(at: folder) }.value
            logBackgroundNotes(report, name: item.name)
            item.sanitizedPermissions = report.removedPermissions
            item.sidePanelPath = report.sidePanelPath
            item.newTabOverridePath = report.newTabOverridePath
            if let index = extensions.firstIndex(where: { $0.id == item.id }) {
                extensions[index].sanitizedPermissions = report.removedPermissions
                extensions[index].sidePanelPath = report.sidePanelPath
                extensions[index].newTabOverridePath = report.newTabOverridePath
                saveIndex()
            }
        }
        do {
            let info = try await runtime.load(item, folder: folderURL(for: item))
            loadErrors[item.id] = nil
            if let index = extensions.firstIndex(where: { $0.id == item.id }) {
                var updated = extensions[index]
                if let name = info.name, !name.isEmpty { updated.name = name }
                if let version = info.version, !version.isEmpty { updated.version = version }
                if updated != extensions[index] {
                    extensions[index] = updated
                    saveIndex()
                }
                // Disabled or deleted while loading.
                if !extensions[index].isEnabled { runtime.unload(id: item.id) }
            } else {
                runtime.unload(id: item.id)
            }
        } catch {
            loadErrors[item.id] = error.localizedDescription
            DiagnosticsManager.shared.recordError("Web extension failed to load: \(error.localizedDescription)", category: "WebExtensions")
        }
    }

    /// Records how the extension's service worker was adapted, so a background that can't work isn't a silent failure.
    fileprivate func logBackgroundNotes(_ report: ManifestSanitizerReport, name: String) {
        for note in report.backgroundNotes {
            log("\(name): \(note)")
            DiagnosticsManager.shared.record("\(name): \(note)", category: "WebExtensions")
        }
    }

    fileprivate func log(_ entry: String) {
        permissionLog.append(entry)
        if permissionLog.count > 200 { permissionLog.removeFirst(permissionLog.count - 200) }
    }

    fileprivate func name(forContextID id: String) -> String {
        extensions.first(where: { $0.id == id })?.name ?? "Extension"
    }

    fileprivate func item(forID id: String) -> InstalledWebExtension? {
        extensions.first(where: { $0.id == id })
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: .webExtensionsDidChange, object: self)
    }

    private nonisolated static func loadIndex() -> [InstalledWebExtension] {
        guard let data = try? Data(contentsOf: indexURL),
              let items = try? JSONDecoder().decode([InstalledWebExtension].self, from: data) else { return [] }
        // Drop entries whose folder disappeared.
        return items.filter {
            FileManager.default.fileExists(atPath: extensionsDirectory.appendingPathComponent($0.folderName).path)
        }
    }

    private func saveIndex() {
        do {
            try FileManager.default.createDirectory(at: Self.extensionsDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(extensions)
            try data.write(to: Self.indexURL, options: .atomic)
        } catch {
            print("[Extensions] Failed to save index: \(error)")
            DiagnosticsManager.shared.recordError("Failed to save extension index: \(error.localizedDescription)", category: "WebExtensions")
        }
    }
}

// MARK: - Errors

enum WebExtensionInstallError: LocalizedError {
    case unsupportedOS
    case unreadable(String)
    case notAnArchive
    case corruptArchive(String)
    case unsupportedArchive(String)
    case unsafePath(String)
    case archiveTooLarge
    case missingManifest
    case invalidExtension(String)
    case invalidLink
    case missingStoreID(String)
    case downloadFailed(String)
    case extensionNotFound
    case notAPackageLink
    case unexpectedStoreResponse
    case notAnExtension(String)
    case discouraged(name: String, warning: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return String(localized: "WebExtensions require iOS 18.4 or later.")
        case .unreadable(let detail):
            return String(localized: "The file couldn't be read: \(detail)")
        case .notAnArchive:
            return String(localized: "The file isn't a ZIP, XPI or CRX archive.")
        case .corruptArchive(let detail):
            return String(localized: "The archive is damaged: \(detail)")
        case .unsupportedArchive(let detail):
            return String(localized: "The archive uses an unsupported feature: \(detail)")
        case .unsafePath(let path):
            return String(localized: "The archive contains an unsafe path: \(path)")
        case .archiveTooLarge:
            return String(localized: "The archive is too large.")
        case .missingManifest:
            return String(localized: "No manifest.json was found. Choose an unpacked extension folder or a packaged extension.")
        case .invalidExtension(let detail):
            return String(localized: "The extension couldn't be loaded: \(detail)")
        case .invalidLink:
            return String(localized: "That isn't a valid web address. Paste an http:// or https:// link.")
        case .missingStoreID(let store):
            return String(localized: "No extension was found in that \(store) link. Open the extension's page and copy its address.")
        case .downloadFailed(let detail):
            return String(localized: "The download failed: \(detail)")
        case .extensionNotFound:
            return String(localized: "The extension wasn't found. It may have been removed from the store or be unavailable in your region.")
        case .notAPackageLink:
            return String(localized: "The link opened a web page, not an extension file. Use a Chrome Web Store or Firefox Add-ons page, or a direct .zip, .crx or .xpi link.")
        case .unexpectedStoreResponse:
            return String(localized: "Firefox Add-ons returned an unexpected response. Try again later.")
        case .notAnExtension(let type):
            return String(localized: "This add-on is a \(type), not an extension, and can't be installed.")
        case .discouraged(_, let warning):
            return warning
        }
    }
}

// MARK: - Install-from-link parsing

/// What a pasted extension link points to.
enum WebExtensionLink: Equatable {
    case chromeWebStore(id: String)
    case firefoxAddons(slug: String)
    case direct(URL)

    init(parsing rawURL: String) throws {
        var text = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty else {
            throw WebExtensionInstallError.invalidLink
        }
        let parts = url.pathComponents.filter { $0 != "/" }

        // chromewebstore.google.com/detail/<name>/<id>, chrome.google.com/webstore/detail/<name>/<id>
        if host == "chromewebstore.google.com" || (host == "chrome.google.com" && parts.first == "webstore") {
            guard let id = parts.map({ $0.lowercased() }).last(where: Self.isChromeExtensionID) else {
                throw WebExtensionInstallError.missingStoreID("Chrome Web Store")
            }
            self = .chromeWebStore(id: id)
            return
        }

        // addons.mozilla.org/<locale>/firefox/addon/<slug>/ (other AMO links, e.g. direct .xpi files, download as-is).
        if host == "addons.mozilla.org",
           let index = parts.firstIndex(of: "addon"), index + 1 < parts.count {
            self = .firefoxAddons(slug: parts[index + 1])
            return
        }

        self = .direct(url)
    }

    /// Chrome extension IDs are 32 characters in the range a–p.
    static func isChromeExtensionID(_ value: String) -> Bool {
        value.count == 32 && value.unicodeScalars.allSatisfy { ("a"..."p").contains($0) }
    }
}

// MARK: - Installer (file work, off the main actor)

struct WebExtensionManifestInfo: Sendable {
    var name: String?
    var version: String?
    var summary: String?
    /// `browser_specific_settings.gecko.id` (or legacy `applications.gecko.id`).
    var geckoID: String?
    var sanitizer = ManifestSanitizerReport()
}

enum WebExtensionInstaller {
    /// Downloads and imported archives are capped at 64 MB, so a huge (or hostile) package can't exhaust memory.
    static let maxArchiveBytes = 64 * 1024 * 1024

    /// Copies / extracts `source` into a staging folder, locates the folder holding `manifest.json` (archives often
    /// wrap everything in one top-level folder) and moves it to `destination`.
    static func install(from source: URL, to destination: URL) throws -> WebExtensionManifestInfo {
        let fm = FileManager.default
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        let staging = fm.temporaryDirectory.appendingPathComponent("ext-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw WebExtensionInstallError.unreadable(source.lastPathComponent)
        }
        let unpacked = staging.appendingPathComponent("content", isDirectory: true)
        if isDirectory.boolValue {
            do {
                try fm.copyItem(at: source, to: unpacked)
            } catch {
                throw WebExtensionInstallError.unreadable(error.localizedDescription)
            }
        } else {
            // Check the file size before mapping / reading it into memory (and again before extracting entries).
            let fileSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard fileSize <= maxArchiveBytes else { throw WebExtensionInstallError.archiveTooLarge }
            let data: Data
            do {
                data = try Data(contentsOf: source, options: .mappedIfSafe)
            } catch {
                throw WebExtensionInstallError.unreadable(error.localizedDescription)
            }
            guard data.count <= maxArchiveBytes else { throw WebExtensionInstallError.archiveTooLarge }
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            try ZipExtractor.extractArchive(data, to: unpacked)
        }

        guard let root = locateManifestRoot(in: unpacked, depth: 0) else {
            throw WebExtensionInstallError.missingManifest
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: root, to: destination)
        // Strip manifest keys WebKit on iOS rejects or can't honor before `WKWebExtension` ever sees the file.
        let report = ManifestSanitizer.sanitize(at: destination)
        var info = readManifest(at: destination)
        info.sanitizer = report
        return info
    }

    static func locateManifestRoot(in dir: URL, depth: Int) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) { return dir }
        guard depth < 3,
              let children = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
              ) else { return nil }
        let folders = children.filter {
            $0.lastPathComponent != "__MACOSX"
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        let files = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        guard folders.count == 1, files.isEmpty || depth == 0 else { return nil }
        return locateManifestRoot(in: folders[0], depth: depth + 1)
    }

    /// Reads name / version / description from `manifest.json`, resolving `__MSG_key__` via `_locales`.
    static func readManifest(at root: URL) -> WebExtensionManifestInfo {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return WebExtensionManifestInfo()
        }
        var messages: [String: Any] = [:]
        let locales = [json["default_locale"] as? String, "en", "en_US"].compactMap { $0 }
        for locale in locales {
            let url = root.appendingPathComponent("_locales/\(locale)/messages.json")
            if let d = try? Data(contentsOf: url),
               let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                messages = m
                break
            }
        }
        func resolve(_ value: Any?) -> String? {
            guard let s = value as? String else { return nil }
            guard s.hasPrefix("__MSG_"), s.hasSuffix("__"), s.count > 8 else { return s }
            let key = String(s.dropFirst(6).dropLast(2))
            let entry = messages[key] ?? messages.first(where: { $0.key.lowercased() == key.lowercased() })?.value
            return ((entry as? [String: Any])?["message"] as? String) ?? s
        }
        let specific = (json["browser_specific_settings"] ?? json["applications"]) as? [String: Any]
        return WebExtensionManifestInfo(
            name: resolve(json["name"]) ?? resolve(json["short_name"]),
            version: resolve(json["version"]),
            summary: resolve(json["description"]),
            geckoID: (specific?["gecko"] as? [String: Any])?["id"] as? String
        )
    }
}

// MARK: - ZIP / CRX extraction (pure Swift + Compression)

enum ZipExtractor {
    /// Lowered caps: a browser extension has no business unpacking hundreds of megabytes, and every entry is
    /// rejected against these limits before it is inflated or allocated.
    private static let maxEntrySize = 32 * 1024 * 1024
    private static let maxTotalSize = 64 * 1024 * 1024

    /// Extracts a ZIP (or XPI, which is a ZIP) or a CRX2/CRX3 package into `destination`.
    static func extractArchive(_ data: Data, to destination: URL) throws {
        guard data.count <= WebExtensionInstaller.maxArchiveBytes else { throw WebExtensionInstallError.archiveTooLarge }
        let bytes = [UInt8](data)
        let start = try zipStartOffset(bytes)
        try extractZip(bytes, payloadStart: start, to: destination)
    }

    // MARK: Header helpers

    private static func u16(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) | (Int(b[i + 1]) << 8)
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24)
    }

    private static func hasSignature(_ b: [UInt8], at i: Int, _ sig: UInt32) -> Bool {
        guard i >= 0, i + 4 <= b.count else { return false }
        return UInt32(u32(b, i)) == sig
    }

    private static let localHeaderSig: UInt32 = 0x0403_4B50
    private static let centralHeaderSig: UInt32 = 0x0201_4B50
    private static let endOfCentralDirSig: UInt32 = 0x0605_4B50

    /// Offset of the ZIP payload: 0 for plain ZIP/XPI, after the header for CRX ("Cr24").
    static func zipStartOffset(_ b: [UInt8]) throws -> Int {
        guard b.count >= 4 else { throw WebExtensionInstallError.notAnArchive }
        let isCRX = b[0] == 0x43 && b[1] == 0x72 && b[2] == 0x32 && b[3] == 0x34 // "Cr24"
        guard isCRX else {
            guard hasSignature(b, at: 0, localHeaderSig) || hasSignature(b, at: 0, endOfCentralDirSig)
                    || findEndOfCentralDirectory(b) != nil else { throw WebExtensionInstallError.notAnArchive }
            return 0
        }
        guard b.count >= 12 else { throw WebExtensionInstallError.corruptArchive("CRX header") }
        var offset: Int?
        switch u32(b, 4) {
        case 2 where b.count >= 16:
            offset = 16 + u32(b, 8) + u32(b, 12)
        case 3:
            offset = 12 + u32(b, 8)
        default:
            offset = nil
        }
        if let offset, hasSignature(b, at: offset, localHeaderSig) { return offset }
        // Unknown CRX layout: fall back to the first local file header.
        if let found = (4..<max(4, b.count - 3)).first(where: { hasSignature(b, at: $0, localHeaderSig) }) {
            return found
        }
        throw WebExtensionInstallError.corruptArchive("CRX payload not found")
    }

    private static func findEndOfCentralDirectory(_ b: [UInt8]) -> Int? {
        guard b.count >= 22 else { return nil }
        let lowest = max(0, b.count - 22 - 0xFFFF)
        var i = b.count - 22
        while i >= lowest {
            if hasSignature(b, at: i, endOfCentralDirSig) { return i }
            i -= 1
        }
        return nil
    }

    private static func extractZip(_ b: [UInt8], payloadStart: Int, to destination: URL) throws {
        guard let eocd = findEndOfCentralDirectory(b) else {
            throw WebExtensionInstallError.corruptArchive("end of central directory not found")
        }
        let entryCount = u16(b, eocd + 10)
        let cdSize = u32(b, eocd + 12)
        let cdOffset = u32(b, eocd + 16)
        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            throw WebExtensionInstallError.unsupportedArchive("ZIP64")
        }
        // Offsets are relative to the start of the ZIP data; anything prepended (a CRX header) shifts them.
        var base = eocd - cdSize - cdOffset
        if base < 0 { base = payloadStart }

        let fm = FileManager.default
        let root = destination.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var totalSize = 0
        var p = base + cdOffset

        for _ in 0..<entryCount {
            guard p + 46 <= b.count, hasSignature(b, at: p, centralHeaderSig) else {
                throw WebExtensionInstallError.corruptArchive("central directory")
            }
            let flags = u16(b, p + 8)
            let method = u16(b, p + 10)
            let compressedSize = u32(b, p + 20)
            let uncompressedSize = u32(b, p + 24)
            let nameLength = u16(b, p + 28)
            let extraLength = u16(b, p + 30)
            let commentLength = u16(b, p + 32)
            let localOffset = u32(b, p + 42)
            guard p + 46 + nameLength <= b.count else { throw WebExtensionInstallError.corruptArchive("file name") }
            let nameBytes = Array(b[(p + 46)..<(p + 46 + nameLength)])
            let name = String(bytes: nameBytes, encoding: .utf8) ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            p += 46 + nameLength + extraLength + commentLength

            if flags & 0x1 != 0 { throw WebExtensionInstallError.unsupportedArchive("encrypted entries") }
            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw WebExtensionInstallError.unsupportedArchive("ZIP64")
            }

            let normalized = name.replacingOccurrences(of: "\\", with: "/")
            guard let components = safeComponents(normalized) else {
                throw WebExtensionInstallError.unsafePath(name)
            }
            if components.isEmpty || components.first == "__MACOSX" { continue }
            var target = root
            for component in components { target.appendPathComponent(component) }
            target = target.standardizedFileURL
            guard target.path.hasPrefix(rootPath) else { throw WebExtensionInstallError.unsafePath(name) }

            if normalized.hasSuffix("/") {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }

            // Reject oversized entries (and totals) before reading, inflating or allocating their contents.
            guard uncompressedSize <= maxEntrySize, totalSize <= maxTotalSize - uncompressedSize else {
                throw WebExtensionInstallError.archiveTooLarge
            }
            totalSize += uncompressedSize

            let local = base + localOffset
            guard local + 30 <= b.count, hasSignature(b, at: local, localHeaderSig) else {
                throw WebExtensionInstallError.corruptArchive("local header for \(name)")
            }
            let dataStart = local + 30 + u16(b, local + 26) + u16(b, local + 28)
            guard dataStart + compressedSize <= b.count else {
                throw WebExtensionInstallError.corruptArchive("data for \(name)")
            }
            let compressed = b[dataStart..<(dataStart + compressedSize)]

            let contents: Data
            switch method {
            case 0:
                guard compressedSize == uncompressedSize else {
                    throw WebExtensionInstallError.corruptArchive("size mismatch for \(name)")
                }
                contents = Data(compressed)
            case 8:
                // DEFLATE can't expand more than ~1032:1. A larger claimed size is a forged header (zip bomb): refuse it
                // before allocating the output buffer (already capped by `maxEntrySize` above).
                guard uncompressedSize <= compressedSize * 1032 + 1024 else {
                    throw WebExtensionInstallError.corruptArchive("size mismatch for \(name)")
                }
                contents = try inflate(compressed, expectedSize: uncompressedSize, name: name)
            default:
                throw WebExtensionInstallError.unsupportedArchive("compression method \(method)")
            }

            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: target, options: .atomic)
        }
    }

    /// Splits an entry name into path components, or nil if it's absolute or escapes the root.
    private static func safeComponents(_ path: String) -> [String]? {
        if path.hasPrefix("/") || path.contains("\0") { return nil }
        var result: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if component == "." { continue }
            if component == ".." { return nil }
            // Windows drive letters ("C:").
            if result.isEmpty && component.count == 2 && component.hasSuffix(":") { return nil }
            result.append(component)
        }
        return result
    }

    /// Inflates raw DEFLATE data (Apple's `COMPRESSION_ZLIB` is raw deflate, matching ZIP method 8).
    private static func inflate(_ source: ArraySlice<UInt8>, expectedSize: Int, name: String) throws -> Data {
        if expectedSize == 0 { return Data() }
        guard !source.isEmpty else { throw WebExtensionInstallError.corruptArchive("empty data for \(name)") }
        var output = [UInt8](repeating: 0, count: expectedSize)
        let written = source.withUnsafeBufferPointer { src -> Int in
            output.withUnsafeMutableBufferPointer { dst -> Int in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, expectedSize, srcBase, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else {
            throw WebExtensionInstallError.corruptArchive("couldn't inflate \(name)")
        }
        return Data(output)
    }
}

extension Notification.Name {
    /// An extension page was opened in a tab from a sheet; the sheets covering the tab close.
    static let prisimExtensionPageDidOpen = Notification.Name("PrisimExtensionPageDidOpen")
}

// MARK: - WebKit runtime (iOS 18.4+)

@available(iOS 18.4, *)
@MainActor
final class WebExtensionRuntime: NSObject, WKWebExtensionControllerDelegate {
    let controller: WKWebExtensionController
    private weak var manager: WebExtensionManager?
    fileprivate weak var tabManager: BrowserTabManager?
    /// Loaded contexts keyed by `InstalledWebExtension.id`.
    private var contexts: [String: WKWebExtensionContext] = [:]
    private lazy var window = ExtensionWindowAdapter(runtime: self, isPrivate: false)
    /// Private tabs' window, only announced while "Allow Extensions in Private Mode" is on and a Private tab is open.
    private lazy var privateWindow = ExtensionWindowAdapter(runtime: self, isPrivate: true)
    private var isPrivateWindowOpen = false
    private var tabAdapters: [UUID: ExtensionTabAdapter] = [:]
    private let gapBridge: ExtensionGapBridge
    /// The action popup / side panel sheet on screen, if any.
    private weak var presentedPopup: UIViewController?
    fileprivate private(set) var allowsPrivate: Bool

    init(manager: WebExtensionManager) {
        self.manager = manager
        self.allowsPrivate = WebExtensionManager.allowsPrivateAccess
        // Extension pages (popup, options, background page) get the Gap API shim and its message bridge.
        let bridge = ExtensionGapBridge()
        let configuration = WKWebExtensionController.Configuration.default()
        let webViewConfiguration = configuration.webViewConfiguration ?? WKWebViewConfiguration()
        Self.installGapShim(bridge, on: webViewConfiguration.userContentController)
        configuration.webViewConfiguration = webViewConfiguration
        self.gapBridge = bridge
        self.controller = WKWebExtensionController(configuration: configuration)
        super.init()
        bridge.runtime = self
        controller.delegate = self
    }

    private static func installGapShim(_ bridge: ExtensionGapBridge, on contentController: WKUserContentController) {
        contentController.addUserScript(PrisimExtensionGapShim.userScript)
        contentController.addScriptMessageHandler(bridge, contentWorld: .page, name: PrisimExtensionGapShim.handlerName)
    }

    /// See `WebExtensionManager.pageConfiguration(forHost:)`. The content controller is the tab's own: the one WebKit
    /// hands out is shared with the extension's popup and background page, and tabs add handlers to theirs.
    func pageConfiguration(forHost host: String) -> WKWebViewConfiguration? {
        guard let configuration = context(forHost: host)?.context.webViewConfiguration else { return nil }
        let contentController = WKUserContentController()
        Self.installGapShim(gapBridge, on: contentController)
        configuration.userContentController = contentController
        return configuration
    }

    func optionsPageURL(id: String) -> URL? { contexts[id]?.optionsPageURL }

    // MARK: Loading

    func isLoaded(id: String) -> Bool { contexts[id] != nil }

    func load(_ item: InstalledWebExtension, folder: URL) async throws -> (name: String?, version: String?) {
        if let existing = contexts[item.id] {
            return (existing.webExtension.displayName, existing.webExtension.version)
        }
        let baseURL = URL(fileURLWithPath: folder.path, isDirectory: true)
        // Extensions installed by an older build may still have manifest keys that are rewritten now.
        let report = await Task.detached(priority: .userInitiated) { ManifestSanitizer.sanitize(at: baseURL) }.value
        manager?.logBackgroundNotes(report, name: item.name)
        let webExtension = try await WKWebExtension(resourceBaseURL: baseURL)
        // Toggled again while loading.
        if let existing = contexts[item.id] {
            return (existing.webExtension.displayName, existing.webExtension.version)
        }
        let context = WKWebExtensionContext(for: webExtension)
        // A stable identifier keeps the extension's storage across launches.
        context.uniqueIdentifier = item.id
        context.hasAccessToPrivateData = allowsPrivate
        #if DEBUG
        context.isInspectable = true
        #endif

        // Installing the extension is the user's consent to what its manifest declares.
        let name = webExtension.displayName ?? item.name
        for permission in webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in webExtension.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        let granted = webExtension.requestedPermissions.map(\.rawValue).sorted()
            + webExtension.allRequestedMatchPatterns.map(\.string).sorted()
        if !granted.isEmpty {
            manager?.log("\(name): granted \(granted.joined(separator: ", "))")
        }

        try controller.load(context)
        contexts[item.id] = context
        return (webExtension.displayName, webExtension.version)
    }

    func unload(id: String) {
        guard let context = contexts.removeValue(forKey: id) else { return }
        try? controller.unload(context)
    }

    func performAction(id: String) {
        guard let context = contexts[id] else { return }
        context.performAction(for: activeAdapter())
    }

    private func contextID(_ context: WKWebExtensionContext) -> String {
        contexts.first(where: { $0.value === context })?.key ?? context.uniqueIdentifier
    }

    /// The loaded extension whose pages live at `webkit-extension://<host>/...`.
    fileprivate func context(forHost host: String) -> (id: String, context: WKWebExtensionContext)? {
        let host = host.lowercased()
        guard !host.isEmpty else { return nil }
        return contexts.first(where: { $0.value.baseURL.host?.lowercased() == host }).map { ($0.key, $0.value) }
    }

    fileprivate func displayName(of context: WKWebExtensionContext) -> String {
        context.webExtension.displayName ?? manager?.name(forContextID: contextID(context)) ?? "Extension"
    }

    fileprivate var webExtensionManager: WebExtensionManager? { manager }

    // MARK: Private access

    func setPrivateAccess(_ allowed: Bool) {
        guard allowsPrivate != allowed else { return }
        allowsPrivate = allowed
        for context in contexts.values { context.hasAccessToPrivateData = allowed }
        guard let tabManager else { return }
        // Disappearing tabs are ephemeral and gated by the same switch (listed in the regular window when allowed).
        let privateTabs = tabManager.tabs.filter { $0.isPrivate || $0.isDisappearing }
        if allowed {
            for tab in privateTabs { openInController(tab) }
            if let active = activeAdapter(), active.tab?.isPrivate == true || active.tab?.isDisappearing == true {
                controller.didActivateTab(active, previousActiveTab: nil)
            }
        } else {
            for tab in privateTabs {
                if let adapter = tabAdapters.removeValue(forKey: tab.id) {
                    controller.didCloseTab(adapter, windowIsClosing: true)
                }
            }
            closePrivateWindowIfNeeded(force: true)
        }
    }

    /// True when the tab is visible to extensions.
    fileprivate func includes(_ tab: BrowserTab) -> Bool {
        !(tab.isPrivate || tab.isDisappearing) || allowsPrivate
    }

    private func openInController(_ tab: BrowserTab) {
        if tab.isPrivate && !isPrivateWindowOpen {
            isPrivateWindowOpen = true
            controller.didOpenWindow(privateWindow)
        }
        controller.didOpenTab(adapter(for: tab))
    }

    private func closePrivateWindowIfNeeded(force: Bool = false) {
        guard isPrivateWindowOpen else { return }
        let hasPrivateTabs = tabManager?.tabs.contains(where: \.isPrivate) ?? false
        guard force || !allowsPrivate || !hasPrivateTabs else { return }
        isPrivateWindowOpen = false
        controller.didCloseWindow(privateWindow)
    }

    /// Opens `url` in a new regular tab.
    func openTab(_ url: URL) -> Bool {
        guard let tabManager else { return false }
        tabManager.addTab(url: url, isPrivate: false)
        return true
    }

    // MARK: Side panel (Gap API)

    /// Shows the extension's stripped `side_panel.default_path` (or `path`) in a sheet, like its action popup.
    fileprivate func presentSidePanel(for id: String, context: WKWebExtensionContext, path: String?) throws {
        guard let path = (path ?? manager?.item(forID: id)?.sidePanelPath), !path.isEmpty else {
            throw Self.error("This extension has no side panel.")
        }
        guard let configuration = context.webViewConfiguration,
              WebExtensionManager.unlinkPageWithOtherDataStore(configuration) else {
            throw Self.error("The extension isn't loaded.")
        }
        guard let presenter = Self.topViewController() else {
            throw Self.error("Nothing to present the side panel from.")
        }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let url = URL(string: trimmed, relativeTo: context.baseURL) else {
            throw Self.error("Invalid side panel path.")
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.load(URLRequest(url: url))
        let popup = ExtensionPopupViewController(webView: webView, title: displayName(of: context)) {}
        let nav = UINavigationController(rootViewController: popup)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        nav.presentationController?.delegate = popup
        presentedPopup = nav
        presenter.present(nav, animated: true)
    }

    /// Asks once per extension and API; the answer is remembered.
    fileprivate func requestGapAccess(
        _ context: WKWebExtensionContext, id: String, api: String, description: String,
        completion: @escaping (Bool) -> Void
    ) {
        let key = "\(id)|\(api)"
        var decisions = UserDefaults.standard.dictionary(forKey: Self.gapDecisionsKey) as? [String: Bool] ?? [:]
        if let decided = decisions[key] { return completion(decided) }
        prompt(context, items: [description]) { allowed in
            decisions = UserDefaults.standard.dictionary(forKey: Self.gapDecisionsKey) as? [String: Bool] ?? [:]
            decisions[key] = allowed
            UserDefaults.standard.set(decisions, forKey: Self.gapDecisionsKey)
            completion(allowed)
        }
    }

    static let gapDecisionsKey = "ag_extGapAPIDecisions"

    // MARK: Tabs

    func attach(_ manager: BrowserTabManager) {
        guard tabManager !== manager else { return }
        tabManager = manager
        tabAdapters.removeAll()
        isPrivateWindowOpen = false
        controller.didOpenWindow(window)
        for tab in manager.tabs where includes(tab) {
            openInController(tab)
        }
        controller.didFocusWindow(window)
        if let active = activeAdapter() {
            controller.didActivateTab(active, previousActiveTab: nil)
        }
    }

    func tabsDidChange(from old: [BrowserTab], to new: [BrowserTab]) {
        guard tabManager != nil else { return }
        let newIDs = Set(new.map(\.id))
        let oldIDs = Set(old.map(\.id))
        for tab in old where !newIDs.contains(tab.id) && includes(tab) {
            if let adapter = tabAdapters.removeValue(forKey: tab.id) {
                controller.didCloseTab(adapter, windowIsClosing: false)
            }
        }
        closePrivateWindowIfNeeded()
        for tab in new where !oldIDs.contains(tab.id) && includes(tab) {
            openInController(tab)
        }
        // The selection can move to a tab before it joins `tabs` (closing the last tab swaps in a fresh one).
        if let tabManager, !oldIDs.contains(tabManager.activeTabID), let active = activeAdapter() {
            controller.didActivateTab(active, previousActiveTab: nil)
        }
    }

    func activeTabDidChange(from oldID: UUID?, to newID: UUID) {
        guard let tabManager, let tab = tabManager.tabs.first(where: { $0.id == newID }), includes(tab) else { return }
        // Moving between a regular and a Private tab switches the focused window.
        let oldIsPrivate = oldID.flatMap { id in tabManager.tabs.first(where: { $0.id == id }) }?.isPrivate
        if oldIsPrivate != tab.isPrivate { controller.didFocusWindow(tab.isPrivate ? privateWindow : window) }
        let previous = oldID.flatMap { tabAdapters[$0] }
        controller.didActivateTab(adapter(for: tab), previousActiveTab: previous)
    }

    fileprivate func adapter(for tab: BrowserTab) -> ExtensionTabAdapter {
        if let existing = tabAdapters[tab.id], existing.tab === tab { return existing }
        let created = ExtensionTabAdapter(tab: tab, runtime: self)
        tabAdapters[tab.id] = created
        return created
    }

    fileprivate func extensionTabs(isPrivate: Bool) -> [BrowserTab] {
        guard !isPrivate || allowsPrivate else { return [] }
        return tabManager?.tabs.filter { $0.isPrivate == isPrivate && includes($0) } ?? []
    }

    fileprivate func activeAdapter() -> ExtensionTabAdapter? {
        guard let tabManager else { return nil }
        let active = tabManager.activeTab
        return includes(active) ? adapter(for: active) : nil
    }

    fileprivate func activeAdapter(isPrivate: Bool) -> ExtensionTabAdapter? {
        guard let active = activeAdapter(), active.tab?.isPrivate == isPrivate else { return nil }
        return active
    }

    fileprivate func windowAdapter(isPrivate: Bool) -> ExtensionWindowAdapter {
        isPrivate ? privateWindow : window
    }

    // MARK: WKWebExtensionControllerDelegate

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        guard tabManager != nil else { return [] }
        return isPrivateWindowOpen ? [window, privateWindow] : [window]
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        guard let tabManager else { return nil }
        return tabManager.activeTab.isPrivate && isPrivateWindowOpen ? privateWindow : window
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        guard let tabManager else {
            completionHandler(nil, Self.error("No browser window is available."))
            return
        }
        // Without an address the extension usually sets one next (`tabs.update`, see `ExtensionTabAdapter.loadURL`).
        let url = configuration.url ?? URL(string: "about:blank")!
        // The window the extension asked for, else the kind of the visible tab. Disappearing tabs are listed in the
        // regular window, so only the visible tab tells them apart. Without access to Private Browsing, extension
        // pages can't load in either kind (and the extension must not be handed such a tab): a regular tab.
        let active = tabManager.activeTab
        let requestedPrivate = (configuration.window as? ExtensionWindowAdapter)?.isPrivate ?? active.isPrivate
        let isPrivate = allowsPrivate && requestedPrivate
        let isDisappearing = allowsPrivate && !isPrivate && active.isDisappearing
        guard configuration.shouldBeActive else {
            let tab = tabManager.openTab(url: url, isPrivate: isPrivate, openedBy: nil, isDisappearing: isDisappearing,
                                         inBackground: true)
            completionHandler(adapter(for: tab), nil)
            return
        }
        let tab = tabManager.addTab(url: url, isPrivate: isPrivate, isDisappearing: isDisappearing)
        completionHandler(adapter(for: tab), nil)
        // The popup (and the Settings sheet it was opened from) would otherwise stay on top of the new tab.
        if let popup = presentedPopup, popup.presentingViewController != nil {
            popup.dismiss(animated: true) {
                NotificationCenter.default.post(name: .prisimExtensionPageDidOpen, object: nil)
            }
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        prompt(extensionContext, items: permissions.map(\.rawValue).sorted()) { allowed in
            completionHandler(allowed ? permissions : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        let hosts = urls.map { $0.host ?? $0.absoluteString }.sorted()
        prompt(extensionContext, items: hosts) { allowed in
            completionHandler(allowed ? urls : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        prompt(extensionContext, items: matchPatterns.map(\.string).sorted()) { allowed in
            completionHandler(allowed ? matchPatterns : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let popupWebView = action.popupWebView else {
            completionHandler(Self.error("The extension has no popup."))
            return
        }
        guard let presenter = Self.topViewController() else {
            completionHandler(Self.error("Nothing to present the popup from."))
            return
        }
        let title = context.webExtension.displayName ?? manager?.name(forContextID: contextID(context)) ?? ""
        let popup = ExtensionPopupViewController(webView: popupWebView, title: title) { [weak action] in
            action?.closePopup()
        }
        let nav = UINavigationController(rootViewController: popup)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        nav.presentationController?.delegate = popup
        presentedPopup = nav
        presenter.present(nav, animated: true)
        completionHandler(nil)
    }

    // MARK: Helpers

    private func prompt(_ context: WKWebExtensionContext, items: [String], completion: @escaping (Bool) -> Void) {
        let manager = self.manager
        let name = context.webExtension.displayName ?? manager?.name(forContextID: contextID(context)) ?? "Extension"
        let request = WebExtensionPermissionRequest(extensionName: name, items: items)
        let finish: (Bool) -> Void = { [weak manager] allowed in
            manager?.log("\(name): \(allowed ? "granted" : "denied") \(items.joined(separator: ", "))")
            completion(allowed)
        }
        if let hook = manager?.permissionPrompt {
            hook(request, finish)
            return
        }
        guard let presenter = Self.topViewController() else {
            finish(false)
            return
        }
        let alert = UIAlertController(
            title: String(localized: "Allow “\(name)” access?"),
            message: items.joined(separator: "\n"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Don’t Allow"), style: .cancel) { _ in finish(false) })
        alert.addAction(UIAlertAction(title: String(localized: "Allow"), style: .default) { _ in finish(true) })
        presenter.present(alert, animated: true)
    }

    fileprivate static func error(_ message: String) -> NSError {
        NSError(domain: "PrisimWebExtensions", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

// MARK: - Window / tab adapters

/// The browser's window of regular tabs, or its Private window. Private tabs (and Disappearing ones, which are listed
/// in the regular window) are only exposed to extensions while "Allow Extensions in Private Mode" is on.
@available(iOS 18.4, *)
@MainActor
final class ExtensionWindowAdapter: NSObject, WKWebExtensionWindow {
    private weak var runtime: WebExtensionRuntime?
    let isPrivate: Bool

    init(runtime: WebExtensionRuntime, isPrivate: Bool) {
        self.runtime = runtime
        self.isPrivate = isPrivate
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard let runtime else { return [] }
        return runtime.extensionTabs(isPrivate: isPrivate).map { runtime.adapter(for: $0) }
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        runtime?.activeAdapter(isPrivate: isPrivate)
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { isPrivate }
}

@available(iOS 18.4, *)
@MainActor
final class ExtensionTabAdapter: NSObject, WKWebExtensionTab {
    weak var tab: BrowserTab?
    private weak var runtime: WebExtensionRuntime?

    init(tab: BrowserTab, runtime: WebExtensionRuntime) {
        self.tab = tab
        self.runtime = runtime
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let tab else { return nil }
        return runtime?.windowAdapter(isPrivate: tab.isPrivate)
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let tab, let runtime else { return 0 }
        return runtime.extensionTabs(isPrivate: tab.isPrivate).firstIndex(where: { $0 === tab }) ?? 0
    }

    /// Nil for a sleeping tab: asking must not create a web view for every tab.
    func webView(for context: WKWebExtensionContext) -> WKWebView? { tab?.liveWebView }

    func title(for context: WKWebExtensionContext) -> String? { tab?.title }

    func url(for context: WKWebExtensionContext) -> URL? {
        guard let tab else { return nil }
        return tab.liveWebView?.url ?? URL(string: tab.urlString)
    }

    func isPinned(for context: WKWebExtensionContext) -> Bool { tab?.isEssential ?? false }

    func isSelected(for context: WKWebExtensionContext) -> Bool { tab?.isFrontmost ?? false }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !(tab?.isLoading ?? false) }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let tab else { return completionHandler(WebExtensionRuntime.error("The tab was closed.")) }
        tab.loadFromExtension(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let tab else { return completionHandler(WebExtensionRuntime.error("The tab was closed.")) }
        if fromOrigin { tab.webView.reloadFromOrigin() } else { tab.webView.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab { tab.tabManager?.selectTab(tab) }
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab { tab.tabManager?.closeTab(tab) }
        completionHandler(nil)
    }
}

// MARK: - Action popup

/// Hosts an extension action's `popupWebView` in a sheet.
@MainActor
final class ExtensionPopupViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let webView: WKWebView
    private let onClose: () -> Void
    private var didClose = false

    init(webView: WKWebView, title: String, onClose: @escaping () -> Void) {
        self.webView = webView
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(doneTapped)
        )
    }

    @objc private func doneTapped() {
        dismiss(animated: true) { [weak self] in self?.closeOnce() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController?.isBeingDismissed == true || isBeingDismissed { closeOnce() }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        closeOnce()
    }

    private func closeOnce() {
        guard !didClose else { return }
        didClose = true
        onClose()
    }
}

// MARK: - Manifest Sanitizer

/// What `ManifestSanitizer` changed in a manifest (kept for diagnostics and the Gap API shim).
struct ManifestSanitizerReport: Sendable {
    var removedPermissions: [String] = []
    var sidePanelPath: String?
    var newTabOverridePath: String?
    /// What happened to a service worker that uses `importScripts()` (diagnostics).
    var backgroundNotes: [String] = []
}

/// The files a classic service worker loads with `importScripts()`. An event page has no `importScripts()`, so
/// `ManifestSanitizer` lists those files ahead of the worker in `background.scripts` instead: they run in the same
/// order and share the same global scope.
enum ServiceWorkerImports {
    struct Resolved {
        /// Paths from the extension's root, in the order they run (a file's own imports come before it).
        var files: [String] = []
        /// Imports that aren't readable files of the extension (remote or missing).
        var unresolved: [String] = []
        /// Some call's argument isn't a plain string, so the file is only known while the worker runs.
        var hasDynamicCall = false
    }

    /// Defines `importScripts()` in the event page. Listed first in `background.scripts`.
    static let shimName = "prisim-import-scripts.js"

    static func resolve(worker: String, root: URL) -> Resolved {
        var result = Resolved()
        guard let workerPath = path(worker, relativeTo: "") else { return result }
        // `importScripts()` resolves against the worker's address, also inside an imported file.
        let directory = workerPath.split(separator: "/").dropLast().joined(separator: "/")
        var seen: Set<String> = [workerPath]

        func visit(_ source: Data) {
            let calls = scan(source)
            if calls.isDynamic { result.hasDynamicCall = true }
            for raw in calls.paths {
                guard let file = path(raw, relativeTo: directory), !seen.contains(file) else {
                    if path(raw, relativeTo: directory) == nil { result.unresolved.append(raw) }
                    continue
                }
                seen.insert(file)
                guard let data = contents(of: file, in: root) else {
                    result.unresolved.append(raw)
                    continue
                }
                visit(data)
                result.files.append(file)
            }
        }
        if let source = contents(of: workerPath, in: root) { visit(source) }
        return result
    }

    /// Succeeds for the files that already ran and throws for any other, as a real worker does for a file it can't
    /// load. Nil when the paths can't be encoded.
    static func shimSource(worker: String, files: [String]) -> String? {
        guard let workerPath = path(worker, relativeTo: ""),
              let data = try? JSONSerialization.data(withJSONObject: ["worker": workerPath, "files": files],
                                                     options: [.sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        // Added by Prisim: this extension's service worker runs as an event page, which has no importScripts().
        // The files it imports are listed before it in manifest.json (the original is manifest.original.json).
        (function () {
          'use strict';
          if (typeof self.importScripts === 'function') { return; }
          var info = \(json);
          var base = new URL(encodeURI('/' + info.worker), location.href);
          self.importScripts = function () {
            for (var i = 0; i < arguments.length; i++) {
              var url = new URL(String(arguments[i]), base);
              var path = url.pathname;
              try { path = decodeURIComponent(path); } catch (e) {}
              if (url.protocol === base.protocol && url.host === base.host && info.files.indexOf(path.slice(1)) >= 0) { continue; }
              throw new DOMException("importScripts: '" + arguments[i] + "' could not be loaded.", 'NetworkError');
            }
          };
        })();

        """
    }

    /// `raw` as a path from the extension's root; nil when it's another origin's address.
    private static func path(_ raw: String, relativeTo directory: String) -> String? {
        let bare = String(raw.prefix { $0 != "?" && $0 != "#" })
        let decoded = bare.removingPercentEncoding ?? bare
        guard !decoded.isEmpty, !decoded.hasPrefix("//"), !decoded.contains(":"), !decoded.contains("\\") else { return nil }
        var parts = decoded.hasPrefix("/") ? [] : directory.split(separator: "/").map(String.init)
        for part in decoded.split(separator: "/").map(String.init) where part != "." {
            // Like a URL, `..` never climbs above the root.
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    private static func contents(of path: String, in root: URL) -> Data? {
        let base = root.resolvingSymlinksInPath().path
        let file = root.appendingPathComponent(path, isDirectory: false).resolvingSymlinksInPath()
        guard file.path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
        return try? Data(contentsOf: file)
    }

    /// Words after which a `/` starts a regular expression, not a division.
    private static let wordsBeforeRegex: Set<String> = [
        "return", "typeof", "case", "in", "of", "delete", "void", "throw", "new", "do", "else", "instanceof", "yield", "await",
    ]

    /// The string arguments of every `importScripts(...)` call, skipping comments, strings, templates and regular
    /// expressions, so a commented-out call doesn't count.
    static func scan(_ source: Data) -> (paths: [String], isDynamic: Bool) {
        guard source.range(of: Data("importScripts".utf8)) != nil else { return ([], false) }
        let bytes = [UInt8](source)
        let count = bytes.count
        var paths: [String] = []
        var isDynamic = false

        func at(_ i: Int) -> UInt8 { i < count ? bytes[i] : 0 }
        func isWord(_ c: UInt8) -> Bool {
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39)
                || c == 0x5F || c == 0x24 || c >= 0x80
        }
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
        /// The index after a comment starting at `i`, or nil when there's none.
        func afterComment(_ i: Int) -> Int? {
            guard at(i) == 0x2F else { return nil }
            var j = i + 2
            if at(i + 1) == 0x2F {
                while j < count, bytes[j] != 0x0A, bytes[j] != 0x0D { j += 1 }
                return j
            }
            guard at(i + 1) == 0x2A else { return nil }
            while j < count, !(bytes[j] == 0x2A && at(j + 1) == 0x2F) { j += 1 }
            return min(count, j + 2)
        }
        func skipBlank(_ i: Int) -> Int {
            var j = i
            while j < count {
                if isSpace(bytes[j]) { j += 1 } else if let next = afterComment(j) { j = next } else { break }
            }
            return j
        }
        /// The index after a quoted string starting at `i` (an unterminated one ends with its line).
        func afterString(_ i: Int) -> Int {
            var j = i + 1
            while j < count, bytes[j] != bytes[i], bytes[j] != 0x0A { j += bytes[j] == 0x5C ? 2 : 1 }
            return min(count, j + 1)
        }
        func afterRegex(_ i: Int) -> Int {
            var j = i + 1
            var inClass = false
            while j < count, bytes[j] != 0x0A {
                let c = bytes[j]
                if c == 0x5C { j += 2; continue }
                if c == 0x5B { inClass = true } else if c == 0x5D { inClass = false }
                j += 1
                if c == 0x2F, !inClass { break }
            }
            return min(count, j)
        }
        func readArguments(from start: Int) {
            var j = skipBlank(start)
            while j < count, bytes[j] != 0x29 {
                let quote = bytes[j]
                guard quote == 0x22 || quote == 0x27 || quote == 0x60 else { isDynamic = true; return }
                var end = j + 1
                while end < count, bytes[end] != quote {
                    // An escape or `${...}`: not a plain path.
                    if bytes[end] == 0x5C || (quote == 0x60 && bytes[end] == 0x24) { isDynamic = true; return }
                    end += 1
                }
                let text = String(decoding: bytes[min(j + 1, end)..<end], as: UTF8.self)
                j = skipBlank(end + 1)
                guard at(j) == 0x2C || at(j) == 0x29 else { isDynamic = true; return }
                paths.append(text)
                if at(j) == 0x2C { j = skipBlank(j + 1) }
            }
        }

        var i = 0
        var regexAllowed = true
        var previousWord = ""
        var depth = 0
        /// Brace depths at which a template's `${` was opened.
        var templates: [Int] = []
        /// Skips template text from `i`; stops after the closing backtick or a `${`.
        func afterTemplateText(_ start: Int) -> Int {
            var j = start
            while j < count {
                if bytes[j] == 0x5C { j += 2; continue }
                if bytes[j] == 0x60 { regexAllowed = false; return j + 1 }
                if bytes[j] == 0x24, at(j + 1) == 0x7B {
                    templates.append(depth)
                    regexAllowed = true
                    return j + 2
                }
                j += 1
            }
            return count
        }

        while i < count {
            let c = bytes[i]
            if isSpace(c) { i += 1; continue }
            if let next = afterComment(i) { i = next; continue }
            if isWord(c) {
                var end = i
                while end < count, isWord(bytes[end]) { end += 1 }
                let word = end - i <= 16 ? String(decoding: bytes[i..<end], as: UTF8.self) : ""
                if word == "importScripts", previousWord != "function" {
                    let next = skipBlank(end)
                    if at(next) == 0x28 { readArguments(from: next + 1) }
                }
                regexAllowed = wordsBeforeRegex.contains(word)
                previousWord = word
                i = end
                continue
            }
            previousWord = ""
            switch c {
            case 0x22, 0x27:
                i = afterString(i)
                regexAllowed = false
            case 0x60:
                i = afterTemplateText(i + 1)
            case 0x2F where regexAllowed:
                i = afterRegex(i)
                regexAllowed = false
            case 0x7D where templates.last == depth:
                templates.removeLast()
                i = afterTemplateText(i + 1)
            default:
                if c == 0x7B { depth += 1 } else if c == 0x7D { depth -= 1 }
                regexAllowed = !(c == 0x29 || c == 0x5D || c == 0x7D)
                i += 1
            }
        }
        return (paths, isDynamic)
    }
}

/// Rewrites `manifest.json` before `WKWebExtension` loads it, dropping keys WebKit on iOS rejects or can't honor:
/// Chrome-only permissions, `side_panel` and `chrome_url_overrides`. Manifests that aren't plain JSON (comments,
/// trailing commas) are left untouched so WebKit can report its own error. The manifest as shipped is kept next to it
/// (`backupName`).
enum ManifestSanitizer {
    static let backupName = "manifest.original.json"

    static let unsupportedPermissions: Set<String> = [
        "browsingData", "bookmarks", "history", "downloads", "sidePanel", "tabGroups", "offscreen",
        "nativeMessaging", "contentSettings", "privacy", "management", "fontSettings", "sessions", "topSites",
        "search", "identity",
    ]

    static func sanitize(at root: URL) -> ManifestSanitizerReport {
        var report = ManifestSanitizerReport()
        let url = root.appendingPathComponent("manifest.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return report }
        var changed = false

        for key in ["permissions", "optional_permissions"] {
            guard let list = json[key] as? [Any] else { continue }
            let kept = list.filter { entry in
                guard let name = entry as? String, unsupportedPermissions.contains(name) else { return true }
                if !report.removedPermissions.contains(name) { report.removedPermissions.append(name) }
                return false
            }
            if kept.count != list.count {
                json[key] = kept
                changed = true
            }
        }

        if let sidePanel = json.removeValue(forKey: "side_panel") {
            report.sidePanelPath = (sidePanel as? [String: Any])?["default_path"] as? String
            changed = true
        }
        if let overrides = json.removeValue(forKey: "chrome_url_overrides") {
            report.newTabOverridePath = (overrides as? [String: Any])?["newtab"] as? String
            changed = true
        }
        // A service worker background never starts in an app's web views (WebKit fails with "undefined is not an
        // object" before running it), leaving the extension without a background. Run the same file as an event page.
        if var background = json["background"] as? [String: Any],
           let worker = background.removeValue(forKey: "service_worker") as? String {
            if background["scripts"] == nil, background["page"] == nil {
                // Module workers can't call `importScripts()`.
                let isModule = background["type"] as? String == "module"
                background["scripts"] = isModule ? [worker] : eventPageScripts(worker: worker, root: root, report: &report)
            }
            background.removeValue(forKey: "preferred_environment")
            background["persistent"] = false
            json["background"] = background
            changed = true
        }

        if changed,
           JSONSerialization.isValidJSONObject(json),
           let output = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes]) {
            let backup = root.appendingPathComponent(backupName, isDirectory: false)
            if !FileManager.default.fileExists(atPath: backup.path) {
                do {
                    try data.write(to: backup, options: .atomic)
                } catch {
                    // Never replace the only copy; tried again on the extension's next load.
                    report.backgroundNotes.append("manifest.json was left unchanged because it couldn't be backed up")
                    return report
                }
            }
            try? output.write(to: url, options: .atomic)
        }
        return report
    }

    /// `background.scripts` standing in for a classic service worker, with the files it imports listed before it.
    private static func eventPageScripts(worker: String, root: URL, report: inout ManifestSanitizerReport) -> [String] {
        let imports = ServiceWorkerImports.resolve(worker: worker, root: root)
        var scripts = [worker]
        if !imports.files.isEmpty {
            let shim = root.appendingPathComponent(ServiceWorkerImports.shimName, isDirectory: false)
            if let source = ServiceWorkerImports.shimSource(worker: worker, files: imports.files),
               (try? Data(source.utf8).write(to: shim, options: .atomic)) != nil {
                scripts = [ServiceWorkerImports.shimName] + imports.files + [worker]
                report.backgroundNotes.append("background loads \(imports.files.count) importScripts() file(s) ahead of the service worker")
            } else {
                report.backgroundNotes.append("importScripts() support couldn't be added; the background may not work")
            }
        }
        if !imports.unresolved.isEmpty {
            report.backgroundNotes.append("importScripts() names files that aren't in the extension, so the background may not work: "
                + imports.unresolved.prefix(5).joined(separator: ", "))
        }
        if imports.hasDynamicCall {
            report.backgroundNotes.append("importScripts() is called with a computed address, which isn't supported; parts of the background may not work")
        }
        return scripts
    }
}

// MARK: - Gap API shim (iOS 18.4+)

/// A tiny polyfill for `chrome.*` / `browser.*` namespaces WebKit doesn't implement, injected into extension
/// pages (popup, options, background page) through the extension controller's web view configuration. Each
/// namespace is only added when it's missing, so an extension never hits "Cannot read properties of undefined".
/// Ordinary web pages are never touched: without an existing `chrome` / `browser` object the script returns.
enum PrisimExtensionGapShim {
    static let handlerName = "prisimExtBridge"

    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    static let source = #"""
    (function () {
      'use strict';
      if (window.__PrisimExtensionGapShim) { return; }
      window.__PrisimExtensionGapShim = true;
      var targets = [];
      try { if (typeof chrome === 'object' && chrome) { targets.push(chrome); } } catch (e) {}
      try { if (typeof browser === 'object' && browser && targets.indexOf(browser) < 0) { targets.push(browser); } } catch (e) {}
      if (!targets.length) { return; }
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.prisimExtBridge;

      function finish(promise, callback) {
        if (!callback) { return promise; }
        promise.then(function (r) { callback(r); }, function () { callback(undefined); });
        return undefined;
      }
      function splitCallback(args) {
        return typeof args[args.length - 1] === 'function' ? args.pop() : null;
      }
      function bridged(api, name) {
        return function () {
          var args = Array.prototype.slice.call(arguments);
          var callback = splitCallback(args);
          var payload = [];
          try { payload = JSON.parse(JSON.stringify(args)); } catch (e) {}
          var promise = handler
            ? Promise.resolve(handler.postMessage({ api: api, method: name, args: payload })).catch(function (e) {
                throw new Error(String((e && e.message) || e));
              })
            : Promise.resolve(undefined);
          return finish(promise, callback);
        };
      }
      function stub(value) {
        return function () {
          var args = Array.prototype.slice.call(arguments);
          var callback = splitCallback(args);
          return finish(Promise.resolve(typeof value === 'function' ? value.apply(null, args) : value), callback);
        };
      }
      function unsupported(api, name) {
        return function () {
          var args = Array.prototype.slice.call(arguments);
          var callback = splitCallback(args);
          return finish(Promise.reject(new Error(api + '.' + name + ' is not supported in Prisim.')), callback);
        };
      }
      function event() {
        return {
          addListener: function () {}, removeListener: function () {},
          hasListener: function () { return false; }, hasListeners: function () { return false; }
        };
      }
      function define(ns, name, factory) {
        var present = false;
        try { present = !!ns[name]; } catch (e) {}
        if (present) { return; }
        var value = factory();
        try {
          Object.defineProperty(ns, name, { value: value, configurable: true, writable: true, enumerable: false });
        } catch (e) {
          try { ns[name] = value; } catch (e2) {}
        }
      }

      var apis = {
        bookmarks: function () {
          return {
            getTree: bridged('bookmarks', 'getTree'),
            getSubTree: bridged('bookmarks', 'getSubTree'),
            getChildren: bridged('bookmarks', 'getChildren'),
            get: bridged('bookmarks', 'get'),
            getRecent: bridged('bookmarks', 'getRecent'),
            search: bridged('bookmarks', 'search'),
            create: bridged('bookmarks', 'create'),
            update: unsupported('bookmarks', 'update'),
            move: unsupported('bookmarks', 'move'),
            remove: unsupported('bookmarks', 'remove'),
            removeTree: unsupported('bookmarks', 'removeTree'),
            onCreated: event(), onRemoved: event(), onChanged: event(), onMoved: event(),
            onChildrenReordered: event(), onImportBegan: event(), onImportEnded: event()
          };
        },
        history: function () {
          return {
            search: bridged('history', 'search'),
            getVisits: stub([]),
            addUrl: unsupported('history', 'addUrl'),
            deleteUrl: unsupported('history', 'deleteUrl'),
            deleteRange: unsupported('history', 'deleteRange'),
            deleteAll: unsupported('history', 'deleteAll'),
            onVisited: event(), onVisitRemoved: event(), onTitleChanged: event()
          };
        },
        sidePanel: function () {
          return {
            open: bridged('sidePanel', 'open'),
            close: stub(undefined),
            setOptions: stub(undefined),
            getOptions: stub({ enabled: true }),
            setPanelBehavior: stub(undefined),
            getPanelBehavior: stub({ openPanelOnActionClick: false }),
            onOpened: event(), onClosed: event()
          };
        },
        browsingData: function () {
          var api = { settings: stub({ options: {}, dataToRemove: {}, dataRemovalPermitted: {} }) };
          ['remove', 'removeAppcache', 'removeCache', 'removeCacheStorage', 'removeCookies', 'removeDownloads',
           'removeFileSystems', 'removeFormData', 'removeHistory', 'removeIndexedDB', 'removeLocalStorage',
           'removePasswords', 'removePluginData', 'removeServiceWorkers', 'removeWebSQL'].forEach(function (n) {
            api[n] = stub(undefined);
          });
          return api;
        },
        offscreen: function () {
          return {
            createDocument: stub(undefined),
            closeDocument: stub(undefined),
            hasDocument: stub(false),
            Reason: {
              TESTING: 'TESTING', AUDIO_PLAYBACK: 'AUDIO_PLAYBACK', IFRAME_SCRIPTING: 'IFRAME_SCRIPTING',
              DOM_SCRAPING: 'DOM_SCRAPING', BLOBS: 'BLOBS', DOM_PARSER: 'DOM_PARSER', USER_MEDIA: 'USER_MEDIA',
              DISPLAY_MEDIA: 'DISPLAY_MEDIA', WEB_RTC: 'WEB_RTC', CLIPBOARD: 'CLIPBOARD',
              LOCAL_STORAGE: 'LOCAL_STORAGE', WORKERS: 'WORKERS', BATTERY_STATUS: 'BATTERY_STATUS',
              MATCH_MEDIA: 'MATCH_MEDIA', GEOLOCATION: 'GEOLOCATION'
            }
          };
        },
        tabGroups: function () {
          return {
            TAB_GROUP_ID_NONE: -1,
            Color: {
              GREY: 'grey', BLUE: 'blue', RED: 'red', YELLOW: 'yellow', GREEN: 'green',
              PINK: 'pink', PURPLE: 'purple', CYAN: 'cyan', ORANGE: 'orange'
            },
            query: stub([]),
            get: stub(null),
            update: stub(undefined),
            move: stub(undefined),
            onCreated: event(), onUpdated: event(), onRemoved: event(), onMoved: event()
          };
        }
      };
      targets.forEach(function (ns) {
        Object.keys(apis).forEach(function (name) { define(ns, name, apis[name]); });
      });
    })();
    """#
}

/// Answers the shim's `prisimExtBridge` messages from extension pages. Only pages whose origin is a loaded
/// extension's `webkit-extension://` base URL are served; bookmarks and history ask the user once per extension.
@available(iOS 18.4, *)
@MainActor
final class ExtensionGapBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var runtime: WebExtensionRuntime?

    private static let rootID = "0"
    private static let folderID = "1"

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor (Any?, String?) -> Void
    ) {
        guard let runtime,
              let body = message.body as? [String: Any],
              let api = body["api"] as? String,
              let method = body["method"] as? String else {
            return replyHandler(nil, "Invalid request.")
        }
        guard let (id, context) = runtime.context(forHost: message.frameInfo.securityOrigin.host) else {
            return replyHandler(nil, "Only extension pages can use this API.")
        }
        let args = body["args"] as? [Any] ?? []
        let name = runtime.displayName(of: context)

        switch api {
        case "bookmarks":
            runtime.requestGapAccess(
                context, id: id, api: api,
                description: String(localized: "Read and add bookmarks in Prisim")
            ) { [weak self] allowed in
                guard let self else { return }
                guard allowed else { return replyHandler(nil, "\(name) isn't allowed to access bookmarks.") }
                self.handleBookmarks(method, args: args, reply: replyHandler)
            }
        case "history":
            runtime.requestGapAccess(
                context, id: id, api: api,
                description: String(localized: "Read your browsing history in Prisim")
            ) { [weak self] allowed in
                guard let self else { return }
                guard allowed else { return replyHandler(nil, "\(name) isn't allowed to access history.") }
                self.handleHistory(method, args: args, reply: replyHandler)
            }
        case "sidePanel" where method == "open":
            do {
                try runtime.presentSidePanel(for: id, context: context, path: nil)
                replyHandler(NSNull(), nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        default:
            replyHandler(nil, "\(api).\(method) is not supported in Prisim.")
        }
    }

    // MARK: Bookmarks

    private func handleBookmarks(_ method: String, args: [Any], reply: @MainActor (Any?, String?) -> Void) {
        guard let bookmarks = runtime?.webExtensionManager?.bookmarksManager else {
            return reply(nil, "Bookmarks aren't available right now.")
        }
        let items = bookmarks.bookmarks
        let folder: [String: Any] = [
            "id": Self.folderID, "parentId": Self.rootID, "index": 0, "title": "Bookmarks",
            "children": items.enumerated().map { node($0.element, index: $0.offset) },
        ]
        switch method {
        case "getTree":
            reply([["id": Self.rootID, "title": "", "children": [folder]]], nil)
        case "getSubTree":
            let id = args.first as? String
            if id == Self.rootID { return reply([["id": Self.rootID, "title": "", "children": [folder]]], nil) }
            if id == Self.folderID { return reply([folder], nil) }
            reply(items.enumerated().filter { $0.element.id.uuidString == id }.map { node($0.element, index: $0.offset) }, nil)
        case "getChildren":
            let id = args.first as? String
            if id == Self.rootID { return reply([folder.filter { $0.key != "children" }], nil) }
            reply(id == Self.folderID ? items.enumerated().map { node($0.element, index: $0.offset) } : [], nil)
        case "get":
            let ids = Set((args.first as? [String]) ?? [args.first as? String].compactMap { $0 })
            reply(items.enumerated().filter { ids.contains($0.element.id.uuidString) }.map { node($0.element, index: $0.offset) }, nil)
        case "getRecent":
            let count = max(1, (args.first as? NSNumber)?.intValue ?? 10)
            let recent = items.enumerated().sorted { $0.element.createdAt > $1.element.createdAt }.prefix(count)
            reply(recent.map { node($0.element, index: $0.offset) }, nil)
        case "search":
            var text: String?
            var url: String?
            var title: String?
            if let query = args.first as? String {
                text = query
            } else if let query = args.first as? [String: Any] {
                text = query["query"] as? String
                url = query["url"] as? String
                title = query["title"] as? String
            }
            let words = (text ?? "").lowercased().split(separator: " ").map(String.init)
            let matches = items.enumerated().filter { _, item in
                if let url, item.urlString != url { return false }
                if let title, item.title != title { return false }
                let haystack = (item.title + " " + item.urlString).lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }
            reply(matches.map { node($0.element, index: $0.offset) }, nil)
        case "create":
            guard let details = args.first as? [String: Any],
                  let urlString = details["url"] as? String, URL(string: urlString)?.scheme != nil else {
                return reply(nil, "Prisim bookmarks don't support folders; a url is required.")
            }
            let item = bookmarks.addBookmark(title: details["title"] as? String ?? "", urlString: urlString)
            let index = bookmarks.bookmarks.firstIndex(where: { $0.id == item.id }) ?? 0
            reply(node(item, index: index), nil)
        default:
            reply(nil, "bookmarks.\(method) is not supported in Prisim.")
        }
    }

    private func node(_ item: BookmarkItem, index: Int) -> [String: Any] {
        [
            "id": item.id.uuidString,
            "parentId": Self.folderID,
            "index": index,
            "title": item.title,
            "url": item.urlString,
            "dateAdded": item.createdAt.timeIntervalSince1970 * 1000,
        ]
    }

    // MARK: History

    private func handleHistory(_ method: String, args: [Any], reply: @MainActor (Any?, String?) -> Void) {
        guard method == "search" else { return reply(nil, "history.\(method) is not supported in Prisim.") }
        guard let history = runtime?.webExtensionManager?.historyManager else {
            return reply(nil, "History isn't available right now.")
        }
        let query = args.first as? [String: Any] ?? [:]
        let words = ((query["text"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
        // Like Chrome: without `startTime`, only the last 24 hours are searched.
        let now = Date()
        let start = (query["startTime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            ?? now.addingTimeInterval(-24 * 60 * 60)
        let end = (query["endTime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? now
        let limit = max(0, min((query["maxResults"] as? NSNumber)?.intValue ?? 100, 1000))

        var seen = Set<String>()
        var results: [[String: Any]] = []
        for entry in history.entries.sorted(by: { $0.visitedAt > $1.visitedAt }) where results.count < limit {
            guard entry.visitedAt >= start, entry.visitedAt <= end, !seen.contains(entry.urlString) else { continue }
            let haystack = (entry.title + " " + entry.urlString).lowercased()
            guard words.allSatisfy({ haystack.contains($0) }) else { continue }
            seen.insert(entry.urlString)
            results.append([
                "id": entry.id.uuidString,
                "url": entry.urlString,
                "title": entry.title,
                "lastVisitTime": entry.visitedAt.timeIntervalSince1970 * 1000,
                "visitCount": 1,
                "typedCount": 0,
            ])
        }
        reply(results, nil)
    }
}

// MARK: - Extension Hub catalog

/// The curated list in `extension_hub.json`, shown by the Extension Hub.
struct ExtensionHubCatalog: Decodable, Sendable {
    struct Source: Decodable, Sendable {
        /// "chrome", "firefox" or "direct".
        let store: String
        let id: String?
        let slug: String?
        let url: String?

        /// The link handed to `WebExtensionManager.installFromURL`.
        var installLink: String? {
            switch store {
            case "chrome": return id.map { "https://chromewebstore.google.com/detail/\($0)" }
            case "firefox": return slug.map { "https://addons.mozilla.org/firefox/addon/\($0)/" }
            default: return url
            }
        }

        var isDirect: Bool { store == "direct" }

        var storeLabel: String {
            switch store {
            case "chrome": return "Chrome Web Store"
            case "firefox": return "Firefox Add-ons"
            default: return URL(string: url ?? "")?.host ?? "Web"
            }
        }
    }

    struct Entry: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let summary: String
        let note: String?
        let source: Source
    }

    struct Category: Decodable, Identifiable, Sendable {
        let id: String
        let title: String
        let icon: String
        let extensions: [Entry]
    }

    /// Extensions the Hub warns about (and installs only after confirmation).
    struct Discouraged: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let match: [String]
        let warning: String
    }

    let version: Int
    let categories: [Category]
    let discouraged: [Discouraged]

    static let shared: ExtensionHubCatalog = {
        guard let url = Bundle.main.url(forResource: "extension_hub", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(ExtensionHubCatalog.self, from: data) else {
            return ExtensionHubCatalog(version: 0, categories: [], discouraged: [])
        }
        return catalog
    }()

    /// The discouraged entry matching any of `keys` (store ID, slug, manifest name or Gecko ID), case-insensitively.
    func discouragedEntry(matching keys: [String?]) -> Discouraged? {
        let normalized = keys.compactMap { $0?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return nil }
        return discouraged.first { entry in
            entry.match.contains { pattern in
                let pattern = pattern.lowercased()
                return normalized.contains { $0 == pattern || $0.contains(pattern) }
            }
        }
    }
}

// MARK: - Diagnostics (counts and error messages only: no extension names or ids)

extension WebExtensionManager {
    var diagnosticsLines: [String] {
        var lines = [
            "Supported on this OS: \(Self.isSupported ? "yes" : "no (iOS 18.4+)")",
            "Installed: \(extensions.count) (\(extensions.filter(\.isEnabled).count) enabled), load errors: \(loadErrors.count)",
            "Private Mode access: \(allowInPrivate ? "on" : "off")",
        ]
        let sanitized = Set(extensions.flatMap { $0.sanitizedPermissions ?? [] }).sorted()
        if !sanitized.isEmpty { lines.append("Sanitized permissions: \(sanitized.joined(separator: ", "))") }
        let sidePanels = extensions.filter { $0.sidePanelPath != nil }.count
        let newTabOverrides = extensions.filter { $0.newTabOverridePath != nil }.count
        if sidePanels + newTabOverrides > 0 {
            lines.append("Stripped side_panel: \(sidePanels), chrome_url_overrides.newtab: \(newTabOverrides)")
        }
        for message in loadErrors.values.sorted().prefix(10) { lines.append("Load error: \(message)") }
        return lines
    }
}
