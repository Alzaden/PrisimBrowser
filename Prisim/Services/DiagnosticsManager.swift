import Foundation
import OSLog
import UIKit

/// Privacy-safe diagnostics (Settings → Diagnostics).
///
/// - Records a small in-memory ring buffer of non-sensitive app events and errors (also sent to `os.Logger`).
/// - Tracks an "active session" marker so a launch can tell whether the previous session ended unexpectedly
///   (crash, watchdog / memory kill, or a force-quit while in the foreground).
/// - Writes uncaught Objective-C exception stack traces to `Application Support/Prisim/Diagnostics/last_exception.txt`.
/// - Builds a readable `.txt` report on demand (`exportReportFile`).
///
/// - Persists every redacted event to `Application Support/Prisim/Diagnostics/events.log` (capped at ~250 KB) so
///   events survive crashes and relaunches across the 24-hour upload window.
/// - With the user's explicit opt-in (first-launch prompt or Settings), uploads the redacted report to the Prisim
///   diagnostics relay at most once every 24 hours, and sends one anonymous accepted status ping when sharing is
///   turned on. Declining sends nothing.
///
/// **Never** record browsing history, URLs, page titles, cookies, API keys or tokens here. Every message is still
/// passed through `redact(_:)`, which strips anything URL-shaped, as a second line of defence.
final class DiagnosticsManager: @unchecked Sendable {
    static let shared = DiagnosticsManager()

    static let enabledKey = "ag_diagnosticsEnabled"
    static let enabledDefault = true

    /// "accepted" / "declined" answer to "share anonymous diagnostics"; missing until the user answers.
    static let shareConsentKey = "ag_diagnosticsShareConsent"
    static let lastUploadKey = "lastDiagnosticsUploadAt"
    private static let windowStatsKey = "ag_diagnosticsWindowStats"
    private static let updatePromptStateKey = "ag_diagnosticsUpdatePromptState"
    static let relayURL = URL(string: "https://prisim-diagnostics-relay.h9xh1h28dg147gs87f1463yh.workers.dev")!
    static let uploadInterval: TimeInterval = 86_400
    private static let maxEventLogBytes = 250 * 1024
    private static let maxReportLogLines = 600

    private static let maxEvents = 200
    private static let maxOSLogEntries = 250
    private static let subsystem = "com.alzaden.prisim"

    enum Level: String, Sendable {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    struct Event: Sendable {
        let date: Date
        let level: Level
        let category: String
        let message: String
    }

    /// How the previous session ended, determined once at launch.
    enum PreviousExit {
        case clean
        case unexpected(startedAt: Date?)
        case unknown

        var description: String {
            switch self {
            case .clean: return "Clean (app was backgrounded or terminated normally)"
            case .unexpected(let started):
                let since = started.map { " (session started \(DiagnosticsManager.timestampFormatter.string(from: $0)))" } ?? ""
                return "UNEXPECTED: the previous session ended while active (crash, memory/watchdog kill, or force-quit)\(since)"
            case .unknown: return "Unknown (first launch, or diagnostics was off)"
            }
        }
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private var started = false
    private var storedPreviousExit: PreviousExit = .unknown
    /// Determined at launch on `fileQueue` (reading the session marker), so it's `.unknown` for a few milliseconds.
    var previousExit: PreviousExit {
        lock.lock(); defer { lock.unlock() }
        return storedPreviousExit
    }
    private let logger = Logger(subsystem: DiagnosticsManager.subsystem, category: "Diagnostics")
    private let osLog = OSLog(subsystem: DiagnosticsManager.subsystem, category: "Diagnostics")
    private var observers: [NSObjectProtocol] = []
    /// Serial queue for every Diagnostics file: `events.log` appends / rotation, the session marker and the
    /// launch-time marker / exception checks. Nothing here touches the disk on the main thread.
    private let fileQueue = DispatchQueue(label: "com.alzaden.prisim.diagnostics.file", qos: .utility)
    private var memorySampleTimer: Timer?
    private var isUploading = false

    /// Builds the non-sensitive subsystem snapshot for the automatic 24-hour report. Set by `BrowserView` once its
    /// managers exist (main actor only).
    var healthProvider: (@MainActor () -> SubsystemHealth)?

    private init() {}

    enum ShareConsent: String {
        case accepted, declined
    }

    var shareConsent: ShareConsent? {
        UserDefaults.standard.string(forKey: Self.shareConsentKey).flatMap(ShareConsent.init(rawValue:))
    }

    /// Share Anonymous Diagnostics is on: logging enabled and sharing accepted. Anything sent to the relay besides the
    /// one-time consent answer (24-hour reports, update-prompt telemetry) requires it.
    var isSharingAccepted: Bool { isEnabled && shareConsent == .accepted }

    var isEnabled: Bool {
        let defaults = UserDefaults.standard
        // `bool(forKey:)` also parses string values such as a `-ag_diagnosticsEnabled NO` launch argument.
        return defaults.object(forKey: Self.enabledKey) == nil ? Self.enabledDefault : defaults.bool(forKey: Self.enabledKey)
    }

    // MARK: - Paths

    static var diagnosticsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Prisim/Diagnostics", isDirectory: true)
    }

    static var lastExceptionURL: URL { diagnosticsDirectory.appendingPathComponent("last_exception.txt") }

    /// Redacted event lines, appended as they're recorded (rotated at ~250 KB).
    static var eventLogURL: URL { diagnosticsDirectory.appendingPathComponent("events.log") }

    /// Session marker: `active <unix time>` while in the foreground, `clean` after background / terminate,
    /// missing when unknown (first launch, diagnostics off, or cleared). A file rather than `UserDefaults`: a
    /// defaults write made just before the process is killed may never reach cfprefsd.
    static var sessionMarkerURL: URL { diagnosticsDirectory.appendingPathComponent("session_state") }

    // MARK: - Lifecycle

    /// Call once from `application(_:didFinishLaunchingWithOptions:)`, after `AppDefaults.register()`.
    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        NSSetUncaughtExceptionHandler(prisimUncaughtExceptionHandler)

        // Record `App launched` immediately so it always precedes `App entering foreground`.
        let launchLine = "App launched (\(Self.appVersionString), iOS \(UIDevice.current.systemVersion))"
        record(launchLine, category: "Lifecycle")

        // Off the main thread: read the previous session's marker, then (same serial queue, so in order) re-arm it.
        fileQueue.async { [weak self] in
            guard let self else { return }
            let exit: PreviousExit
            if let marker = try? String(contentsOf: Self.sessionMarkerURL, encoding: .utf8) {
                if marker.hasPrefix("active") {
                    let started = Double(marker.dropFirst("active".count).trimmingCharacters(in: .whitespaces))
                    exit = .unexpected(startedAt: started.map(Date.init(timeIntervalSince1970:)))
                } else {
                    exit = .clean
                }
            } else {
                exit = .unknown
            }
            self.lock.lock()
            self.storedPreviousExit = exit
            self.lock.unlock()
            if case .unexpected = exit {
                self.record("Previous session ended unexpectedly", level: .warning, category: "Lifecycle")
            }
            if FileManager.default.fileExists(atPath: Self.lastExceptionURL.path) {
                self.record("An uncaught exception report from an earlier session is available", level: .warning, category: "Lifecycle")
            }
            self.writeSessionMarker(active: true)
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("App entered background", category: "Lifecycle")
            self?.setSessionActive(false)
            self?.stopMemorySampling()
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSessionActive(true)
            self?.record("App entering foreground", category: "Lifecycle")
            self?.startMemorySampling()
            // Brief settle delay so filter lists finish loading before the health snapshot is taken.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await self?.autoUploadIfDue()
            }
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("App will terminate", category: "Lifecycle")
            // The process exits right after this returns: write the marker before returning.
            self?.setSessionActive(false, waitUntilWritten: true)
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateWindowStats { $0.memoryWarnings += 1 }
            self?.record("Memory warning (footprint \(Self.formatBytes(Self.memoryFootprint())))", level: .warning, category: "Lifecycle")
        })

        startMemorySampling()
    }

    // MARK: - Memory sampling (peak phys_footprint for the 24-hour window)

    /// A `task_info` call every 30 s while in the foreground (microseconds of work; no allocations to speak of).
    private func startMemorySampling() {
        let start = { [weak self] in
            guard let self, self.isEnabled, self.memorySampleTimer == nil else { return }
            self.sampleMemory()
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.sampleMemory() }
            timer.tolerance = 10
            RunLoop.main.add(timer, forMode: .common)
            self.memorySampleTimer = timer
        }
        if Thread.isMainThread { start() } else { DispatchQueue.main.async(execute: start) }
    }

    private func stopMemorySampling() {
        sampleMemory()
        memorySampleTimer?.invalidate()
        memorySampleTimer = nil
    }

    private func sampleMemory() {
        guard isEnabled else { return }
        let footprint = Self.memoryFootprint()
        guard footprint > 0 else { return }
        lock.lock()
        let peak = cachedPeakFootprint
        lock.unlock()
        guard footprint > peak else { return }
        updateWindowStats { $0.peakFootprint = max($0.peakFootprint, footprint) }
    }

    // MARK: - 24-hour window stats (persisted in UserDefaults; reset after each successful upload)

    struct WindowStats {
        var peakFootprint: Int64 = 0
        var memoryWarnings = 0
        var contentProcessTerminations = 0
        var windowStart: Date?
    }

    private var cachedPeakFootprint: Int64 = 0

    var windowStats: WindowStats {
        let dict = UserDefaults.standard.dictionary(forKey: Self.windowStatsKey) ?? [:]
        var stats = WindowStats()
        stats.peakFootprint = (dict["peakFootprint"] as? NSNumber)?.int64Value ?? 0
        stats.memoryWarnings = (dict["memoryWarnings"] as? NSNumber)?.intValue ?? 0
        stats.contentProcessTerminations = (dict["contentProcessTerminations"] as? NSNumber)?.intValue ?? 0
        stats.windowStart = (dict["windowStart"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        return stats
    }

    private func updateWindowStats(_ update: (inout WindowStats) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var stats = windowStats
        if stats.windowStart == nil { stats.windowStart = Date() }
        update(&stats)
        cachedPeakFootprint = stats.peakFootprint
        UserDefaults.standard.set([
            "peakFootprint": NSNumber(value: stats.peakFootprint),
            "memoryWarnings": NSNumber(value: stats.memoryWarnings),
            "contentProcessTerminations": NSNumber(value: stats.contentProcessTerminations),
            "windowStart": NSNumber(value: (stats.windowStart ?? Date()).timeIntervalSince1970),
        ], forKey: Self.windowStatsKey)
    }

    private func resetWindowStats() {
        lock.lock()
        cachedPeakFootprint = 0
        UserDefaults.standard.removeObject(forKey: Self.windowStatsKey)
        lock.unlock()
    }

    /// Latest in-app update prompt state ("shown 1.0.5", "update_now 1.0.5", …) for the report.
    func noteUpdatePromptState(_ state: String) {
        UserDefaults.standard.set("\(Self.redact(state)) at \(Self.timestampFormatter.string(from: Date()))", forKey: Self.updatePromptStateKey)
        record("Update prompt: \(state)", category: "Update")
    }

    /// Writes the session marker file on `fileQueue` (only while diagnostics is on; turning it off removes the
    /// marker). `waitUntilWritten` blocks until it's on disk (app termination only).
    private func setSessionActive(_ active: Bool, waitUntilWritten: Bool = false) {
        if waitUntilWritten {
            fileQueue.sync { writeSessionMarker(active: active) }
        } else {
            fileQueue.async { [weak self] in self?.writeSessionMarker(active: active) }
        }
    }

    /// Call on `fileQueue` only.
    private func writeSessionMarker(active: Bool) {
        let fm = FileManager.default
        guard isEnabled else {
            try? fm.removeItem(at: Self.sessionMarkerURL)
            return
        }
        let text = active ? "active \(Date().timeIntervalSince1970)" : "clean"
        try? fm.createDirectory(at: Self.diagnosticsDirectory, withIntermediateDirectories: true)
        try? text.write(to: Self.sessionMarkerURL, atomically: true, encoding: .utf8)
    }

    /// Settings toggle changed.
    func enabledDidChange(_ enabled: Bool) {
        if enabled {
            record("Diagnostics logging turned on", category: "Diagnostics")
            setSessionActive(true)
            startMemorySampling()
        } else {
            logger.info("Diagnostics logging turned off")
            setSessionActive(false)
            stopMemorySampling()
        }
    }

    // MARK: - Recording

    /// Records a non-sensitive event. `message` must not contain URLs, titles, cookies or keys.
    func record(_ message: String, level: Level = .info, category: String) {
        guard isEnabled else { return }
        let clean = Self.redact(message)
        let logText = "[\(category)] \(String(clean.prefix(500)))"
        let osType: OSLogType
        switch level {
        case .info: osType = .info
        case .warning: osType = .default
        case .error: osType = .error
        }
        os_log("%{public}@", log: osLog, type: osType, logText)
        let event = Event(date: Date(), level: level, category: category, message: clean)
        lock.lock()
        events.append(event)
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
        lock.unlock()
        appendToEventLog(event)
    }

    private static func line(for event: Event) -> String {
        "\(timestampFormatter.string(from: event.date)) [\(event.level.rawValue)] [\(event.category)] \(event.message)"
    }

    /// Appends one line to `events.log`; past ~250 KB the oldest half is dropped (cut at a line boundary).
    /// The line (timestamp formatting included) is built on `fileQueue`, so recording costs the caller (usually the
    /// main thread) only the redaction and the ring-buffer append.
    private func appendToEventLog(_ event: Event) {
        fileQueue.async {
            let fm = FileManager.default
            let url = Self.eventLogURL
            let line = Self.line(for: event)
            guard let data = (line.replacingOccurrences(of: "\n", with: " ") + "\n").data(using: .utf8) else { return }
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: Self.diagnosticsDirectory, withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            // The throwing APIs: the legacy `seekToEndOfFile()` / `write(_:)` raise an Objective-C exception (a crash)
            // on a full disk or an I/O error.
            let size: UInt64
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                size = try handle.offset()
            } catch {
                try? handle.close()
                return
            }
            try? handle.close()
            guard size > UInt64(Self.maxEventLogBytes),
                  let existing = try? Data(contentsOf: url) else { return }
            var tail = existing.suffix(Self.maxEventLogBytes / 2)
            if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) {
                tail = tail[tail.index(after: newline)...]
            }
            try? Data(tail).write(to: url, options: .atomic)
        }
    }

    /// The last `maxReportLogLines` lines of `events.log` (events from this and earlier sessions).
    private func persistedEventLines() -> [String] {
        fileQueue.sync {
            guard let text = try? String(contentsOf: Self.eventLogURL, encoding: .utf8) else { return [] }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(Self.maxReportLogLines)
            // Lines written by older builds went through a weaker `redact`: scrub them again before they're shared.
            return lines.map { Self.redact(String($0)) }
        }
    }

    func recordError(_ message: String, category: String) {
        record(message, level: .error, category: category)
    }

    var recentEvents: [Event] {
        lock.lock(); defer { lock.unlock() }
        return events
    }

    // MARK: - WebKit & page errors

    /// Counts for the report's "Web Compatibility" health block (counts only: never URLs or hosts).
    struct WebCounters {
        var navigationFailures = 0
        var contentProcessTerminations = 0
        var javaScriptErrors = 0
        var stylesheetsChecked = 0
        var stylesheetsRewritten = 0
        var stylesheetRulesRewritten = 0
        var stylesheetsInjected = 0
        var stylesheetsBlockedByCSP = 0
        var stylesheetFetchFailures = 0
        var stylesheetsSkipped = 0
    }

    private var webCounters = WebCounters()

    var webCompatCounters: WebCounters {
        lock.lock(); defer { lock.unlock() }
        return webCounters
    }

    private func updateCounters(_ update: (inout WebCounters) -> Void) {
        lock.lock()
        update(&webCounters)
        lock.unlock()
    }

    /// Cancellations and policy-interrupted loads (downloads, a navigation replaced by another) are normal: not logged.
    static func isRoutineNavigationError(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return true }
        // WebKitErrorFrameLoadInterruptedByPolicyChange (102), WebKitErrorPlugInWillHandleLoad (204: media).
        if error.domain == "WebKitErrorDomain" && (error.code == 102 || error.code == 204) { return true }
        return false
    }

    /// `WKNavigationDelegate` `didFail` / `didFailProvisionalNavigation`: error domain, code and a sanitized
    /// description only. `pageHost` is used to strip the host from the text, never logged.
    func recordNavigationFailure(_ error: Error, provisional: Bool, pageHost: String?) {
        guard isEnabled else { return }
        let nsError = error as NSError
        guard !Self.isRoutineNavigationError(nsError) else { return }
        updateCounters { $0.navigationFailures += 1 }
        let description = WebTextSanitizer.sanitize(nsError.localizedDescription, pageHost: pageHost, maxLength: 160)
        let kind = provisional ? "Provisional navigation failed" : "Navigation failed"
        record("\(kind): \(nsError.domain) \(nsError.code), \(description)", level: .warning, category: "WebKit")
    }

    /// `webViewWebContentProcessDidTerminate`.
    func recordContentProcessTermination(frontmost: Bool, crashesInLast30s: Int, willReload: Bool, appActive: Bool = true) {
        guard isEnabled else { return }
        updateCounters { $0.contentProcessTerminations += 1 }
        updateWindowStats { $0.contentProcessTerminations += 1 }
        sampleMemory()
        // Normal iOS background/suspension kills are expected warnings; only repeated foreground crashes are errors.
        let level: Level = (frontmost && appActive && crashesInLast30s >= 2) ? .error : .warning
        let state = appActive ? "active" : "resuming/suspended"
        record(
            "Web content process terminated (\(frontmost ? "visible" : "background") tab, \(state), \(crashesInLast30s) in 30 s, "
                + "\(willReload ? "reloading" : "not reloading"), footprint \(Self.formatBytes(Self.memoryFootprint())))",
            level: level, category: "WebKit"
        )
    }

    /// A page's uncaught error / unhandled rejection, already sanitized by `JavaScriptErrorReporter`.
    func recordJavaScriptError(_ message: String) {
        guard isEnabled else { return }
        updateCounters { $0.javaScriptErrors += 1 }
        record(WebTextSanitizer.sanitize(message, pageHost: nil, maxLength: 400), level: .warning, category: "JavaScript")
    }

    enum StylesheetCompatEvent {
        case unchanged, rewritten(rules: Int), injected, blockedByCSP, fetchFailed, skipped
    }

    /// CSS compat bridge (iOS < 16.4): counts only, for every tab type (nothing identifies a page or a sheet).
    func noteStylesheetCompat(_ event: StylesheetCompatEvent) {
        guard isEnabled else { return }
        updateCounters { counters in
            switch event {
            case .unchanged: counters.stylesheetsChecked += 1
            case .rewritten(let rules):
                counters.stylesheetsChecked += 1
                counters.stylesheetsRewritten += 1
                counters.stylesheetRulesRewritten += rules
            case .injected: counters.stylesheetsInjected += 1
            case .blockedByCSP: counters.stylesheetsBlockedByCSP += 1
            case .fetchFailed: counters.stylesheetFetchFailures += 1
            case .skipped: counters.stylesheetsSkipped += 1
            }
        }
    }

    private func webCompatLines() -> [String] {
        let c = webCompatCounters
        let windowTerminations = windowStats.contentProcessTerminations
        var lines = [
            "Pre-iOS 16.4 polyfills: \(WebCompatibility.needsPre164Compat ? "active" : "not needed (iOS 16.4+)")",
            "Set methods polyfill: \(WebCompatibility.needsSetMethods ? "active" : "not needed (iOS 17+)")",
            "Promise.withResolvers / AbortSignal.any polyfills: \(WebCompatibility.needsPre174Compat ? "active" : "not needed (iOS 17.4+)")",
            "CSS compat bridge: \(WebCompatibility.needsCSSBridge ? "active" : "not needed (iOS 17.5+)")",
            "iOS 15 polyfills: \(Self.legacyPolyfillsActive ? "active" : "not needed (iOS 16+)")",
            "Navigation failures (session): \(c.navigationFailures), web content process terminations: \(c.contentProcessTerminations) session / \(windowTerminations) window",
            "JavaScript errors recorded (session): \(c.javaScriptErrors)",
        ]
        if WebCompatibility.needsCSSBridge {
            lines.append(
                "Stylesheets rewritten: \(c.stylesheetsRewritten) of \(c.stylesheetsChecked) checked "
                    + "(\(c.stylesheetRulesRewritten) declarations; injected \(c.stylesheetsInjected), "
                    + "blocked by CSP \(c.stylesheetsBlockedByCSP), fetch failures \(c.stylesheetFetchFailures), "
                    + "skipped \(c.stylesheetsSkipped))"
            )
        }
        return lines
    }

    private static var legacyPolyfillsActive: Bool {
        if #unavailable(iOS 16.0) { return true }
        return false
    }

    // MARK: - Opt-in sharing (status ping + 24-hour auto-upload)

    /// "Share": turns diagnostics on, sends one anonymous "accepted" status ping and starts the 24-hour window
    /// (the first automatic report goes out 24 hours later, so it covers a full day of events).
    @MainActor
    func acceptSharing() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.enabledKey)
        defaults.set(ShareConsent.accepted.rawValue, forKey: Self.shareConsentKey)
        if defaults.object(forKey: Self.lastUploadKey) == nil {
            defaults.set(Date(), forKey: Self.lastUploadKey)
        }
        enabledDidChange(true)
        record("Diagnostics sharing accepted", category: "Diagnostics")
        sendStatusPing(.accepted)
    }

    /// "No Thanks": turns diagnostics off locally. Sends no network request.
    @MainActor
    func declineSharing() {
        let defaults = UserDefaults.standard
        record("Diagnostics sharing declined", category: "Diagnostics")
        defaults.set(false, forKey: Self.enabledKey)
        defaults.set(ShareConsent.declined.rawValue, forKey: Self.shareConsentKey)
        defaults.removeObject(forKey: Self.lastUploadKey)
        enabledDidChange(false)
    }

    /// App / OS identification shared by every relay payload (no identifiers, no user data).
    static var anonymousDeviceFields: [String: String] {
        let info = Bundle.main.infoDictionary
        return [
            "appVersion": info?["CFBundleShortVersionString"] as? String ?? "?",
            "build": info?["CFBundleVersion"] as? String ?? "?",
            "iosVersion": UIDevice.current.systemVersion,
            "deviceModel": deviceModelIdentifier,
        ]
    }

    private func sendStatusPing(_ consent: ShareConsent) {
        var payload = Self.anonymousDeviceFields
        payload["type"] = "diagnostics_status"
        payload["status"] = consent.rawValue
        Self.postJSON(payload)
    }

    /// The app's shared ephemeral session (`PrivacyNetwork.session`: no cookies, cache or credentials stored or sent),
    /// so relay pings, uploads and update checks don't keep a connection pool of their own. Timeouts are per request.
    static var relaySession: URLSession { PrivacyNetwork.session }
    static let relayTimeout: TimeInterval = 30

    /// Fire-and-forget JSON POST to the relay (status pings, update telemetry).
    static func postJSON(_ payload: [String: String]) {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var request = URLRequest(url: relayURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: relayTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let kind = payload["type"] ?? "ping"
        relaySession.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil || !(200..<300).contains(status) {
                DiagnosticsManager.shared.record("Relay \(kind) failed (HTTP \(status))", level: .warning, category: "Diagnostics")
            }
        }.resume()
    }

    /// On launch and every return to the foreground: when sharing was accepted, logging is on and 24 hours have
    /// passed since `lastDiagnosticsUploadAt`, uploads the redacted report. The timestamp only advances on a 2xx.
    @MainActor
    func autoUploadIfDue() async {
        let defaults = UserDefaults.standard
        var force = false
        #if DEBUG
        // `-AGForceDiagnosticsUpload YES`: upload now (still requires accepted sharing).
        force = defaults.bool(forKey: "AGForceDiagnosticsUpload")
        #endif
        guard isEnabled, shareConsent == .accepted, !isUploading, let healthProvider else { return }
        let last = defaults.object(forKey: Self.lastUploadKey) as? Date
        if let last, !force, Date().timeIntervalSince(last) < Self.uploadInterval { return }
        if last == nil, !force {
            // Accepted before a timestamp existed: start the window now.
            defaults.set(Date(), forKey: Self.lastUploadKey)
            return
        }
        isUploading = true
        defer { isUploading = false }

        switch await uploadReport(note: "Auto 24h Report", health: healthProvider()) {
        case .success(let reportBytes):
            defaults.set(Date(), forKey: Self.lastUploadKey)
            resetWindowStats()
            record("Uploaded 24-hour diagnostics report (\(reportBytes / 1024) KB)", category: "Diagnostics")
        case .failure(let message):
            record("24-hour diagnostics upload failed: \(message)", level: .warning, category: "Diagnostics")
        }
    }

    enum UploadOutcome: Sendable {
        case success(Int)
        case failure(String)
    }

    /// Sends a user-initiated issue/bug report (with optional note) to the diagnostics relay immediately.
    @MainActor
    func sendManualReport(note: String, health: SubsystemHealth) async -> UploadOutcome {
        guard !isUploading else { return .failure("A report upload is already in progress.") }
        isUploading = true
        defer { isUploading = false }

        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = trimmed.isEmpty ? "Manual Report" : String(trimmed.prefix(500))
        let result = await uploadReport(note: finalNote, health: health)
        switch result {
        case .success(let reportBytes):
            record("Sent manual issue report (\(reportBytes / 1024) KB)", category: "Diagnostics")
        case .failure(let message):
            record("Manual issue report failed: \(message)", level: .warning, category: "Diagnostics")
        }
        return result
    }

    @MainActor
    private func uploadReport(note: String, health: SubsystemHealth) async -> UploadOutcome {
        guard let fileURL = await exportReportFile(health: health, logExport: false) else {
            return .failure("Could not generate diagnostics report.")
        }
        let boundary = "PrisimBoundary-\(UUID().uuidString)"
        let safeNote = String(note.prefix(500))
        // Reading the report back, building the multipart body and deleting the temp file all run off the main thread.
        let payload = await Task.detached(priority: .utility) { () -> (body: Data, reportBytes: Int)? in
            defer { try? FileManager.default.removeItem(at: fileURL) }
            guard let report = try? Data(contentsOf: fileURL) else { return nil }
            var body = Data()
            func append(_ string: String) { body.append(Data(string.utf8)) }
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"note\"\r\n\r\n")
            append("\(safeNote)\r\n")
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n")
            append("Content-Type: text/plain; charset=utf-8\r\n\r\n")
            body.append(report)
            append("\r\n--\(boundary)--\r\n")
            return (body, report.count)
        }.value
        guard let payload else {
            return .failure("Could not read diagnostics report.")
        }

        var request = URLRequest(url: Self.relayURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        do {
            let (_, response) = try await Self.relaySession.upload(for: request, from: payload.body)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                return .success(payload.reportBytes)
            }
            return .failure("Server returned HTTP \(status)")
        } catch {
            let nsError = error as NSError
            return .failure("\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))")
        }
    }

    // MARK: - Clear

    /// Wipes the ring buffer, `Application Support/Prisim/Diagnostics/`, cached exported reports in tmp, and the
    /// session marker.
    func clearData() {
        lock.lock()
        events.removeAll()
        webCounters = WebCounters()
        lock.unlock()
        resetWindowStats()
        UserDefaults.standard.removeObject(forKey: Self.updatePromptStateKey)
        // Queued ahead of the marker re-arm below (same serial queue), so the order is preserved.
        fileQueue.async {
            let fm = FileManager.default
            try? fm.removeItem(at: Self.diagnosticsDirectory)
            let tmp = fm.temporaryDirectory
            if let files = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix("prisim-diagnostics-") && file.pathExtension == "txt" {
                    try? fm.removeItem(at: file)
                }
            }
        }
        lock.lock()
        storedPreviousExit = .unknown
        lock.unlock()
        // Re-arm the marker for the current (foreground) session so the next launch can still detect an
        // unexpected exit.
        let rearm = { [weak self] in
            guard let self, UIApplication.shared.applicationState != .background else { return }
            self.setSessionActive(true)
        }
        if Thread.isMainThread { rearm() } else { DispatchQueue.main.async(execute: rearm) }
        logger.info("Diagnostics data cleared")
    }

    // MARK: - Report

    /// Snapshot of non-sensitive subsystem state, gathered by the caller on the main actor.
    struct SubsystemHealth {
        var filterLists: [String] = []
        var customBlocklists: [String] = []
        var downloads: [String] = []
        var webExtensions: [String] = []
        var userscripts: [String] = []
        var tabs: [String] = []
    }

    /// Writes `tmp/prisim-diagnostics-<timestamp>.txt` and returns its URL.
    @MainActor
    func exportReportFile(health: SubsystemHealth, logExport: Bool = true) async -> URL? {
        let header = Self.headerLines()
        let inMemoryEvents = recentEvents
        let previous = previousExit
        let stats = windowStats
        let osLog = await Task.detached(priority: .userInitiated) { Self.recentOSLogLines() }.value
        let storage = await StorageInspector.compute()
        let persisted = await Task.detached(priority: .userInitiated) { self.persistedEventLines() }.value
        let exception = await Task.detached(priority: .userInitiated) {
            try? String(contentsOf: Self.lastExceptionURL, encoding: .utf8)
        }.value
        let eventLines = persisted.isEmpty ? inMemoryEvents.map(Self.line(for:)) : persisted

        var lines: [String] = []
        lines.append("Prisim Diagnostics Report")
        lines.append("Generated: \(Self.timestampFormatter.string(from: Date()))")
        lines.append("This report contains no browsing history, URLs, page titles, cookies or API keys.")
        lines.append("")
        lines.append("== App & Device ==")
        lines.append(contentsOf: header)
        lines.append("")
        lines.append("== Previous Session ==")
        lines.append("Exit status: \(previous.description)")
        if let exception, !exception.isEmpty {
            lines.append("Last uncaught exception:")
            lines.append(Self.redact(exception))
        } else {
            lines.append("Last uncaught exception: none recorded")
        }
        lines.append("")
        lines.append("== Diagnostics Sharing ==")
        lines.append("Share consent: \(shareConsent?.rawValue ?? "not answered")")
        if let last = UserDefaults.standard.object(forKey: Self.lastUploadKey) as? Date {
            lines.append("Window start / last upload: \(Self.timestampFormatter.string(from: last))")
        }
        lines.append("Latest update prompt: \(UserDefaults.standard.string(forKey: Self.updatePromptStateKey) ?? "none")")
        lines.append("")
        lines.append("== Tab & Memory Health ==")
        if let start = stats.windowStart {
            lines.append("Window since: \(Self.timestampFormatter.string(from: start))")
        }
        lines.append("Peak phys_footprint: \(Self.formatBytes(max(stats.peakFootprint, Self.memoryFootprint())))")
        lines.append("Memory warnings: \(stats.memoryWarnings)")
        lines.append("Web content process terminations: \(stats.contentProcessTerminations)")
        lines.append(contentsOf: health.tabs)
        lines.append("")
        lines.append("== Storage Breakdown ==")
        lines.append("Website Cache: \(StorageInspector.format(storage.websiteCache))")
        lines.append("Compiled Blocker Rules: \(StorageInspector.format(storage.compiledBlockerRules))")
        lines.append("Downloads: \(StorageInspector.format(storage.downloads))")
        lines.append("Tab Previews: \(StorageInspector.format(storage.tabPreviews))")
        lines.append("")
        lines.append("== Feature Flags ==")
        lines.append(contentsOf: Self.featureFlagLines())
        lines.append("")
        lines.append("== Subsystem Health ==")
        lines.append("Content Blocker filter lists:")
        lines.append(contentsOf: health.filterLists.map { "  " + Self.redact($0) })
        lines.append("Custom Blocklists:")
        lines.append(contentsOf: health.customBlocklists.map { "  " + Self.redact($0) })
        lines.append("Downloads:")
        lines.append(contentsOf: health.downloads.map { "  " + Self.redact($0) })
        lines.append("Web Extensions:")
        lines.append(contentsOf: health.webExtensions.map { "  " + Self.redact($0) })
        lines.append("Userscripts:")
        lines.append(contentsOf: health.userscripts.map { "  " + Self.redact($0) })
        lines.append("Web Compatibility:")
        lines.append(contentsOf: webCompatLines().map { "  " + Self.redact($0) })
        lines.append("")
        lines.append("== Recent App Events (\(eventLines.count), persisted across sessions) ==")
        if !isEnabled { lines.append("(Diagnostics logging is off: no new events are recorded.)") }
        lines.append(contentsOf: eventLines)
        lines.append("")
        lines.append("== System Log (Prisim, last 10 minutes) ==")
        lines.append(contentsOf: osLog)
        lines.append("")

        let stamp = Self.fileStampFormatter.string(from: Date())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prisim-diagnostics-\(stamp).txt")
        let reportLines = lines
        let writeError = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                try reportLines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let writeError {
            recordError("Failed to write diagnostics report: \(writeError)", category: "Diagnostics")
            return nil
        }
        if logExport { record("Exported diagnostics report", category: "Diagnostics") }
        return url
    }

    // MARK: - Report sections

    @MainActor
    private static func headerLines() -> [String] {
        let device = UIDevice.current
        return [
            "App version: \(appVersionString)",
            "Bundle ID: \(Bundle.main.bundleIdentifier ?? "?")",
            "iOS version: \(device.systemName) \(device.systemVersion)",
            "Device model: \(deviceModelIdentifier) (\(device.model))",
            "Memory (phys_footprint): \(formatBytes(memoryFootprint())) of \(formatBytes(Int64(ProcessInfo.processInfo.physicalMemory))) physical",
            "Free disk space: \(freeDiskSpace.map(formatBytes) ?? "unknown")",
            "Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")",
            "UI mode: \(uiModeDescription)",
        ]
    }

    /// The UI the user currently sees.
    static var uiModeDescription: String {
        guard #available(iOS 16.0, *) else { return "iOS 15 compat (frosted fallback)" }
        let defaults = UserDefaults.standard
        let liquidGlassOn = defaults.object(forKey: GlassSettings.liquidGlassEnabledKey) == nil
            ? GlassSettings.liquidGlassEnabledDefault
            : defaults.bool(forKey: GlassSettings.liquidGlassEnabledKey)
        if GlassSettings.supportsLiquidGlass && liquidGlassOn { return "Liquid Glass" }
        return "Frosted" + (GlassSettings.supportsLiquidGlass ? " (Liquid Glass turned off)" : " (iOS < 26)")
    }

    /// Non-sensitive switches only (no keys, endpoints, prompts or model names).
    private static let featureFlagKeys = [
        "ag_liquidGlassEnabled", "ag_bottomBarEnabled", "ag_ubolEnabled", "ag_ubolMode", "ag_blockAnnoyances",
        "ag_cookieBannerMode", "ag_disableInputAutoZoom", "ag_pullToRefresh", "ag_startupBehavior", "ag_aiEnabled",
        "ag_lockApp", "ag_lockPrivateTabs", enabledKey, shareConsentKey,
        "ag_dataSaverEnabled", "ag_dataSaverDisableJS", "ag_lowPowerModeEnabled", "ag_httpsOnly",
        "ag_proxyRelayEnabled", "ag_blockThirdPartyFonts", "ag_blockPingBeacons", "ag_allowExtensionsInPrivate",
        "ag_splitViewEnabled", ChatRetention.storageKey, AgentDefaults.dontSaveChatsKey,
    ]

    private static func featureFlagLines() -> [String] {
        let defaults = UserDefaults.standard
        return featureFlagKeys.map { key in
            guard let value = defaults.object(forKey: key) else { return "\(key): (default)" }
            switch value {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
                return "\(key): \(number.boolValue)"
            case let string as String:
                return "\(key): \(redact(String(string.prefix(40))))"
            default:
                return "\(key): \(value)"
            }
        }
    }

    /// Prisim's own unified-log entries from the last 10 minutes (other subsystems are excluded: WebKit and
    /// networking logs can mention hosts).
    private static func recentOSLogLines() -> [String] {
        guard #available(iOS 15.0, *) else { return ["(OSLogStore requires iOS 15)"] }
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return ["(System log unavailable)"]
        }
        let position = store.position(date: Date().addingTimeInterval(-600))
        // Filtering in the store (not while iterating) keeps this to well under a second.
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        guard let entries = try? store.getEntries(at: position, matching: predicate) else {
            return ["(System log unavailable)"]
        }
        var lines: [String] = []
        for case let entry as OSLogEntryLog in entries where entry.subsystem == subsystem {
            let level: String
            switch entry.level {
            case .error: level = "ERROR"
            case .fault: level = "FAULT"
            case .notice: level = "NOTICE"
            case .info: level = "INFO"
            case .debug: level = "DEBUG"
            default: level = "LOG"
            }
            let rawMessage = entry.composedMessage
            if rawMessage.contains("<compose failure") { continue }
            lines.append("\(timestampFormatter.string(from: entry.date)) [\(level)] [\(entry.category)] \(redact(rawMessage))")
        }
        if lines.isEmpty { return ["(no entries)"] }
        if lines.count > maxOSLogEntries {
            let dropped = lines.count - maxOSLogEntries
            lines = ["(\(dropped) older entries omitted)"] + lines.suffix(maxOSLogEntries)
        }
        return lines
    }

    // MARK: - Helpers

    static var appVersionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    static var deviceModelIdentifier: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "\(simulated) Simulator"
        }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static func memoryFootprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    static var freeDiskSpace: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        return nil
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    /// Patterns stripped by `redact(_:)`, in order (URLs first, so a URL's host isn't half-replaced).
    private static let redactionPatterns: [(NSRegularExpression, String)] = [
        // `scheme://…` and `www.…`
        (#"(?i)\b(?:[a-z][a-z0-9+.\-]*://|www\.)[^\s"'<>]+"#, "<url redacted>"),
        // API keys / tokens: OpenAI / Anthropic / DeepSeek / OpenRouter (`sk-…`), Google (`AIza…`), bearer tokens,
        // GitHub-style prefixed tokens and any other long opaque token.
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/\-]+=*"#, "<secret redacted>"),
        (#"\b(?:sk|pk|rk)-[A-Za-z0-9_\-]{12,}"#, "<secret redacted>"),
        (#"\bAIza[0-9A-Za-z_\-]{20,}"#, "<secret redacted>"),
        (#"\bgh[pousr]_[A-Za-z0-9]{20,}"#, "<secret redacted>"),
        (#"\b[A-Za-z0-9_\-]{40,}\b"#, "<secret redacted>"),
        // E-mail addresses.
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<email redacted>"),
        // File-system paths (download / extension file names live in them).
        (#"(?:file:)?(?:~|/(?:private|var|Users|Library|tmp|System|Applications|Developer|mobile))/[^\s"'<>]*"#,
         "<path redacted>"),
        // IPv4 addresses (LAN bridges, Ollama on the Mac).
        (#"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#, "<host redacted>"),
        // Bare host names with a common TLD or a punycode label ("example.com", "api.example.co.uk:8443/path").
        (#"(?i)\b(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)+(?:xn--[a-z0-9\-]+|com|net|org|edu|gov|mil|int|info|biz|io|dev|app|co|uk|us|ca|au|de|fr|es|it|nl|be|ch|at|se|no|dk|fi|pl|cz|ru|ua|jp|cn|kr|tw|hk|sg|in|br|mx|ar|eu|me|tv|ai|ly|gg|xyz|site|online|page|cloud|so|to|fm|news|blog|shop|store|tech|local|lan|home|internal)\b(?::\d+)?(?:/[^\s"'<>]*)?"#,
         "<host redacted>"),
        // “server.name” in Apple's localized errors (certificate / host-not-found messages quote it).
        (#"[“‘][^“”‘’\s]*\.[^“”‘’\s]+[”’]"#, "<host redacted>"),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    private static let appVersionProtectRegex = try? NSRegularExpression(
        pattern: #"App launched \(\d+(?:\.\d+){2,3}(?: \(\d+\))?"#
    )

    private static let shortVersionString = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

    /// Matches the app's short version only as a standalone token: not inside a longer dotted number, so an IPv4
    /// address such as `10.1.0.5` (which contains `1.0.5`) is not shielded from the IPv4 redaction below.
    private static let shortVersionProtectRegex: NSRegularExpression? = {
        guard !shortVersionString.isEmpty else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: shortVersionString)
        return try? NSRegularExpression(pattern: #"(?<![0-9.])"# + escaped + #"(?!\.?[0-9])"#)
    }()

    /// Removes anything URL-, host-, path-, e-mail- or key-shaped from a message,
    /// while preserving Prisim's own version strings (e.g. `1.0.4.1 (6)`).
    static func redact(_ text: String) -> String {
        var result = text
        var protectedTokens: [(placeholder: String, original: String)] = []
        let shortVersion = shortVersionString
        if let regex = shortVersionProtectRegex, result.contains(shortVersion) {
            let placeholder = "__PRISIM_VER__"
            let range = NSRange(result.startIndex..., in: result)
            let replaced = regex.stringByReplacingMatches(
                in: result, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: placeholder)
            )
            if replaced != result {
                protectedTokens.append((placeholder, shortVersion))
                result = replaced
            }
        }
        if let regex = appVersionProtectRegex {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for (idx, match) in matches.enumerated() {
                if let range = Range(match.range, in: result) {
                    let placeholder = "__PRISIM_LAUNCH_VER_\(idx)__"
                    protectedTokens.append((placeholder, String(result[range])))
                    result.replaceSubrange(range, with: placeholder)
                }
            }
        }
        for (regex, template) in redactionPatterns {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        for (placeholder, original) in protectedTokens {
            result = result.replacingOccurrences(of: placeholder, with: original)
        }
        return result
    }

    static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"
        return formatter
    }()

    private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}

/// Uncaught Objective-C exception handler: writes the name, reason and call stack to `last_exception.txt`.
/// Must not capture context (it's a C function pointer). Skipped when Diagnostics is turned off.
private func prisimUncaughtExceptionHandler(_ exception: NSException) {
    guard DiagnosticsManager.shared.isEnabled else { return }
    let text = """
    Date: \(DiagnosticsManager.timestampFormatter.string(from: Date()))
    App version: \(DiagnosticsManager.appVersionString)
    Exception: \(exception.name.rawValue)
    Reason: \(DiagnosticsManager.redact(exception.reason ?? "(none)"))
    Call stack:
    \(exception.callStackSymbols.joined(separator: "\n"))
    """
    let url = DiagnosticsManager.lastExceptionURL
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? text.write(to: url, atomically: true, encoding: .utf8)
}

// MARK: - Subsystem snapshot (shared by Settings → Export Diagnostics and the 24-hour auto-report)

extension DiagnosticsManager.SubsystemHealth {
    /// Counts, states and extension names / versions only: no tab URLs or titles, list sources or file names.
    @MainActor
    static func collect(
        tabManager: BrowserTabManager,
        contentBlocker: ContentBlockerManager,
        userscriptManager: UserscriptManager,
        downloadManager: DownloadManager
    ) -> Self {
        var health = Self()
        health.filterLists = contentBlocker.diagnosticsFilterListLines
        let custom = contentBlocker.customBlocklists
        health.customBlocklists = custom.diagnosticsLines
        health.customBlocklists.insert(
            "Status: \(custom.status.ruleCount) rules, \(custom.status.truncated) truncated, error: \(custom.status.error ?? "none")",
            at: 0
        )
        health.downloads = downloadManager.diagnosticsLines
        let extensions = WebExtensionManager.shared
        health.webExtensions = extensions.diagnosticsLines
        for item in extensions.extensions where item.isEnabled {
            let name = String(item.name.prefix(60))
            let version = item.version.isEmpty ? "?" : String(item.version.prefix(20))
            let error = extensions.loadErrors[item.id] == nil ? "" : " — load error"
            health.webExtensions.append("Enabled: \(name) v\(version)\(error)")
        }
        let scripts = userscriptManager.scripts
        health.userscripts = ["Installed: \(scripts.count) (\(scripts.filter(\.isEnabled).count) enabled)"]
        let tabs = tabManager.tabs
        let privateCount = tabs.filter(\.isPrivate).count
        let sleeping = tabs.filter(\.isSleeping).count
        health.tabs = [
            "Tabs: \(tabs.count) total, \(tabs.count - privateCount) regular, \(privateCount) private",
            "Awake: \(tabs.count - sleeping), sleeping: \(sleeping), liveTabLimit: \(BrowserTabManager.liveTabLimit)",
        ]
        return health
    }
}
