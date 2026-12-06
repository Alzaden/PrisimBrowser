import Foundation
import UIKit
import WebKit

struct DownloadItem: Identifiable {
    let id = UUID()
    var filename: String
    let sourceURL: URL?
    var destinationURL: URL?
    var progress: Double
    var isCompleted: Bool
    var errorMessage: String?
    /// Started from a Private tab: saved to a temporary folder that is wiped when Private Browsing ends.
    var isPrivate: Bool = false
}

/// Handles WKDownloadDelegate callbacks. Regular downloads go to Documents/Downloads (visible in the Files app);
/// Private-tab downloads go to a temporary folder that's deleted when the last Private tab closes or the app exits.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    @Published var downloads: [DownloadItem] = []

    private struct ActiveDownload {
        let id: UUID
        let observation: NSKeyValueObservation?
        let download: WKDownload
        let isPrivate: Bool
    }

    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    /// Downloads cancelled by a purge, held strongly (so their identity can't be reused) until WebKit reports
    /// them finished/failed, so a late destination request is refused instead of re-tracking them.
    private var cancelledDownloads: [WKDownload] = []
    private var terminationObserver: NSObjectProtocol?

    override init() {
        super.init()
        // Anything left over from a previous run (crash / force quit) is removed at launch.
        Self.removePrivateDownloadsDirectory()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            Self.removePrivateDownloadsDirectory()
        }
    }

    var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static var privateDownloadsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PrivateDownloads", isDirectory: true)
    }

    private var privateDirectory: URL {
        let dir = Self.privateDownloadsDirectory
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        return dir
    }

    nonisolated private static func removePrivateDownloadsDirectory() {
        try? FileManager.default.removeItem(at: privateDownloadsDirectory)
    }

    /// Private-tab web views use a non-persistent data store.
    private static func isFromPrivateTab(_ download: WKDownload) -> Bool {
        download.webView.map { !$0.configuration.websiteDataStore.isPersistent } ?? false
    }

    /// Starts tracking a WKDownload (called when a navigation becomes a download). The destination is chosen later,
    /// in `decideDestinationUsing`, so each download is registered exactly once.
    func track(_ download: WKDownload, suggestedFilename: String, isPrivate: Bool? = nil) {
        let key = ObjectIdentifier(download)
        guard activeDownloads[key] == nil else { return }
        let isPrivate = isPrivate ?? Self.isFromPrivateTab(download)

        let item = DownloadItem(
            filename: Self.sanitizedFilename(suggestedFilename),
            sourceURL: download.originalRequest?.url,
            destinationURL: nil,
            progress: 0.0,
            isCompleted: false,
            errorMessage: nil,
            isPrivate: isPrivate
        )
        downloads.insert(item, at: 0)

        let itemID = item.id
        let obs = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] prog, _ in
            let fraction = prog.fractionCompleted
            Task { @MainActor in
                guard let self, let idx = self.downloads.firstIndex(where: { $0.id == itemID }) else { return }
                self.downloads[idx].progress = fraction
            }
        }
        activeDownloads[key] = ActiveDownload(id: itemID, observation: obs, download: download, isPrivate: isPrivate)
        download.delegate = self
    }

    /// Picks a unique destination for a tracked download, avoiding overwriting existing files and files reserved
    /// by other in-flight downloads. Returns nil (which cancels the download) if it was purged meanwhile.
    fileprivate func reserveDestination(for download: WKDownload, suggestedFilename: String) -> URL? {
        let key = ObjectIdentifier(download)
        if cancelledDownloads.contains(where: { $0 === download }) { return nil }
        if activeDownloads[key] == nil {
            track(download, suggestedFilename: suggestedFilename)
        }
        let isPrivate = activeDownloads[key]?.isPrivate ?? Self.isFromPrivateTab(download)
        let dest = uniqueDestination(for: Self.sanitizedFilename(suggestedFilename),
                                     in: isPrivate ? privateDirectory : downloadsDirectory)
        reservedPaths.insert(dest.path)
        if let entry = activeDownloads[key], let idx = downloads.firstIndex(where: { $0.id == entry.id }) {
            downloads[idx].destinationURL = dest
            downloads[idx].filename = dest.lastPathComponent
        }
        return dest
    }

    private var reservedPaths = Set<String>()

    private func uniqueDestination(for filename: String, in dir: URL) -> URL {
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = dir.appendingPathComponent(filename)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) || reservedPaths.contains(candidate.path) {
            n += 1
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = dir.appendingPathComponent(name)
        }
        return candidate
    }

    /// Strips path separators and control characters so a server-suggested name can't escape the Downloads folder.
    static func sanitizedFilename(_ raw: String) -> String {
        let lastComponent = (raw as NSString).lastPathComponent
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        var cleaned = lastComponent.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty { cleaned = "download_\(Int(Date().timeIntervalSince1970))" }
        return String(cleaned.prefix(200))
    }

    private func finish(_ download: WKDownload, error: Error?) {
        cancelledDownloads.removeAll { $0 === download }
        let key = ObjectIdentifier(download)
        guard let entry = activeDownloads.removeValue(forKey: key),
              let idx = downloads.firstIndex(where: { $0.id == entry.id }) else { return }
        entry.observation?.invalidate()
        if let path = downloads[idx].destinationURL?.path {
            reservedPaths.remove(path)
        }
        if let error {
            downloads[idx].errorMessage = error.localizedDescription
        } else {
            downloads[idx].progress = 1.0
            downloads[idx].isCompleted = true
        }
    }

    func removeDownload(_ item: DownloadItem) {
        if let url = item.destinationURL {
            try? FileManager.default.removeItem(at: url)
        }
        downloads.removeAll { $0.id == item.id }
    }

    /// Cancels in-flight downloads matching `filter` and forgets them.
    private func cancelActive(where filter: (ActiveDownload) -> Bool) {
        for (key, entry) in activeDownloads where filter(entry) {
            entry.observation?.invalidate()
            activeDownloads.removeValue(forKey: key)
            cancelledDownloads.append(entry.download)
            entry.download.cancel { _ in }
        }
        // Keep the list bounded in case WebKit never reports some cancelled downloads.
        if cancelledDownloads.count > 32 { cancelledDownloads.removeFirst(cancelledDownloads.count - 32) }
    }

    /// Ends Private Browsing for downloads: cancels private transfers and deletes their files and list entries.
    func purgePrivateDownloads() {
        cancelActive { $0.isPrivate }
        let privatePaths = downloads.filter(\.isPrivate).compactMap { $0.destinationURL?.path }
        reservedPaths.subtract(privatePaths)
        downloads.removeAll { $0.isPrivate }
        Self.removePrivateDownloadsDirectory()
    }

    /// Clear Data: cancels every download and deletes all downloaded files.
    func removeAllDownloads() {
        cancelActive { _ in true }
        reservedPaths.removeAll()
        downloads.removeAll()
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: nil) {
            files.forEach { try? fm.removeItem(at: $0) }
        }
        Self.removePrivateDownloadsDirectory()
    }
}

extension DownloadManager: WKDownloadDelegate {
    nonisolated func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        Task { @MainActor in
            completionHandler(reserveDestination(for: download, suggestedFilename: suggestedFilename))
        }
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {
        Task { @MainActor in
            finish(download, error: nil)
        }
    }

    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        Task { @MainActor in
            finish(download, error: error)
        }
    }
}
