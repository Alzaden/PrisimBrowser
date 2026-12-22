import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Reading List

struct ReadingListItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var urlString: String
    var addedAt = Date()
    /// `<id>.webarchive` in the Reading List folder; nil when the offline copy couldn't be saved.
    var archiveFilename: String?
    var isRead = false
}

/// Reading List: pages saved for later with an offline copy (`.webarchive`) in
/// `Application Support/Prisim/ReadingList/`. The index lives next to the archives (`index.json`).
/// Private tabs can't add to it: nothing from Private Browsing is written to disk.
@MainActor
final class ReadingListManager: ObservableObject {
    static let shared = ReadingListManager()

    @Published private(set) var items: [ReadingListItem] = []
    /// Items whose offline copy is being saved right now.
    @Published private(set) var savingURLs = Set<String>()

    nonisolated static var directory: URL? {
        TabSessionStore.directory?.appendingPathComponent("ReadingList", isDirectory: true)
    }

    private nonisolated static var indexURL: URL? {
        directory?.appendingPathComponent("index.json", isDirectory: false)
    }

    /// Index writes, in order (two quick changes can never land on disk out of order).
    private nonisolated static let ioQueue = DispatchQueue(label: "com.alzaden.prisim.readinglist", qos: .utility)
    private var isLoaded = false

    /// The index is read and decoded off the main thread (`TopBarView` creates this at launch).
    private init() {
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) { Self.loadIndex() }.value
            guard let self, !self.isLoaded else { return }
            self.isLoaded = true
            self.items = loaded
        }
    }

    private nonisolated static func loadIndex() -> [ReadingListItem] {
        ioQueue.sync {
            guard let url = indexURL, let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([ReadingListItem].self, from: data) else { return [] }
            return decoded
        }
    }

    /// A change made before the background load finished: read the index now so nothing saved is lost.
    private func ensureLoaded() {
        guard !isLoaded else { return }
        isLoaded = true
        items = Self.loadIndex()
    }

    var unreadCount: Int { items.filter { !$0.isRead }.count }

    func contains(_ urlString: String) -> Bool {
        items.contains { $0.urlString == urlString }
    }

    static func canAdd(_ tab: BrowserTab) -> Bool {
        // Disappearing tabs are `isPrivate == false` but must never write pages (webarchives) to disk either.
        guard !tab.isPrivate, !tab.isDisappearing, !tab.showsFavoritesPage, let url = tab.liveWebView?.url,
              let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }

    /// Adds the tab's page and saves its offline copy (an existing entry for the same address is replaced).
    func add(from tab: BrowserTab) {
        guard Self.canAdd(tab), let webView = tab.liveWebView, let url = webView.url else { return }
        let urlString = url.absoluteString
        guard !savingURLs.contains(urlString) else { return }
        let title = (webView.title?.isEmpty == false ? webView.title : nil) ?? url.host ?? urlString
        savingURLs.insert(urlString)
        webView.createWebArchiveData { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.ensureLoaded()
                self.savingURLs.remove(urlString)
                var item = ReadingListItem(title: title, urlString: urlString)
                // Oversized archives (media-heavy pages) are skipped: the entry is still added, online only.
                if case .success(let data) = result, data.count <= OfflinePageSaver.maxSavedPageBytes {
                    let filename = "\(item.id.uuidString).webarchive"
                    if await Self.write(data, filename: filename) { item.archiveFilename = filename }
                }
                if let old = self.items.first(where: { $0.urlString == urlString }) { self.remove(old) }
                self.items.insert(item, at: 0)
                self.save()
                DiagnosticsManager.shared.record(
                    "Added page to Reading List (offline copy: \(item.archiveFilename != nil))", category: "ReadingList"
                )
            }
        }
    }

    func archiveURL(for item: ReadingListItem) -> URL? {
        guard let name = item.archiveFilename, let file = Self.directory?.appendingPathComponent(name),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    func setRead(_ read: Bool, for item: ReadingListItem) {
        ensureLoaded()
        guard let index = items.firstIndex(where: { $0.id == item.id }), items[index].isRead != read else { return }
        items[index].isRead = read
        save()
    }

    func remove(_ item: ReadingListItem) {
        ensureLoaded()
        if let file = archiveURL(for: item) { try? FileManager.default.removeItem(at: file) }
        items.removeAll { $0.id == item.id }
        save()
    }

    func removeAll() {
        isLoaded = true
        items = []
        Self.ioQueue.async {
            if let dir = Self.directory { try? FileManager.default.removeItem(at: dir) }
        }
        save()
    }

    private func save() {
        let snapshot = items
        Self.ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot),
                  let dir = Self.directory, let url = Self.indexURL else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        }
    }

    private nonisolated static func write(_ data: Data, filename: String) async -> Bool {
        await Task.detached(priority: .utility) { () -> Bool in
            guard let dir = directory else { return false }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent(filename), options: [.atomic, .completeFileProtectionUnlessOpen])
                return true
            } catch {
                return false
            }
        }.value
    }
}

// MARK: - Netscape bookmark files

/// Reads and writes the standard Netscape bookmark file (`<!DOCTYPE NETSCAPE-Bookmark-file-1>`) that every desktop
/// and mobile browser imports and exports. Folders are flattened on import.
enum NetscapeBookmarks {
    static func export(_ bookmarks: [BookmarkItem]) -> String {
        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- This is an automatically generated file. It will be read and overwritten. DO NOT EDIT! -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>",
            "    <DT><H3>Prisim</H3>",
            "    <DL><p>",
        ]
        for item in bookmarks {
            let added = Int(item.createdAt.timeIntervalSince1970)
            lines.append("        <DT><A HREF=\"\(escape(item.urlString))\" ADD_DATE=\"\(added)\">\(escape(item.title))</A>")
        }
        lines.append("    </DL><p>")
        lines.append("</DL><p>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Every `<A HREF="…">title</A>` with an http(s) address, in file order.
    static func parse(_ html: String) -> [(title: String, url: String, added: Date?)] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\s[^>]*?href\s*=\s*(?:"([^"]*)"|'([^']*)')[^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let dateRegex = try? NSRegularExpression(pattern: #"add_date\s*=\s*"(\d+)""#, options: .caseInsensitive)
        let ns = html as NSString
        var results: [(String, String, Date?)] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let hrefRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard hrefRange.location != NSNotFound else { continue }
            let href = unescape(ns.substring(with: hrefRange)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: href), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { continue }
            let rawTitle = ns.substring(with: match.range(at: 3))
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            var title = unescape(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { title = url.host ?? href }
            var added: Date?
            let tag = ns.substring(with: match.range)
            if let dateRegex,
               let m = dateRegex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
               let seconds = TimeInterval((tag as NSString).substring(with: m.range(at: 1))) {
                added = Date(timeIntervalSince1970: seconds)
            }
            results.append((title, href, added))
        }
        return results
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Built once instead of recompiling the pattern for every entity decoded in an imported file.
    private static let numericEntityRegex = try! NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);")

    private static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var result = s
        let named = ["&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (entity, char) in named { result = result.replacingOccurrences(of: entity, with: char) }
        if result.contains("&#") {
            let numeric = Self.numericEntityRegex
            let ns = result as NSString
            var out = ""
            var last = 0
            for m in numeric.matches(in: result, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let isHex = m.range(at: 1).length > 0
                let digits = ns.substring(with: m.range(at: 2))
                if let value = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(value) {
                    out.append(Character(scalar))
                } else {
                    out += ns.substring(with: m.range)
                }
                last = m.range.location + m.range.length
            }
            out += ns.substring(from: last)
            result = out
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// The exported bookmarks file for `.fileExporter`.
struct BookmarksHTMLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.html] }
    var html: String

    init(html: String) { self.html = html }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        html = String(decoding: data, as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(html.utf8))
    }
}

extension BookmarksManager {
    /// Adds the imported bookmarks that aren't saved yet (by address); returns how many were added.
    @discardableResult
    func importBookmarks(_ entries: [(title: String, url: String, added: Date?)], prepend: Bool = false) -> Int {
        var existing = Set(bookmarks.map { Self.importKey($0.urlString) })
        var added: [BookmarkItem] = []
        for entry in entries where existing.insert(Self.importKey(entry.url)).inserted {
            added.append(BookmarkItem(id: UUID(), title: entry.title, urlString: entry.url, createdAt: entry.added ?? Date()))
        }
        if !added.isEmpty {
            if prepend {
                // Matches repeated Add Bookmark (newest first), with one publication and persistence write.
                bookmarks.insert(contentsOf: added.reversed(), at: 0)
            } else {
                bookmarks.append(contentsOf: added)
            }
        }
        return added.count
    }

    private static func importKey(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
