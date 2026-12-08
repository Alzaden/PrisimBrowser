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

    nonisolated static var extensionsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Prisim/Extensions", isDirectory: true)
    }

    private static var indexURL: URL {
        extensionsDirectory.appendingPathComponent("extensions.json", isDirectory: false)
    }

    private init() {
        extensions = Self.loadIndex()
        if #available(iOS 18.4, *) {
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

    @available(iOS 18.4, *)
    private var runtime: WebExtensionRuntime {
        if let existing = runtimeStorage as? WebExtensionRuntime { return existing }
        let created = WebExtensionRuntime(manager: self)
        runtimeStorage = created
        return created
    }

    /// The single controller shared by every (non-private) tab's web view configuration.
    @available(iOS 18.4, *)
    var controller: WKWebExtensionController { runtime.controller }

    // MARK: Tab manager wiring

    /// Lets extensions see the browser's tabs (`tabs.query`, `tabs.create`, ...). Called by `BrowserTabManager`.
    func attach(tabManager: BrowserTabManager) {
        if #available(iOS 18.4, *) { runtime.attach(tabManager) }
    }

    /// Announces opened / closed tabs to the controller. Called by `BrowserTabManager` when `tabs` changes.
    func tabsDidChange(from old: [BrowserTab], to new: [BrowserTab]) {
        if #available(iOS 18.4, *) { runtime.tabsDidChange(from: old, to: new) }
    }

    /// Announces the newly active tab. Called by `BrowserTabManager` when the selection changes.
    func activeTabDidChange(from oldID: UUID?, to newID: UUID) {
        if #available(iOS 18.4, *) { runtime.activeTabDidChange(from: oldID, to: newID) }
    }

    // MARK: Install / toggle / delete

    /// Imports an extension from an unpacked folder or a `.zip` / `.xpi` / `.crx` archive (security-scoped URLs
    /// from the file importer are fine). The extension is enabled right away.
    func importExtension(from sourceURL: URL) async throws {
        guard #available(iOS 18.4, *) else { throw WebExtensionInstallError.unsupportedOS }
        let id = UUID().uuidString
        let destination = Self.extensionsDirectory.appendingPathComponent(id, isDirectory: true)
        let manifest = try await Task.detached(priority: .userInitiated) {
            try WebExtensionInstaller.install(from: sourceURL, to: destination)
        }.value

        var item = InstalledWebExtension(
            id: id,
            name: manifest.name ?? sourceURL.deletingPathExtension().lastPathComponent,
            version: manifest.version ?? "",
            summary: manifest.summary,
            isEnabled: true,
            folderName: id,
            installedAt: Date()
        )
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
    func installFromURL(_ rawURL: String) async throws {
        guard #available(iOS 18.4, *) else { throw WebExtensionInstallError.unsupportedOS }
        let package: URL
        switch try WebExtensionLink(parsing: rawURL) {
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
        try await importExtension(from: package)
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
                runtime.unload(id: id)
                loadErrors[id] = nil
            }
        }
        notifyChange()
    }

    func delete(id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id }) else { return }
        let item = extensions.remove(at: index)
        if #available(iOS 18.4, *) { runtime.unload(id: id) }
        try? FileManager.default.removeItem(at: folderURL(for: item))
        loadErrors[id] = nil
        saveIndex()
        notifyChange()
    }

    func delete(atOffsets offsets: IndexSet) {
        offsets.map { extensions[$0].id }.forEach { delete(id: $0) }
    }

    /// Performs the extension's toolbar action for the active tab (opens its popup if it has one).
    func performAction(for id: String) {
        if #available(iOS 18.4, *) { runtime.performAction(id: id) }
    }

    /// Whether the extension is currently loaded into the controller.
    func isLoaded(_ id: String) -> Bool {
        if #available(iOS 18.4, *) { return runtime.isLoaded(id: id) }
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
            let size = (try? tempFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else { throw WebExtensionInstallError.extensionNotFound }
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

    fileprivate func log(_ entry: String) {
        permissionLog.append(entry)
        if permissionLog.count > 200 { permissionLog.removeFirst(permissionLog.count - 200) }
    }

    fileprivate func name(forContextID id: String) -> String {
        extensions.first(where: { $0.id == id })?.name ?? "Extension"
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: .webExtensionsDidChange, object: self)
    }

    private static func loadIndex() -> [InstalledWebExtension] {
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
}

enum WebExtensionInstaller {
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
            let data: Data
            do {
                data = try Data(contentsOf: source, options: .mappedIfSafe)
            } catch {
                throw WebExtensionInstallError.unreadable(error.localizedDescription)
            }
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            try ZipExtractor.extractArchive(data, to: unpacked)
        }

        guard let root = locateManifestRoot(in: unpacked, depth: 0) else {
            throw WebExtensionInstallError.missingManifest
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: root, to: destination)
        return readManifest(at: destination)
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
        return WebExtensionManifestInfo(
            name: resolve(json["name"]) ?? resolve(json["short_name"]),
            version: resolve(json["version"]),
            summary: resolve(json["description"])
        )
    }
}

// MARK: - ZIP / CRX extraction (pure Swift + Compression)

enum ZipExtractor {
    private static let maxEntrySize = 256 * 1024 * 1024
    private static let maxTotalSize = 512 * 1024 * 1024

    /// Extracts a ZIP (or XPI, which is a ZIP) or a CRX2/CRX3 package into `destination`.
    static func extractArchive(_ data: Data, to destination: URL) throws {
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

            totalSize += uncompressedSize
            guard uncompressedSize <= maxEntrySize, totalSize <= maxTotalSize else {
                throw WebExtensionInstallError.archiveTooLarge
            }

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

// MARK: - WebKit runtime (iOS 18.4+)

@available(iOS 18.4, *)
@MainActor
final class WebExtensionRuntime: NSObject, WKWebExtensionControllerDelegate {
    let controller: WKWebExtensionController
    private weak var manager: WebExtensionManager?
    fileprivate weak var tabManager: BrowserTabManager?
    /// Loaded contexts keyed by `InstalledWebExtension.id`.
    private var contexts: [String: WKWebExtensionContext] = [:]
    private lazy var window = ExtensionWindowAdapter(runtime: self)
    private var tabAdapters: [UUID: ExtensionTabAdapter] = [:]

    init(manager: WebExtensionManager) {
        self.manager = manager
        self.controller = WKWebExtensionController()
        super.init()
        controller.delegate = self
    }

    // MARK: Loading

    func isLoaded(id: String) -> Bool { contexts[id] != nil }

    func load(_ item: InstalledWebExtension, folder: URL) async throws -> (name: String?, version: String?) {
        if let existing = contexts[item.id] {
            return (existing.webExtension.displayName, existing.webExtension.version)
        }
        let baseURL = URL(fileURLWithPath: folder.path, isDirectory: true)
        let webExtension = try await WKWebExtension(resourceBaseURL: baseURL)
        // Toggled again while loading.
        if let existing = contexts[item.id] {
            return (existing.webExtension.displayName, existing.webExtension.version)
        }
        let context = WKWebExtensionContext(for: webExtension)
        // A stable identifier keeps the extension's storage across launches.
        context.uniqueIdentifier = item.id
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

    // MARK: Tabs

    func attach(_ manager: BrowserTabManager) {
        guard tabManager !== manager else { return }
        tabManager = manager
        tabAdapters.removeAll()
        controller.didOpenWindow(window)
        for tab in manager.tabs where !tab.isPrivate {
            controller.didOpenTab(adapter(for: tab))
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
        for tab in old where !newIDs.contains(tab.id) && !tab.isPrivate {
            if let adapter = tabAdapters.removeValue(forKey: tab.id) {
                controller.didCloseTab(adapter, windowIsClosing: false)
            }
        }
        for tab in new where !oldIDs.contains(tab.id) && !tab.isPrivate {
            controller.didOpenTab(adapter(for: tab))
        }
        // The selection can move to a tab before it joins `tabs` (closing the last tab swaps in a fresh one).
        if let tabManager, !oldIDs.contains(tabManager.activeTabID), let active = activeAdapter() {
            controller.didActivateTab(active, previousActiveTab: nil)
        }
    }

    func activeTabDidChange(from oldID: UUID?, to newID: UUID) {
        guard let tabManager, let tab = tabManager.tabs.first(where: { $0.id == newID }), !tab.isPrivate else { return }
        let previous = oldID.flatMap { tabAdapters[$0] }
        controller.didActivateTab(adapter(for: tab), previousActiveTab: previous)
    }

    fileprivate func adapter(for tab: BrowserTab) -> ExtensionTabAdapter {
        if let existing = tabAdapters[tab.id], existing.tab === tab { return existing }
        let created = ExtensionTabAdapter(tab: tab, runtime: self)
        tabAdapters[tab.id] = created
        return created
    }

    fileprivate var extensionTabs: [BrowserTab] {
        tabManager?.tabs.filter { !$0.isPrivate } ?? []
    }

    fileprivate func activeAdapter() -> ExtensionTabAdapter? {
        guard let tabManager else { return nil }
        let active = tabManager.activeTab
        return active.isPrivate ? nil : adapter(for: active)
    }

    fileprivate var windowAdapter: ExtensionWindowAdapter { window }

    // MARK: WKWebExtensionControllerDelegate

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        tabManager == nil ? [] : [window]
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        tabManager == nil ? nil : window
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
        tabManager.addTab(url: configuration.url ?? URL(string: "about:blank"), isPrivate: false)
        completionHandler(activeAdapter(), nil)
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

/// The browser's single window of regular tabs (Private tabs aren't exposed to extensions).
@available(iOS 18.4, *)
@MainActor
final class ExtensionWindowAdapter: NSObject, WKWebExtensionWindow {
    private weak var runtime: WebExtensionRuntime?

    init(runtime: WebExtensionRuntime) {
        self.runtime = runtime
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard let runtime else { return [] }
        return runtime.extensionTabs.map { runtime.adapter(for: $0) }
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        runtime?.activeAdapter()
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }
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
        runtime?.windowAdapter
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let tab, let runtime else { return 0 }
        return runtime.extensionTabs.firstIndex(where: { $0 === tab }) ?? 0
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
        tab.webView.load(URLRequest(url: url))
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

// MARK: - Diagnostics (counts and error messages only: no extension names or ids)

extension WebExtensionManager {
    var diagnosticsLines: [String] {
        var lines = [
            "Supported on this OS: \(Self.isSupported ? "yes" : "no (iOS 18.4+)")",
            "Installed: \(extensions.count) (\(extensions.filter(\.isEnabled).count) enabled), load errors: \(loadErrors.count)",
        ]
        for message in loadErrors.values.sorted().prefix(10) { lines.append("Load error: \(message)") }
        return lines
    }
}
