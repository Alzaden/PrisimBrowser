import CryptoKit
import Foundation
import UIKit
import WebKit

// MARK: - Content worlds

/// Where Prisim's own isolated helper scripts run.
///
/// Every distinct `WKContentWorld` costs WebCore a separate `DOMWrapperWorld` per frame, each with its own wrapper
/// graph (a JS wrapper for every DOM node a script touches, plus its own copy of the global object and built-ins).
/// Prisim's helpers (blocked-resource report, CSS compat bridge, on-device translation, Hide Distracting Items,
/// search prewarm, consent probe, Spark's snapshot / actions and SponsorBlock) therefore share WebKit's single
/// `.defaultClient` world, each keeping its state under one `window.__prisim` namespace object (`__prisim.translate`,
/// `__prisim.hide`, `__prisim.cssCompat`, `__prisim.agent`, `__prisim.sponsor`, …) so they can't collide.
///
/// `.page` stays reserved for what must run in the page's own JS realm (scriptlets, polyfills, anti-fingerprinting,
/// network hooks). Large third-party bundles (Dark Reader, Consent-O-Matic, autoconsent in frames) keep their own
/// named worlds: they patch built-ins and define many globals of their own.
enum PrisimContentWorld {
    static var helpers: WKContentWorld { .defaultClient }
}

// MARK: - Nil-safe WebKit accessors

/// WebKit can hand Prisim navigation actions (pop-ups, `window.open`, some cross-process navigations) whose `request`,
/// `sourceFrame` or frame `request` is nil, although the Swift overlay declares them non-optional; touching them
/// directly then traps in the bridging thunk. These read the Objective-C getters and return nil instead.
extension WKNavigationAction {
    var prisimRequest: URLRequest? {
        let getter = #selector(getter: WKNavigationAction.request)
        guard responds(to: getter), let value = perform(getter)?.takeUnretainedValue() as? NSURLRequest else { return nil }
        return value as URLRequest
    }

    var prisimSourceFrame: WKFrameInfo? {
        let getter = #selector(getter: WKNavigationAction.sourceFrame)
        guard responds(to: getter) else { return nil }
        return perform(getter)?.takeUnretainedValue() as? WKFrameInfo
    }

    /// The main-frame flag of the target frame (nil target = a new window, treated as main frame).
    var prisimTargetsMainFrame: Bool {
        targetFrame?.isMainFrame ?? true
    }
}

extension WKFrameInfo {
    var prisimRequest: URLRequest? {
        let getter = #selector(getter: WKFrameInfo.request)
        guard responds(to: getter), let value = perform(getter)?.takeUnretainedValue() as? NSURLRequest else { return nil }
        return value as URLRequest
    }
}

// MARK: - SponsorBlock (privacy-first)

/// Skips sponsor segments in YouTube videos using the community SponsorBlock database (https://sponsor.ajay.app),
/// off by default (Settings → Privacy → SponsorBlock).
///
/// Privacy: the video ID never leaves the device. Swift hashes it with SHA-256 and asks
/// `/api/skipSegments/<first 4 hex chars>` over `PrivacyNetwork.session` (ephemeral, no cookies, no cache), so the
/// server only learns a 16-bit bucket shared by thousands of videos (k-anonymity); the reply is filtered for the exact
/// video ID locally. Results are cached in memory for the session only.
///
/// In the page, a tiny capture-phase `timeupdate` listener (Prisim's helper world, `window.__prisim.sponsor`) jumps past
/// a segment and shows a small inline "Skipped sponsor · Undo" toast. Undo seeks back and won't skip that segment again.
@MainActor
enum SponsorBlock {
    static let enabledKey = "ag_sponsorBlockEnabled"
    static let defaultEnabled = false

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? defaultEnabled
    }

    struct Segment: Equatable, Sendable {
        let start: Double
        let end: Double
        let uuid: String
    }

    private static var cache: [String: [Segment]] = [:]
    private static var cacheOrder: [String] = []
    private static var inFlight: [String: Task<[Segment], Never>] = [:]

    nonisolated private static let youTubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtube-nocookie.com",
        "www.youtube-nocookie.com",
    ]

    /// The 11-character video ID of a YouTube watch / shorts / embed / live / youtu.be URL.
    nonisolated static func videoID(from url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased() else { return nil }
        var candidate: String?
        if host == "youtu.be" {
            candidate = url.pathComponents.dropFirst().first
        } else if youTubeHosts.contains(host) {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.first == "watch" {
                candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "v" })?.value
            } else if parts.count >= 2, ["shorts", "embed", "live", "v"].contains(parts[0]) {
                candidate = parts[1]
            }
        }
        guard let id = candidate, id.utf8.count == 11,
              id.utf8.allSatisfy({ isVideoIDByte($0) }) else { return nil }
        return id
    }

    nonisolated private static func isVideoIDByte(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
    }

    /// First four hex characters of SHA-256(videoID): the only thing sent to the server.
    nonisolated static func hashPrefix(for videoID: String) -> String {
        let digest = SHA256.hash(data: Data(videoID.utf8))
        return digest.prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    /// Segments for `videoID` (cached; one request per prefix bucket at a time).
    static func segments(for videoID: String) async -> [Segment] {
        if let cached = cache[videoID] { return cached }
        if let running = inFlight[videoID] { return await running.value }
        let task = Task<[Segment], Never> { await fetchSegments(videoID: videoID) }
        inFlight[videoID] = task
        let result = await task.value
        inFlight[videoID] = nil
        // Counts only: never the video ID.
        DiagnosticsManager.shared.record("SponsorBlock lookup: \(result.count) sponsor segment(s)", category: "Media")
        cache[videoID] = result
        cacheOrder.append(videoID)
        if cacheOrder.count > 64 { cache.removeValue(forKey: cacheOrder.removeFirst()) }
        return result
    }

    nonisolated private static func fetchSegments(videoID: String) async -> [Segment] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "sponsor.ajay.app"
        components.path = "/api/skipSegments/\(hashPrefix(for: videoID))"
        components.queryItems = [
            URLQueryItem(name: "categories", value: #"["sponsor"]"#),
            URLQueryItem(name: "actionTypes", value: #"["skip"]"#),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await PrivacyNetwork.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return parse(data, videoID: videoID)
    }

    /// Keeps only the exact video's sponsor segments (the bucket holds many videos).
    nonisolated static func parse(_ data: Data, videoID: String) -> [Segment] {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [Segment] = []
        for entry in entries where (entry["videoID"] as? String) == videoID {
            for raw in entry["segments"] as? [[String: Any]] ?? [] {
                guard (raw["category"] as? String ?? "sponsor") == "sponsor",
                      (raw["actionType"] as? String ?? "skip") == "skip",
                      let times = raw["segment"] as? [NSNumber], times.count == 2 else { continue }
                let start = times[0].doubleValue, end = times[1].doubleValue
                guard start.isFinite, end.isFinite, start >= 0, end - start >= 1 else { continue }
                out.append(Segment(start: start, end: end, uuid: raw["UUID"] as? String ?? "\(start)-\(end)"))
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Looks up and installs the current video's segments in the tab's page (no-op when off or not a video).
    static func refresh(in tab: BrowserTab) {
        guard isEnabled, let webView = tab.liveWebView, let id = videoID(from: webView.url) else { return }
        Task { @MainActor [weak webView] in
            let segments = await segments(for: id)
            guard let webView, videoID(from: webView.url) == id else { return }
            let payload = segments.map { ["s": $0.start, "e": $0.end, "u": $0.uuid] as [String: Any] }
            _ = try? await webView.callAsyncJavaScript(
                script, arguments: ["videoID": id, "segments": payload], in: nil, contentWorld: PrisimContentWorld.helpers
            )
        }
    }

    /// Installed once per document; later calls (YouTube's in-page navigation) only swap the segments.
    static let script = #"""
    var P = window.__prisim = window.__prisim || {};
    var S = P.sponsor;
    if (!S) {
      S = P.sponsor = { videoID: '', segs: [], undone: {}, host: null, timer: 0 };
      var currentID = function () {
        try {
          var u = new URL(location.href);
          var v = u.searchParams.get('v');
          if (v) return v;
          var m = u.pathname.match(/^\/(?:shorts|embed|live|v)\/([A-Za-z0-9_-]{11})/);
          return m ? m[1] : (u.hostname === 'youtu.be' ? u.pathname.slice(1, 12) : '');
        } catch (e) { return ''; }
      };
      var hideToast = function () {
        if (S.timer) { clearTimeout(S.timer); S.timer = 0; }
        if (S.host && S.host.parentNode) S.host.parentNode.removeChild(S.host);
      };
      var showToast = function (video, seg) {
        hideToast();
        var host = document.createElement('div');
        host.style.cssText = 'position:fixed;left:50%;bottom:84px;transform:translateX(-50%);z-index:2147483647;' +
          'pointer-events:auto;';
        var root = host.attachShadow ? host.attachShadow({ mode: 'closed' }) : host;
        var box = document.createElement('div');
        box.style.cssText = 'display:flex;align-items:center;gap:12px;padding:8px 14px;border-radius:18px;' +
          'background:rgba(28,28,30,0.86);color:#fff;font:500 13px -apple-system,system-ui,sans-serif;' +
          'box-shadow:0 4px 16px rgba(0,0,0,0.25);-webkit-backdrop-filter:blur(12px);';
        var label = document.createElement('span');
        label.textContent = 'Skipped sponsor';
        var undo = document.createElement('button');
        undo.textContent = 'Undo';
        undo.style.cssText = 'all:unset;color:#64a8ff;font-weight:600;cursor:pointer;';
        undo.addEventListener('click', function (e) {
          e.preventDefault(); e.stopPropagation();
          S.undone[seg.u] = true;
          try { video.currentTime = seg.s; } catch (err) {}
          hideToast();
        }, true);
        box.appendChild(label); box.appendChild(undo); root.appendChild(box);
        (document.body || document.documentElement).appendChild(host);
        S.host = host;
        S.timer = setTimeout(hideToast, 5000);
      };
      S.onTime = function (e) {
        var video = e.target;
        if (!video || video.tagName !== 'VIDEO' || !S.segs.length || video.paused && video.currentTime === 0) return;
        if (currentID() !== S.videoID) return;
        var t = video.currentTime;
        for (var i = 0; i < S.segs.length; i++) {
          var seg = S.segs[i];
          if (S.undone[seg.u] || t < seg.s || t >= seg.e - 0.3) continue;
          var end = isFinite(video.duration) ? Math.min(seg.e, video.duration) : seg.e;
          try { video.currentTime = end; } catch (err) { return; }
          showToast(video, seg);
          return;
        }
      };
      document.addEventListener('timeupdate', S.onTime, true);
    }
    if (S.videoID !== videoID) { S.undone = {}; }
    S.videoID = videoID;
    S.segs = segments || [];
    return S.segs.length;
    """#
}

// MARK: - Offline pages (.webarchive / PDF)

/// Page Tools → **Save Page (.webarchive)** / **Save as PDF**. The file goes to Documents/Downloads (Private tabs: the
/// temporary Private downloads folder that's wiped when Private Browsing ends), shows up in Downloads, and the Share
/// Sheet opens so it can be saved elsewhere. `.webarchive` files open offline from Downloads (`BrowserTab.openOfflineArchive`).
@MainActor
enum OfflinePageSaver {
    enum Format {
        case webArchive, pdf

        var fileExtension: String { self == .webArchive ? "webarchive" : "pdf" }
    }

    /// Posted by Downloads' "Open" button with the archive's file URL (`object`); the tab manager opens it.
    static let openArchiveNotification = Notification.Name("PrisimOpenOfflineArchive")

    static func canSave(_ tab: BrowserTab) -> Bool {
        guard let url = tab.liveWebView?.url, let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http" || scheme == "file"
    }

    static func save(_ format: Format, from tab: BrowserTab) {
        guard canSave(tab), let webView = tab.liveWebView else { return }
        let manager = tab.downloadManager ?? DownloadManager.shared
        let name = filename(title: webView.title, url: webView.url, ext: format.fileExtension)
        let source = webView.url
        let isPrivate = tab.isPrivate
        // Disappearing Tabs are created with `isPrivate == false`: their saves must still go to the temporary
        // Private folder and be purged with the tab, never land in persistent Downloads.
        let isDisappearing = tab.isDisappearing
        Task { @MainActor in
            do {
                let data: Data
                switch format {
                case .webArchive: data = try await webArchiveData(of: webView)
                case .pdf: data = try await webView.pdf(configuration: WKPDFConfiguration())
                }
                let bytes = data.count
                guard bytes <= maxSavedPageBytes else { throw PageTooLargeError(bytes: bytes) }
                // Written off the main thread; `data` is the only copy and is released once the write is done.
                let saved = try await manager.saveGeneratedFile(data, suggestedFilename: name, sourceURL: source, isPrivate: isPrivate, isDisappearing: isDisappearing)
                DiagnosticsManager.shared.record("Saved page offline (\(format.fileExtension), \(bytes / 1024) KB)", category: "Downloads")
                presentShareSheet(for: saved)
            } catch {
                DiagnosticsManager.shared.recordError("Save page offline failed: \(error.localizedDescription)", category: "Downloads")
                presentAlert(title: "Couldn't Save Page", message: error.localizedDescription)
            }
        }
    }

    /// Largest offline page (.webarchive / PDF) that is kept: 48 MB on ~3 GB devices, 96 MB elsewhere. A media-heavy
    /// page can produce an archive of hundreds of MB; writing (and later re-opening) that is a Jetsam risk.
    static let maxSavedPageBytes = BrowserTabManager.isLowMemoryDevice ? 48 * 1024 * 1024 : 96 * 1024 * 1024

    struct PageTooLargeError: LocalizedError {
        let bytes: Int
        var errorDescription: String? {
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            return String(localized: "This page is too large to save offline (\(size)).")
        }
    }

    private static func webArchiveData(of webView: WKWebView) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            webView.createWebArchiveData { continuation.resume(with: $0) }
        }
    }

    static func filename(title: String?, url: URL?, ext: String) -> String {
        var base = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = url?.host ?? "Page" }
        base = String(base.prefix(80))
        return DownloadManager.sanitizedFilename("\(base).\(ext)")
    }

    static func isWebArchive(_ url: URL?) -> Bool {
        url?.pathExtension.lowercased() == "webarchive"
    }

    // MARK: UIKit presentation

    private static var topViewController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    static func presentShareSheet(for url: URL) {
        guard let top = topViewController else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
        }
        top.present(sheet, animated: true)
    }

    static func presentAlert(title: String, message: String) {
        guard let top = topViewController else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(alert, animated: true)
    }
}

// MARK: - Time Machine & Capture Page

/// Page Tools → **Time Machine**: the Internet Archive's Wayback Machine snapshots of the current page, in a new tab.
@MainActor
enum TimeMachine {
    static func archiveURL(for pageURL: URL?) -> URL? {
        guard let pageURL, let scheme = pageURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return URL(string: "https://web.archive.org/web/*/" + pageURL.absoluteString)
    }

    static func open(for tab: BrowserTab) {
        guard let url = archiveURL(for: tab.liveWebView?.url ?? URL(string: tab.urlString)) else { return }
        tab.tabManager?.addTab(url: url, isPrivate: tab.isPrivate)
    }
}

/// Page Tools → **Capture Page**: the whole page (not just the visible part) as a PDF or a PNG image, handed to the
/// Share Sheet. Files go to a temporary folder that's emptied before each capture, so nothing accumulates.
@MainActor
enum PageCapture {
    enum Format { case pdf, png }

    /// PNG height cap (points). A taller page is cut off here: at 3x scale this is already ~30,000 px.
    static let maxSnapshotHeight: CGFloat = 10_000
    /// Upper bound on the decoded bitmap (4 bytes per pixel), so a capture never risks a Jetsam kill: ~16 M pixels
    /// (≈ 64 MB, plus the PNG encoder's working copy) on ~3 GB devices, where only `liveTabLimit` = 2 web views stay
    /// live; ~25 M pixels (≈ 100 MB) elsewhere. The snapshot is rendered at a lower scale when the page would exceed it.
    static let maxSnapshotPixels: CGFloat = BrowserTabManager.isLowMemoryDevice ? 16_000_000 : 25_000_000

    static func canCapture(_ tab: BrowserTab) -> Bool {
        OfflinePageSaver.canSave(tab)
    }

    static func capture(_ format: Format, from tab: BrowserTab) {
        guard canCapture(tab), let webView = tab.liveWebView else { return }
        let base = OfflinePageSaver.filename(title: webView.title, url: webView.url, ext: format == .pdf ? "pdf" : "png")
        Task { @MainActor in
            do {
                let data: Data
                switch format {
                case .pdf:
                    // No rect: WebKit renders the entire page content.
                    data = try await webView.pdf(configuration: WKPDFConfiguration())
                case .png:
                    data = try await pngSnapshot(of: webView)
                }
                // Writing a multi-megabyte capture is file I/O: keep it off the main thread.
                let file = try await Task.detached(priority: .userInitiated) { try writeTemporary(data, named: base) }.value
                DiagnosticsManager.shared.record("Captured page (\(format == .pdf ? "pdf" : "png"), \(data.count / 1024) KB)", category: "Downloads")
                OfflinePageSaver.presentShareSheet(for: file)
            } catch {
                DiagnosticsManager.shared.recordError("Capture page failed: \(error.localizedDescription)", category: "Downloads")
                OfflinePageSaver.presentAlert(title: String(localized: "Couldn't Capture Page"), message: error.localizedDescription)
            }
        }
    }

    private struct CaptureError: LocalizedError {
        var errorDescription: String? { String(localized: "The page couldn't be rendered as an image.") }
    }

    private static func pngSnapshot(of webView: WKWebView) async throws -> Data {
        let scrollView = webView.scrollView
        let contentSize = scrollView.contentSize
        let width = max(contentSize.width, 1)
        let height = min(max(contentSize.height, 1), maxSnapshotHeight)
        // The snapshot rect is in the web view's coordinates: map the top of the content (whatever the scroll offset).
        let rect = webView.convert(CGRect(x: 0, y: 0, width: width, height: height), from: scrollView)
        let screenScale = webView.window?.screen.scale ?? UIScreen.main.scale
        let pixels = width * height * screenScale * screenScale
        let configuration = WKSnapshotConfiguration()
        configuration.rect = rect
        configuration.afterScreenUpdates = true
        if pixels > maxSnapshotPixels {
            // `snapshotWidth` scales the whole image (height follows the rect's aspect ratio).
            configuration.snapshotWidth = NSNumber(value: Double(width * (maxSnapshotPixels / pixels).squareRoot()))
        }
        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? CaptureError())
                }
            }
        }
        // PNG-encoding tens of megapixels takes a while: off the main thread, and the bitmap is released as soon as
        // the encoder is done with it.
        let data = await Task.detached(priority: .userInitiated) { autoreleasepool { image.pngData() } }.value
        guard let data else { throw CaptureError() }
        return data
    }

    nonisolated private static func writeTemporary(_ data: Data, named name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PageCaptures", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}

extension BrowserTab {
    /// Opens a saved `.webarchive` offline in this tab. JavaScript is off for archive documents (see `decidePolicyFor`),
    /// and the base URL is the archive's own file URL, so the archived page never runs with its website's origin.
    func openOfflineArchive(_ fileURL: URL) {
        guard OfflinePageSaver.isWebArchive(fileURL),
              let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return }
        if showsFavoritesPage { showsFavoritesPage = false }
        webView.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: fileURL)
    }
}

extension DownloadManager {
    /// Writes app-generated data (an offline page) into Downloads and lists it as a finished download.
    /// The directory work and the (possibly tens of MB) write run off the main thread; only the list update is on it.
    func saveGeneratedFile(
        _ data: Data, suggestedFilename: String, sourceURL: URL?, isPrivate: Bool, isDisappearing: Bool = false
    ) async throws -> URL {
        let filename = Self.sanitizedFilename(suggestedFilename)
        let ephemeral = isPrivate || isDisappearing
        let destination = try await Task.detached(priority: .userInitiated) { () throws -> URL in
            // Private saves use the serialized creator, so the delayed launch cleanup can never delete the folder.
            let dir = ephemeral ? Self.ensuredPrivateDirectory : Self.regularDownloadsDirectory
            let destination = DownloadFileNamer.shared.reserve(filename, in: dir)
            defer { DownloadFileNamer.shared.release(destination.path) }
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUnlessOpen])
            return destination
        }.value
        downloads.insert(DownloadItem(
            filename: destination.lastPathComponent,
            sourceURL: sourceURL,
            destinationURL: destination,
            progress: 1,
            isCompleted: true,
            errorMessage: nil,
            isPrivate: isPrivate,
            isDisappearing: isDisappearing
        ), at: 0)
        return destination
    }
}
