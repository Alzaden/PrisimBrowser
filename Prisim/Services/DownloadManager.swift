import Foundation
import UIKit
import WebKit

struct DownloadItem: Identifiable {
    var id = UUID()
    var filename: String
    let sourceURL: URL?
    var destinationURL: URL?
    var progress: Double
    var isCompleted: Bool
    var errorMessage: String?
    /// Started from a Private tab: saved to a temporary folder that is wiped when Private Browsing ends.
    var isPrivate: Bool = false
    var isDisappearing: Bool = false
    /// Runs on URLSession (pausable / resumable); false for WebKit downloads (blob:, data:, POST results).
    var isSessionDownload: Bool = false
    /// Paused by the user (URLSession only); `resumeData` holds where it stopped, if the server allows resuming.
    var isPaused: Bool = false
    /// Stopped by the user before it finished; the row stays so it can be retried or deleted.
    var isCancelled: Bool = false
    /// URLSession resume data from a pause, stop or network failure (in memory only).
    var resumeData: Data?
    /// The name the page suggested (Content-Disposition), reused when the download is retried.
    var suggestedFilename: String?

    /// Running or paused: not finished, failed or stopped.
    var isActive: Bool { !isCompleted && errorMessage == nil && !isCancelled }
    /// Failed or stopped by the user.
    var isFailedOrCancelled: Bool { !isCompleted && (errorMessage != nil || isCancelled) }
    /// Can be started again: from resume data, or by fetching `sourceURL` again (http/https only).
    /// WebKit downloads (POST results, blob:, data:) can't be replayed, so only URLSession ones qualify.
    var canRetry: Bool {
        guard isSessionDownload else { return false }
        if resumeData != nil { return true }
        guard let scheme = sourceURL?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

// MARK: - Collision-safe naming

/// Picks free file names in a downloads folder. Shared by WebKit downloads (main actor) and URLSession delegate
/// callbacks (session delegate queue), so two downloads finishing together never claim the same name.
final class DownloadFileNamer: @unchecked Sendable {
    static let shared = DownloadFileNamer()

    private let lock = NSLock()
    /// Destinations promised to in-flight WebKit downloads (their files don't exist yet).
    private var reserved = Set<String>()

    /// Reserves a free destination that WebKit will write to later.
    func reserve(_ filename: String, in dir: URL) -> URL {
        lock.lock(); defer { lock.unlock() }
        let url = uniqueURL(for: filename, in: dir)
        reserved.insert(url.path)
        return url
    }

    /// Moves a finished file into `dir` under a free name and returns where it landed.
    func move(_ source: URL, named filename: String, into dir: URL) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = uniqueURL(for: filename, in: dir)
        do {
            try fm.moveItem(at: source, to: url)
        } catch let error as NSError where Self.shouldFallbackToCopy(error) {
            do {
                try fm.copyItem(at: source, to: url)
                try? fm.removeItem(at: source)
            } catch {
                try? fm.removeItem(at: url)
                throw error
            }
        }
        return url
    }

    private static func shouldFallbackToCopy(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain {
            return error.code == NSFileWriteNoPermissionError || error.code == NSFileReadNoPermissionError
        }
        if error.domain == NSPOSIXErrorDomain {
            return error.code == Int(EXDEV) || error.code == Int(EACCES) || error.code == Int(EPERM)
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return shouldFallbackToCopy(underlying)
        }
        return false
    }

    func release(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        reserved.remove(path)
    }

    func release<S: Sequence>(_ paths: S) where S.Element == String {
        lock.lock(); defer { lock.unlock() }
        reserved.subtract(paths)
    }

    func releaseAll() {
        lock.lock(); defer { lock.unlock() }
        reserved.removeAll()
    }

    /// `name.ext`, then `name (2).ext`, `name (3).ext`, ... skipping existing files and reserved destinations.
    private func uniqueURL(for filename: String, in dir: URL) -> URL {
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = dir.appendingPathComponent(filename)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) || reserved.contains(candidate.path) {
            n += 1
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = dir.appendingPathComponent(name)
        }
        return candidate
    }
}

// MARK: - URLSession task metadata

/// What a URLSession download needs to land in the right place once its file arrives.
struct SessionDownloadRecord: Codable {
    let itemID: UUID
    /// Name WebKit suggested (Content-Disposition), or nil to use the server's name when the file arrives.
    let suggestedFilename: String?
    let sourceURL: URL?
    let isPrivate: Bool
    let isDisappearing: Bool
    init(itemID: UUID, suggestedFilename: String?, sourceURL: URL?, isPrivate: Bool, isDisappearing: Bool = false, directory: String, createdAt: Date) {
        self.itemID = itemID; self.suggestedFilename = suggestedFilename; self.sourceURL = sourceURL
        self.isPrivate = isPrivate; self.isDisappearing = isDisappearing; self.directory = directory; self.createdAt = createdAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try c.decode(UUID.self, forKey: .itemID)
        suggestedFilename = try c.decodeIfPresent(String.self, forKey: .suggestedFilename)
        sourceURL = try c.decodeIfPresent(URL.self, forKey: .sourceURL)
        isPrivate = try c.decode(Bool.self, forKey: .isPrivate)
        isDisappearing = try c.decodeIfPresent(Bool.self, forKey: .isDisappearing) ?? false
        directory = try c.decode(String.self, forKey: .directory)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }
    /// Destination folder relative to Documents (regular downloads; Private ones always use the temporary folder).
    let directory: String
    let createdAt: Date
}

/// URLSession download metadata by task identifier. Background-session entries are persisted, so a transfer that
/// finishes after iOS suspended or relaunched Prisim still lands in Documents/Downloads. Private (ephemeral)
/// entries only ever live in memory.
final class SessionDownloadRegistry: @unchecked Sendable {
    enum Kind { case background, ephemeral }

    private static let defaultsKey = "prisim.backgroundDownloadTasks"
    /// Entries this old belong to transfers iOS gave up on without telling us; dropped at launch.
    private static let maxAge: TimeInterval = 7 * 24 * 60 * 60

    private let lock = NSLock()
    private var background: [Int: SessionDownloadRecord]
    private var ephemeral: [Int: SessionDownloadRecord] = [:]

    init() {
        var stored: [Int: SessionDownloadRecord] = [:]
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([Int: SessionDownloadRecord].self, from: data) {
            let cutoff = Date().addingTimeInterval(-Self.maxAge)
            stored = decoded.filter { $0.value.createdAt > cutoff }
        }
        background = stored
    }

    var hasBackgroundRecords: Bool {
        lock.lock(); defer { lock.unlock() }
        return !background.isEmpty
    }

    func insert(_ record: SessionDownloadRecord, taskID: Int, kind: Kind) {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case .background:
            background[taskID] = record
            persistLocked()
        case .ephemeral:
            ephemeral[taskID] = record
        }
    }

    func record(taskID: Int, kind: Kind) -> SessionDownloadRecord? {
        lock.lock(); defer { lock.unlock() }
        return kind == .background ? background[taskID] : ephemeral[taskID]
    }

    @discardableResult
    func remove(taskID: Int, kind: Kind) -> SessionDownloadRecord? {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case .background:
            let removed = background.removeValue(forKey: taskID)
            if removed != nil { persistLocked() }
            return removed
        case .ephemeral:
            return ephemeral.removeValue(forKey: taskID)
        }
    }

    func removeAll(kind: Kind) -> [Int: SessionDownloadRecord] {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case .background:
            let removed = background
            background.removeAll()
            persistLocked()
            return removed
        case .ephemeral:
            let removed = ephemeral
            ephemeral.removeAll()
            return removed
        }
    }

    /// Drops persisted background records that have no live task (their transfer finished, failed or was cancelled
    /// while Prisim wasn't running to hear about it), so they can never be matched or listed again. Records created
    /// at or after `cutoff` are kept: their task may have been started after the task list was read.
    func pruneBackground(keepingTaskIDs live: Set<Int>, createdBefore cutoff: Date) {
        lock.lock(); defer { lock.unlock() }
        let before = background.count
        background = background.filter { live.contains($0.key) || $0.value.createdAt >= cutoff }
        if background.count != before { persistLocked() }
    }

    private func persistLocked() {
        if background.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(background) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: - Progress delivery

/// Filter noisy delegate/KVO updates before allocating main-actor tasks. Completion is delivered separately.
/// Accessed from the serial URLSession delegate queue, WebKit KVO and the main actor.
final class DownloadProgressGate: @unchecked Sendable {
    private struct Sample {
        var fraction: Double?
        var time: TimeInterval = 0
    }
    private let lock = NSLock()
    private var samples: [UUID: Sample] = [:]

    func begin(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        samples[id] = Sample()
    }

    func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        samples.removeValue(forKey: id)
    }

    func shouldPublish(_ id: UUID, fraction: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard fraction.isFinite else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let previous = samples[id] else { return false }
        if let last = previous.fraction {
            guard fraction != last,
                  fraction >= 1 || abs(fraction - last) >= 0.01 || now - previous.time >= 0.25 else { return false }
        }
        samples[id] = Sample(fraction: fraction, time: now)
        return true
    }
}

// MARK: - DownloadManager

/// Regular downloads go to Documents/Downloads (visible in the Files app); Private-tab downloads go to a temporary
/// folder that's deleted when the last Private tab closes or the app exits.
///
/// Transfers that can be replayed (http/https GET without a body) run on URLSession:
/// - regular tabs use a background session, so they continue while Prisim is in the background, the screen is
///   locked or the app is suspended (iOS relaunches Prisim to deliver the file);
/// - Private tabs use an ephemeral session plus a short background-task grace window, so nothing about them is
///   handed to `nsurlsessiond` or written to its on-disk state.
/// Everything else (blob:, data:, POST results) is downloaded by WebKit through `WKDownloadDelegate`.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()
    nonisolated static let backgroundSessionIdentifier = "com.fares.prisim.downloads"
    nonisolated private static let regularDownloadsFolderName = "Downloads"

    @Published var downloads: [DownloadItem] = []

    private struct ActiveDownload {
        let id: UUID
        let observation: NSKeyValueObservation?
        let download: WKDownload
        let isPrivate: Bool
        let isDisappearing: Bool
    }

    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    /// Downloads cancelled by a purge, held strongly (so their identity can't be reused) until WebKit reports
    /// them finished/failed, so a late destination request is refused instead of re-tracking them.
    private var cancelledDownloads: [WKDownload] = []
    private var terminationObserver: NSObjectProtocol?

    // URLSession transfers
    private let registry = SessionDownloadRegistry()
    nonisolated private let progressGate = DownloadProgressGate()
    /// In-flight URLSession tasks by download item, so removing an item can cancel its transfer.
    private var sessionTasks: [UUID: URLSessionDownloadTask] = [:]
    /// The request each URLSession download was started with (tab cookies, user agent, referrer), reused by Retry
    /// and by Resume when the server gave no resume data.
    private var replayRequests: [UUID: URLRequest] = [:]
    /// Background-execution grants that keep Private (ephemeral) or WebKit transfers running briefly after leaving the app.
    private var privateGraceTasks: [Int: UIBackgroundTaskIdentifier] = [:]
    private var webKitGraceTasks: [ObjectIdentifier: UIBackgroundTaskIdentifier] = [:]
    /// Completion handler from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    private var backgroundEventsCompletionHandler: (() -> Void)?
    private var isBackgroundSessionCreated = false

    /// Serial queue for both sessions' delegate callbacks.
    private let sessionDelegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.fares.prisim.downloads.delegate"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// Created once per launch; only the shared instance should touch it (one session per identifier).
    private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.waitsForConnectivity = true
        // Cookies are copied from the tab's website data store per request; nothing goes into the app's jar.
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        isBackgroundSessionCreated = true
        return URLSession(configuration: config, delegate: self, delegateQueue: sessionDelegateQueue)
    }()

    /// In-memory only: no cache, cookie or credential storage.
    private lazy var privateSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: sessionDelegateQueue)
    }()

    override init() {
        super.init()
        // Anything left over from a previous run (crash / force quit) is removed at launch, off the main thread.
        // Serialized on `privateDirectoryQueue`, so a Private download that starts later can't lose its folder.
        Self.schedulePrivateDownloadsLaunchCleanup()
        loadExistingDownloads()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            // Synchronous on exit: waits for the launch cleanup or a folder creation first, then wipes the folder.
            Self.removePrivateDownloadsDirectorySync()
        }
    }

    /// Populates `downloads` with files already saved in `Documents/Downloads` so transfers that completed
    /// while Prisim was suspended or terminated remain visible in Downloads and Task Manager across launches.
    /// The folder scan (one `resourceValues` call per file) runs off the main thread: `DownloadManager.shared` is
    /// created while the browser's first view is being built, so a large Downloads folder used to delay launch.
    private func loadExistingDownloads() {
        Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .utility) { Self.scanDownloadsDirectory() }.value
            guard let self else { return }
            // Anything tracked meanwhile (a finished background transfer delivered at launch) is listed once.
            let existingPaths = Set(self.downloads.compactMap { $0.destinationURL?.path })
            let fresh = found.filter { !existingPaths.contains($0.path) }
            guard !fresh.isEmpty else { return }
            self.downloads.append(contentsOf: fresh.map { url in
                DownloadItem(
                    filename: url.lastPathComponent,
                    sourceURL: nil,
                    destinationURL: url,
                    progress: 1.0,
                    isCompleted: true,
                    errorMessage: nil,
                    isPrivate: false
                )
            })
        }
    }

    /// Regular files in `Documents/Downloads`, newest first.
    nonisolated private static func scanDownloadsDirectory() -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: regularDownloadsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let dated: [(url: URL, date: Date)] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? values.creationDate ?? .distantPast)
        }
        return dated.sorted { $0.date > $1.date }.map(\.url)
    }

    var downloadsDirectory: URL { Self.regularDownloadsDirectory }

    nonisolated static var regularDownloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent(regularDownloadsFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static var privateDownloadsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PrivateDownloads", isDirectory: true)
    }

    /// Serial utility queue that serializes creating and removing the Private downloads folder: launch cleanup
    /// runs off the main thread and always finishes before any later Private download can create the folder again
    /// (FIFO order on this queue).
    nonisolated private static let privateDirectoryQueue = DispatchQueue(
        label: "com.fares.prisim.downloads.private-directory", qos: .utility
    )

    /// The Private downloads folder, created (with complete file protection) if needed. Waits for any queued
    /// launch cleanup first, so a folder created this session is never deleted by the delayed cleanup.
    nonisolated static var ensuredPrivateDirectory: URL {
        let dir = privateDownloadsDirectory
        privateDirectoryQueue.sync {
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
        }
        return dir
    }

    /// Deletes the Private downloads folder if it exists. Runs only on `privateDirectoryQueue`.
    nonisolated private static func removePrivateDownloadsDirectory() {
        let dir = privateDownloadsDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Launch cleanup, off the main thread: removes a Private downloads folder left over from a previous run.
    nonisolated private static func schedulePrivateDownloadsLaunchCleanup() {
        privateDirectoryQueue.async { removePrivateDownloadsDirectory() }
    }

    /// Synchronous removal for Private purges, Clear Data and app exit: waits for the queued launch cleanup or a
    /// folder creation first, then deletes the folder.
    nonisolated private static func removePrivateDownloadsDirectorySync() {
        privateDirectoryQueue.sync { removePrivateDownloadsDirectory() }
    }

    /// Private-tab web views use a non-persistent data store.
    private static func isFromPrivateTab(_ download: WKDownload) -> Bool {
        download.webView.map { !$0.configuration.websiteDataStore.isPersistent } ?? false
    }

    // MARK: Background session lifecycle

    /// Recreates the background session at launch so transfers that finished while Prisim was suspended or
    /// terminated are delivered, and lists the ones still running.
    func reconnectBackgroundSession() {
        // No saved transfers: leave session creation to the first download or iOS event callback.
        guard registry.hasBackgroundRecords else { return }
        let session = backgroundSession
        let startedAt = Date()
        Task { @MainActor in
            let tasks = await session.allTasks
            // Records whose task is gone (finished / cancelled while Prisim was terminated) are forgotten, never re-queued.
            let liveIDs = Set(tasks.filter { $0.state == .running || $0.state == .suspended }.map(\.taskIdentifier))
            registry.pruneBackground(keepingTaskIDs: liveIDs, createdBefore: startedAt)
            for case let task as URLSessionDownloadTask in tasks {
                guard task.state == .running || task.state == .suspended else { continue }
                guard let record = registry.record(taskID: task.taskIdentifier, kind: .background) else {
                    // An orphan with nothing to deliver its file to: stop it instead of letting it re-download.
                    task.cancel()
                    continue
                }
                guard !downloads.contains(where: { $0.id == record.itemID }) else { continue }
                let expected = task.countOfBytesExpectedToReceive
                let progress = expected > 0 ? min(1, Double(task.countOfBytesReceived) / Double(expected)) : 0
                let fallbackName = Self.sanitizedFilename(task.originalRequest?.url?.lastPathComponent ?? "download")
                downloads.append(DownloadItem(
                    id: record.itemID,
                    filename: record.suggestedFilename ?? fallbackName,
                    sourceURL: record.sourceURL,
                    destinationURL: nil,
                    progress: progress,
                    isCompleted: false,
                    errorMessage: nil,
                    isPrivate: false,
                    isSessionDownload: true,
                    suggestedFilename: record.suggestedFilename
                ))
                sessionTasks[record.itemID] = task
                progressGate.begin(record.itemID)
                if let request = task.originalRequest { replayRequests[record.itemID] = request }
            }
        }
    }

    /// Called from the app delegate when iOS relaunches / wakes Prisim for background download events. The handler
    /// is invoked once the session has delivered them all (`urlSessionDidFinishEvents(forBackgroundURLSession:)`).
    func handleEventsForBackgroundURLSession(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.backgroundSessionIdentifier else {
            completionHandler()
            return
        }
        backgroundEventsCompletionHandler = completionHandler
        // Recreating the session reconnects it to nsurlsessiond, which then delivers the pending events.
        _ = backgroundSession
    }

    // MARK: URLSession downloads

    /// Downloads `request` through URLSession instead of WebKit: background session for regular tabs, ephemeral
    /// session for Private tabs. The tab's cookies, user agent and referrer origin are copied onto the request.
    /// Returns false (the caller should let WebKit download it) for anything that can't be replayed faithfully:
    /// schemes other than http/https (blob:, data:), non-GET requests and requests with a body.
    func startSessionDownload(
        request original: URLRequest,
        suggestedFilename: String?,
        from webView: WKWebView,
        isPrivate: Bool,
        isDisappearing: Bool = false
    ) -> Bool {
        guard let url = original.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              (original.httpMethod ?? "GET").uppercased() == "GET",
              original.httpBody == nil, original.httpBodyStream == nil else { return false }

        let cleanName = suggestedFilename.map(Self.sanitizedFilename)
        let item = DownloadItem(
            filename: cleanName ?? Self.sanitizedFilename(url.lastPathComponent),
            sourceURL: url,
            destinationURL: nil,
            progress: 0.0,
            isCompleted: false,
            errorMessage: nil,
            isPrivate: isPrivate,
            isDisappearing: isDisappearing,
            isSessionDownload: true,
            suggestedFilename: cleanName
        )
        downloads.insert(item, at: 0)

        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        let referrer = webView.url
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "Start download") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        Task { @MainActor [weak self, weak webView] in
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            let cookies = await cookieStore.allCookies()
            let userAgent = try? await webView?.evaluateJavaScript("navigator.userAgent") as? String
            // Removed (or Private Browsing ended) while the cookies were being read.
            guard let self, self.downloads.contains(where: { $0.id == item.id }) else { return }
            var request = Self.replayRequest(for: url, cookies: cookies, userAgent: userAgent, referrer: referrer)
            if !(item.isPrivate || item.isDisappearing), !cookies.isEmpty {
                // The background session follows redirects without asking its delegate, so the Cookie header is
                // built for the host the chain ends at instead (none when the chain can't be walked).
                let finalURL = await Self.resolveRedirects(from: url, cookies: cookies, userAgent: userAgent, referrer: referrer)
                guard self.downloads.contains(where: { $0.id == item.id }) else { return }
                if let finalURL {
                    request = Self.replayRequest(for: finalURL, cookies: cookies, userAgent: userAgent, referrer: referrer)
                } else {
                    request.setValue(nil, forHTTPHeaderField: "Cookie")
                }
            }
            self.replayRequests[item.id] = request
            self.resumeSessionTask(request, for: item, suggestedFilename: cleanName)
        }
        return true
    }

    /// Starts (or restarts) the URLSession transfer of `item`, from `resumeData` when given.
    private func resumeSessionTask(
        _ request: URLRequest?,
        for item: DownloadItem,
        suggestedFilename: String?,
        resumeData: Data? = nil
    ) {
        let session = (item.isPrivate || item.isDisappearing) ? privateSession : backgroundSession
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else if let request {
            task = session.downloadTask(with: request)
        } else {
            return
        }
        let record = SessionDownloadRecord(
            itemID: item.id,
            suggestedFilename: suggestedFilename,
            sourceURL: item.sourceURL,
            isPrivate: item.isPrivate,
            isDisappearing: item.isDisappearing,
            directory: (item.isPrivate || item.isDisappearing) ? "" : Self.regularDownloadsFolderName,
            createdAt: Date()
        )
        // Recorded before `resume()`, so even an instant completion finds its destination.
        registry.insert(record, taskID: task.taskIdentifier, kind: (item.isPrivate || item.isDisappearing) ? .ephemeral : .background)
        sessionTasks[item.id] = task
        progressGate.begin(item.id)
        if item.isPrivate || item.isDisappearing { beginPrivateGrace(for: task.taskIdentifier) }
        task.resume()
    }

    /// GET request equivalent to the tab's own: its cookies for `url`, its user agent and (unless downgrading
    /// from HTTPS to HTTP) the referring page's origin.
    private static func replayRequest(for url: URL, cookies: [HTTPCookie], userAgent: String?, referrer: URL?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        for (field, value) in HTTPCookie.requestHeaderFields(with: matchingCookies(for: url, in: cookies)) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let referrer, let refScheme = referrer.scheme?.lowercased(), let host = referrer.host,
           !(refScheme == "https" && url.scheme?.lowercased() == "http") {
            let port = referrer.port.map { ":\($0)" } ?? ""
            request.setValue("\(refScheme)://\(host)\(port)/", forHTTPHeaderField: "Referer")
        }
        return request
    }

    /// Refuses every redirect, so the 3xx response itself comes back to `resolveRedirects`.
    private final class RedirectStopper: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Where `url`'s redirect chain ends, walked hop by hop through `PrivacyNetwork.session` with each hop's own
    /// cookies (every GET is cancelled once its headers arrive). Nil when the chain can't be followed (network
    /// error, non-http(s) target, more than 10 hops).
    private static func resolveRedirects(from url: URL, cookies: [HTTPCookie], userAgent: String?, referrer: URL?) async -> URL? {
        let stopper = RedirectStopper()
        var current = url
        for _ in 0..<10 {
            var probe = replayRequest(for: current, cookies: cookies, userAgent: userAgent, referrer: referrer)
            probe.timeoutInterval = 20
            guard let (bytes, response) = try? await PrivacyNetwork.session.bytes(for: probe, delegate: stopper) else { return nil }
            bytes.task.cancel()
            guard let http = response as? HTTPURLResponse, (300...399).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location") else { return current }
            guard let next = URL(string: location, relativeTo: current)?.absoluteURL,
                  let scheme = next.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            current = next
        }
        return nil
    }

    /// Cookies a browser would send to `url` (domain, path, Secure and expiry rules).
    private static func matchingCookies(for url: URL, in cookies: [HTTPCookie]) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let isSecure = url.scheme?.lowercased() == "https"
        let now = Date()
        return cookies.filter { cookie in
            if let expires = cookie.expiresDate, expires < now { return false }
            if cookie.isSecure && !isSecure { return false }
            var domain = cookie.domain.lowercased()
            let isHostOnly = !domain.hasPrefix(".")
            if !isHostOnly { domain.removeFirst() }
            let domainMatches = isHostOnly ? host == domain : (host == domain || host.hasSuffix("." + domain))
            guard domainMatches else { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return path == cookiePath || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
        }
    }

    /// When each in-flight download last published progress (`systemUptime`), for throttling.
    private var lastProgressPublish: [UUID: TimeInterval] = [:]
    private static let progressPublishInterval: TimeInterval = 0.25
    private static let progressPublishStep: Double = 0.01

    /// Publishes a progress tick only if >= 250 ms passed since the last one for this item or it moved by >= 1%,
    /// so fast transfers don't re-render the downloads list on every chunk. Completion is published separately
    /// (`finish` / `completeSessionDownload`) and is never throttled.
    private func updateProgress(_ itemID: UUID, _ fraction: Double) {
        guard let idx = downloads.firstIndex(where: { $0.id == itemID }), !downloads[idx].isCompleted else { return }
        let current = downloads[idx].progress
        guard fraction != current else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - (lastProgressPublish[itemID] ?? 0)
        guard fraction >= 1
                || abs(fraction - current) >= Self.progressPublishStep
                || elapsed >= Self.progressPublishInterval else { return }
        lastProgressPublish[itemID] = now
        downloads[idx].progress = fraction
    }

    /// Records a URLSession download's result (the file is already in place when `destination` is set).
    private func completeSessionDownload(
        _ record: SessionDownloadRecord,
        taskID: Int,
        destination: URL?,
        errorMessage: String?,
        resumeData: Data? = nil
    ) {
        // A paused-then-resumed item already runs a newer task; a late report from the old one must not touch it.
        if let current = sessionTasks[record.itemID], current.taskIdentifier != taskID {
            if let destination { try? FileManager.default.removeItem(at: destination) }
            return
        }
        sessionTasks.removeValue(forKey: record.itemID)
        lastProgressPublish.removeValue(forKey: record.itemID)
        progressGate.remove(record.itemID)
        if let idx = downloads.firstIndex(where: { $0.id == record.itemID }) {
            if let destination {
                downloads[idx].destinationURL = destination
                downloads[idx].filename = destination.lastPathComponent
                downloads[idx].progress = 1.0
                downloads[idx].isCompleted = true
                downloads[idx].errorMessage = nil
                downloads[idx].isPaused = false
                downloads[idx].resumeData = nil
                replayRequests.removeValue(forKey: record.itemID)
            } else if !downloads[idx].isPaused && !downloads[idx].isCancelled {
                downloads[idx].errorMessage = errorMessage
                DiagnosticsManager.shared.recordError(
                    "Download failed: \(errorMessage ?? "unknown error")\(resumeData != nil ? " (resumable)" : "")", category: "Downloads"
                )
                if let resumeData { downloads[idx].resumeData = resumeData }
            }
        } else if let destination {
            if record.isPrivate || record.isDisappearing {
                // Ephemeral browsing ended while the file was arriving.
                try? FileManager.default.removeItem(at: destination)
            } else if downloads.contains(where: { $0.destinationURL?.standardizedFileURL == destination.standardizedFileURL }) {
                // Already listed (found in Documents/Downloads at launch).
            } else {
                // Finished after iOS relaunched Prisim: list it.
                downloads.insert(DownloadItem(
                    id: record.itemID,
                    filename: destination.lastPathComponent,
                    sourceURL: record.sourceURL,
                    destinationURL: destination,
                    progress: 1.0,
                    isCompleted: true,
                    errorMessage: nil,
                    isPrivate: false
                ), at: 0)
            }
        } else if let errorMessage {
            DiagnosticsManager.shared.recordError(
                "Download failed: \(errorMessage)\(resumeData != nil ? " (resumable)" : "")", category: "Downloads"
            )
            if !record.isPrivate && !record.isDisappearing {
                downloads.insert(DownloadItem(
                    id: record.itemID,
                    filename: DownloadManager.sanitizedFilename(
                        record.suggestedFilename ?? record.sourceURL?.lastPathComponent ?? "download"
                    ),
                    sourceURL: record.sourceURL,
                    destinationURL: nil,
                    progress: 0,
                    isCompleted: false,
                    errorMessage: errorMessage,
                    isPrivate: false,
                    isSessionDownload: true,
                    resumeData: resumeData,
                    suggestedFilename: record.suggestedFilename
                ), at: 0)
            }
        }
    }

    private func beginPrivateGrace(for taskID: Int) {
        let id = UIApplication.shared.beginBackgroundTask(withName: "Private download") { [weak self] in
            MainActor.assumeIsolated { self?.endPrivateGrace(for: taskID) }
        }
        if id != .invalid { privateGraceTasks[taskID] = id }
    }

    private func endPrivateGrace(for taskID: Int) {
        guard let id = privateGraceTasks.removeValue(forKey: taskID) else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    /// Cancels and forgets every URLSession transfer of one kind.
    private func cancelSessionTasks(_ kind: SessionDownloadRegistry.Kind) {
        for record in registry.removeAll(kind: kind).values {
            progressGate.remove(record.itemID)
            lastProgressPublish.removeValue(forKey: record.itemID)
            sessionTasks.removeValue(forKey: record.itemID)?.cancel()
        }
        if kind == .ephemeral {
            for taskID in Array(privateGraceTasks.keys) { endPrivateGrace(for: taskID) }
        }
    }

    // MARK: WebKit downloads

    /// Starts tracking a WKDownload (called when a navigation becomes a download). The destination is chosen later,
    /// in `decideDestinationUsing`, so each download is registered exactly once.
    func track(_ download: WKDownload, suggestedFilename: String, isPrivate: Bool? = nil, isDisappearing: Bool = false) {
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
            isPrivate: isPrivate,
            isDisappearing: isDisappearing
        )
        downloads.insert(item, at: 0)

        let itemID = item.id
        progressGate.begin(itemID)
        let obs = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak self, progressGate] prog, _ in
            let fraction = prog.fractionCompleted
            guard progressGate.shouldPublish(itemID, fraction: fraction) else { return }
            Task { @MainActor in
                // A stopped WebKit transfer may still have an actor task queued by KVO.
                guard let self, self.activeDownloads[key]?.id == itemID else { return }
                self.updateProgress(itemID, fraction)
            }
        }
        activeDownloads[key] = ActiveDownload(id: itemID, observation: obs, download: download, isPrivate: isPrivate, isDisappearing: isDisappearing)
        let bgID = UIApplication.shared.beginBackgroundTask(withName: "WebKit download") { [weak self] in
            MainActor.assumeIsolated {
                if let id = self?.webKitGraceTasks.removeValue(forKey: key) {
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        }
        if bgID != .invalid { webKitGraceTasks[key] = bgID }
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
        let isDisappearing = activeDownloads[key]?.isDisappearing ?? false
        let dest = DownloadFileNamer.shared.reserve(
            Self.sanitizedFilename(suggestedFilename),
            in: (isPrivate || isDisappearing) ? Self.ensuredPrivateDirectory : downloadsDirectory
        )
        if let entry = activeDownloads[key], let idx = downloads.firstIndex(where: { $0.id == entry.id }) {
            downloads[idx].destinationURL = dest
            downloads[idx].filename = dest.lastPathComponent
        }
        return dest
    }

    /// Strips path separators and control characters so a server-suggested name can't escape the Downloads folder.
    nonisolated static func sanitizedFilename(_ raw: String) -> String {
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
        if let bgID = webKitGraceTasks.removeValue(forKey: key) {
            UIApplication.shared.endBackgroundTask(bgID)
        }
        guard let entry = activeDownloads.removeValue(forKey: key),
              let idx = downloads.firstIndex(where: { $0.id == entry.id }) else { return }
        entry.observation?.invalidate()
        lastProgressPublish.removeValue(forKey: entry.id)
        progressGate.remove(entry.id)
        if let path = downloads[idx].destinationURL?.path {
            DownloadFileNamer.shared.release(path)
        }
        if let error {
            downloads[idx].errorMessage = error.localizedDescription
            let nsError = error as NSError
            DiagnosticsManager.shared.recordError(
                "WebKit download failed (\(nsError.domain) \(nsError.code)): \(error.localizedDescription)", category: "Downloads"
            )
        } else {
            downloads[idx].progress = 1.0
            downloads[idx].isCompleted = true
        }
    }

    /// Delete: stops the transfer if it's still running, deletes the file (finished or partial) and the row.
    func removeDownload(_ item: DownloadItem) {
        cancelActive { $0.id == item.id }
        if let task = sessionTasks.removeValue(forKey: item.id) {
            registry.remove(taskID: task.taskIdentifier, kind: (item.isPrivate || item.isDisappearing) ? .ephemeral : .background)
            task.cancel()
        }
        let current = downloads.first(where: { $0.id == item.id }) ?? item
        if let url = current.destinationURL {
            DownloadFileNamer.shared.release(url.path)
            try? FileManager.default.removeItem(at: url)
        }
        lastProgressPublish.removeValue(forKey: item.id)
        progressGate.remove(item.id)
        replayRequests.removeValue(forKey: item.id)
        downloads.removeAll { $0.id == item.id }
    }

    /// Stops an in-flight download (URLSession or WebKit) and removes it from the list, deleting any partial file.
    func cancelDownload(_ item: DownloadItem) {
        removeDownload(item)
    }

    /// Whether `item` is a running URLSession transfer that can be paused right now.
    func canPause(_ item: DownloadItem) -> Bool {
        item.isSessionDownload && item.isActive && !item.isPaused && sessionTasks[item.id] != nil
    }

    /// Pause: cancels the URLSession task keeping its resume data (when the server supports range requests).
    func pauseDownload(_ item: DownloadItem) {
        guard let idx = downloads.firstIndex(where: { $0.id == item.id }), downloads[idx].isActive,
              !downloads[idx].isPaused, let task = sessionTasks[item.id] else { return }
        downloads[idx].isPaused = true
        stopSessionTask(task, for: item.id, kind: (item.isPrivate || item.isDisappearing) ? .ephemeral : .background)
    }

    /// Resume a paused download: from its resume data, else from the start.
    func resumeDownload(_ item: DownloadItem) {
        guard let current = downloads.first(where: { $0.id == item.id }), current.isPaused else { return }
        restart(current)
    }

    /// Stop: cancels the transfer but keeps the row (as Cancelled) so it can be retried or deleted.
    func stopDownload(_ item: DownloadItem) {
        guard let idx = downloads.firstIndex(where: { $0.id == item.id }), downloads[idx].isActive else { return }
        downloads[idx].isCancelled = true
        downloads[idx].isPaused = false
        if let task = sessionTasks[item.id] {
            stopSessionTask(task, for: item.id, kind: (item.isPrivate || item.isDisappearing) ? .ephemeral : .background)
        } else {
            // WebKit download: cancel it and drop the partial file (it can be fetched again from its URL).
            cancelActive { $0.id == item.id }
            if let url = downloads[idx].destinationURL {
                DownloadFileNamer.shared.release(url.path)
                try? FileManager.default.removeItem(at: url)
                downloads[idx].destinationURL = nil
            }
        }
        lastProgressPublish.removeValue(forKey: item.id)
        progressGate.remove(item.id)
    }

    /// Retry a failed or cancelled download: from resume data when there is some, else from `sourceURL`.
    func retryDownload(_ item: DownloadItem) {
        guard let current = downloads.first(where: { $0.id == item.id }),
              current.isFailedOrCancelled || (current.isCompleted && current.destinationURL.map {
                  !FileManager.default.fileExists(atPath: $0.path)
              } == true),
              current.canRetry else { return }
        restart(current)
    }

    /// Cancels a URLSession task, keeping its resume data on the item. The registry record goes right away, so
    /// the task's own (cancelled) completion report is ignored and nothing about it outlives a relaunch.
    private func stopSessionTask(_ task: URLSessionDownloadTask, for itemID: UUID, kind: SessionDownloadRegistry.Kind) {
        registry.remove(taskID: task.taskIdentifier, kind: kind)
        progressGate.remove(itemID)
        sessionTasks.removeValue(forKey: itemID)
        if kind == .ephemeral { endPrivateGrace(for: task.taskIdentifier) }
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self, let data,
                      let idx = self.downloads.firstIndex(where: { $0.id == itemID }) else { return }
                self.downloads[idx].resumeData = data
            }
        })
    }

    /// Starts `item` again on URLSession, reusing its row.
    private func restart(_ item: DownloadItem) {
        guard let idx = downloads.firstIndex(where: { $0.id == item.id }) else { return }
        let resumeData = item.resumeData
        let request = replayRequests[item.id] ?? item.sourceURL.map { URLRequest(url: $0) }
        guard resumeData != nil || request != nil else { return }
        if !item.isCompleted, let url = item.destinationURL {
            // A partial file left by a WebKit download.
            DownloadFileNamer.shared.release(url.path)
            try? FileManager.default.removeItem(at: url)
        }
        var updated = downloads[idx]
        updated.isPaused = false
        updated.isCancelled = false
        updated.isCompleted = false
        updated.errorMessage = nil
        updated.resumeData = nil
        updated.destinationURL = nil
        updated.isSessionDownload = true
        if resumeData == nil { updated.progress = 0 }
        downloads[idx] = updated
        resumeSessionTask(
            request,
            for: updated,
            suggestedFilename: updated.suggestedFilename,
            resumeData: resumeData
        )
    }

    /// Cancels in-flight WebKit downloads matching `filter` and forgets them.
    private func cancelActive(where filter: (ActiveDownload) -> Bool) {
        for (key, entry) in activeDownloads where filter(entry) {
            entry.observation?.invalidate()
            progressGate.remove(entry.id)
            lastProgressPublish.removeValue(forKey: entry.id)
            activeDownloads.removeValue(forKey: key)
            if let bgID = webKitGraceTasks.removeValue(forKey: key) {
                UIApplication.shared.endBackgroundTask(bgID)
            }
            cancelledDownloads.append(entry.download)
            entry.download.cancel { _ in }
        }
        // Keep the list bounded in case WebKit never reports some cancelled downloads.
        if cancelledDownloads.count > 32 { cancelledDownloads.removeFirst(cancelledDownloads.count - 32) }
    }

    /// Ends Private Browsing for downloads: cancels private transfers and deletes their files and list entries.
    func purgeDisappearingDownloads() {
        let disappearing = downloads.filter(\.isDisappearing)
        disappearing.forEach(removeDownload)
    }

    func purgePrivateDownloads() {
        let privateItems = downloads.filter { $0.isPrivate && !$0.isDisappearing }
        privateItems.forEach(removeDownload)
        if !downloads.contains(where: \.isDisappearing) { Self.removePrivateDownloadsDirectorySync() }
    }

    /// Clear Data: cancels every download and deletes all downloaded files.
    func removeAllDownloads() {
        cancelActive { _ in true }
        cancelSessionTasks(.background)
        cancelSessionTasks(.ephemeral)
        if isBackgroundSessionCreated {
            // Also stops transfers that weren't listed yet (still being restored after a relaunch).
            let session = backgroundSession
            Task { for task in await session.allTasks { task.cancel() } }
        }
        DownloadFileNamer.shared.releaseAll()
        downloads.removeAll()
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: nil) {
            files.forEach { try? fm.removeItem(at: $0) }
        }
        Self.removePrivateDownloadsDirectorySync()
    }
}

// MARK: - WKDownloadDelegate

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

// MARK: - URLSessionDownloadDelegate (called on `sessionDelegateQueue`)

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated private static func kind(of session: URLSession) -> SessionDownloadRegistry.Kind {
        session.configuration.identifier == backgroundSessionIdentifier ? .background : .ephemeral
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0,
              let record = registry.record(taskID: downloadTask.taskIdentifier, kind: Self.kind(of: session)) else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        guard progressGate.shouldPublish(record.itemID, fraction: fraction) else { return }
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            // A resumed item can already own a newer task by the time this callback reaches the actor.
            guard self.sessionTasks[record.itemID]?.taskIdentifier == taskID else { return }
            self.updateProgress(record.itemID, fraction)
        }
    }

    /// `location` is deleted as soon as this returns, so the file is moved into place synchronously, here. This also
    /// runs when iOS relaunches Prisim for a finished background transfer: the persisted record supplies the name.
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // No record: removed, cleared or purged while in flight.
        guard let record = registry.record(taskID: downloadTask.taskIdentifier, kind: Self.kind(of: session)) else { return }

        var destination: URL?
        var errorMessage: String?
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // The body is the server's error page, not the file.
            errorMessage = "Server error (HTTP \(http.statusCode))."
        } else {
            let rawName = record.suggestedFilename
                ?? downloadTask.response?.suggestedFilename
                ?? downloadTask.originalRequest?.url?.lastPathComponent
                ?? "download"
            let directory: URL
            if record.isPrivate || record.isDisappearing {
                directory = Self.ensuredPrivateDirectory
            } else {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                directory = docs.appendingPathComponent(
                    record.directory.isEmpty ? Self.regularDownloadsFolderName : record.directory,
                    isDirectory: true
                )
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            do {
                destination = try DownloadFileNamer.shared.move(location, named: Self.sanitizedFilename(rawName), into: directory)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        // Handled: forget the task now, so nothing about it is matched again (even if Prisim is killed before
        // `didCompleteWithError` arrives) and a relaunch never lists or re-queues it.
        registry.remove(taskID: downloadTask.taskIdentifier, kind: Self.kind(of: session))
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            self.completeSessionDownload(record, taskID: taskID, destination: destination, errorMessage: errorMessage)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let kind = Self.kind(of: session)
        let taskID = task.taskIdentifier
        let record = registry.remove(taskID: taskID, kind: kind)
        var errorMessage: String?
        var resumeData: Data?
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            errorMessage = error.localizedDescription
            // A dropped connection can usually be resumed where it stopped (Retry).
            resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        }
        Task { @MainActor in
            if kind == .ephemeral { self.endPrivateGrace(for: taskID) }
            guard let record else { return }
            if let errorMessage {
                self.completeSessionDownload(
                    record, taskID: taskID, destination: nil, errorMessage: errorMessage, resumeData: resumeData
                )
            } else if self.sessionTasks[record.itemID]?.taskIdentifier == taskID {
                self.sessionTasks.removeValue(forKey: record.itemID)
            }
        }
    }

    /// Only called for the ephemeral session (background sessions follow redirects on their own, so their Cookie
    /// header is built for the end of the redirect chain up front): the copied Cookie header belongs to the
    /// original host, so it's dropped when a redirect leaves it.
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if task.originalRequest?.url?.host?.lowercased() != request.url?.host?.lowercased() {
            redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(redirected)
    }

    /// Every pending background event has been delivered (and every file moved): let iOS snapshot and suspend.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            let handler = self.backgroundEventsCompletionHandler
            self.backgroundEventsCompletionHandler = nil
            handler?()
        }
    }
}

// MARK: - Diagnostics (counts and error messages only: no file names or URLs)

extension DownloadManager {
    var diagnosticsLines: [String] {
        let completed = downloads.filter(\.isCompleted).count
        let failed = downloads.filter { !$0.isCompleted && $0.errorMessage != nil }
        let active = downloads.filter(\.isActive).count
        let paused = downloads.filter(\.isPaused).count
        let cancelled = downloads.filter(\.isCancelled).count
        var lines = [
            "Total: \(downloads.count) (completed \(completed), active \(active), paused \(paused), cancelled \(cancelled), failed \(failed.count))",
            "Private: \(downloads.filter(\.isPrivate).count), background-session: \(downloads.filter(\.isSessionDownload).count)",
        ]
        var counts: [String: Int] = [:]
        for item in failed { counts[item.errorMessage ?? "?", default: 0] += 1 }
        for (message, count) in counts.sorted(by: { $0.value > $1.value }).prefix(10) {
            lines.append("Error ×\(count): \(message)")
        }
        return lines
    }
}
