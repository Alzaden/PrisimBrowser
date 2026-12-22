import Foundation
import UIKit
import WebKit

/// Bytes on disk per category (Settings → Privacy → Storage & App Data).
struct StorageBreakdown: Equatable, Sendable {
    var appSize: Int64 = 0
    var websiteCache: Int64 = 0
    var compiledBlockerRules: Int64 = 0
    var downloads: Int64 = 0
    var tabPreviews: Int64 = 0
    var readingList: Int64 = 0

    var total: Int64 { appSize + websiteCache + compiledBlockerRules + downloads + tabPreviews + readingList }

    struct Row: Identifiable {
        let title: String
        let icon: String
        let bytes: Int64
        var id: String { title }
    }

    /// Rows in display order.
    var rows: [Row] {
        [
            Row(title: "App Size", icon: "app.badge", bytes: appSize),
            Row(title: "Website Cache", icon: "internaldrive", bytes: websiteCache),
            Row(title: "Compiled Blocker Rules", icon: "shield.checkered", bytes: compiledBlockerRules),
            Row(title: "Downloads", icon: "arrow.down.circle", bytes: downloads),
            Row(title: "Tab Previews", icon: "square.on.square", bytes: tabPreviews),
            Row(title: "Reading List", icon: "eyeglasses", bytes: readingList),
        ]
    }
}

/// Measures the app container by category. Everything runs on a detached `.utility` task: walking WebKit's
/// website-data folders can touch thousands of files, so it never runs on the main thread.
enum StorageInspector {
    static func compute() async -> StorageBreakdown {
        await Task.detached(priority: .utility) { measure() }.value
    }

    /// "Prisim storage: App Size 41 MB, Website Cache 120 MB, …" (Copy App Size Info).
    static func summary(_ breakdown: StorageBreakdown) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        var lines = ["Prisim \(version) (\(build)) — Storage"]
        for row in breakdown.rows {
            lines.append("\(row.title): \(format(row.bytes))")
        }
        lines.append("Total: \(format(breakdown.total))")
        lines.append("iOS \(UIDevice.current.systemVersion)")
        return lines.joined(separator: "\n")
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false  // "0 KB", not "Zero KB"
        return formatter
    }()

    static func format(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: bytes)
    }

    // MARK: Measuring

    private static func measure() -> StorageBreakdown {
        let fm = FileManager.default
        var result = StorageBreakdown()
        result.appSize = directorySize(Bundle.main.bundleURL)

        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        // WebKit keeps compiled content rule lists next to its website data (`Library/WebKit/ContentRuleLists`, or
        // `ContentRuleListStore` / `UserContentRuleListStore` depending on the iOS version): those count as blocker
        // rules, everything else under `Library/WebKit` (WebsiteData, WebsiteDataStore, …) is website data.
        let webKit = library.appendingPathComponent("WebKit", isDirectory: true)
        var rules: Int64 = 0
        var webKitData: Int64 = 0
        // Newer iOS versions nest everything one level deeper, under `Library/WebKit/<bundle id>/`.
        func isRuleStore(_ url: URL) -> Bool {
            url.lastPathComponent.range(of: "ContentRuleList", options: .caseInsensitive) != nil
        }
        func isDirectory(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        func children(of url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        }
        for child in children(of: webKit) {
            if isRuleStore(child) {
                rules += directorySize(child)
            } else if isDirectory(child), children(of: child).contains(where: isRuleStore) {
                for grandchild in children(of: child) {
                    if isRuleStore(grandchild) { rules += directorySize(grandchild) } else { webKitData += directorySize(grandchild) }
                }
            } else {
                webKitData += directorySize(child)
            }
        }
        result.compiledBlockerRules = rules
        result.websiteCache = webKitData + directorySize(library.appendingPathComponent("Caches", isDirectory: true))

        result.downloads = directorySize(DownloadManager.regularDownloadsDirectory)
            + directorySize(DownloadManager.privateDownloadsDirectory)
        if let snapshots = TabSessionStore.snapshotDirectory {
            result.tabPreviews = directorySize(snapshots)
        }
        if let readingList = ReadingListManager.directory {
            result.readingList = directorySize(readingList)
        }
        return result
    }

    /// Allocated size of a file or folder tree (0 when it doesn't exist).
    static func directorySize(_ url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        func size(of values: URLResourceValues) -> Int64 {
            Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        if let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true {
            return size(of: values)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += size(of: values)
        }
        return total
    }
}

// MARK: - Clear Cache (Keep Logins)

extension BrowsingDataCleaner {
    /// Cache-only website data types: removing these never signs anyone out.
    static let cacheOnlyDataTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeOfflineWebApplicationCache,
        WKWebsiteDataTypeFetchCache,
    ]

    /// Clear Cache (Keep Logins): drops WebKit's HTTP, memory, fetch and app caches plus the app's own URL cache.
    /// Cookies, localStorage, sessionStorage, IndexedDB and service workers are left untouched.
    static func clearCacheKeepingLogins() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: cacheOnlyDataTypes, modifiedSince: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        DiagnosticsManager.shared.record("Cleared website caches (logins kept)", category: "Storage")
    }
}
