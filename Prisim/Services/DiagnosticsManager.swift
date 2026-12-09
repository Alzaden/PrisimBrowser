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
/// **Never** record browsing history, URLs, page titles, cookies, API keys or tokens here. Every message is still
/// passed through `redact(_:)`, which strips anything URL-shaped, as a second line of defence.
final class DiagnosticsManager: @unchecked Sendable {
    static let shared = DiagnosticsManager()

    static let enabledKey = "ag_diagnosticsEnabled"
    static let enabledDefault = true

    private static let maxEvents = 200
    private static let maxOSLogEntries = 250
    private static let subsystem = "com.alzaden.prisim"

    enum Level: String {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    struct Event {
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
    private(set) var previousExit: PreviousExit = .unknown
    private let logger = Logger(subsystem: DiagnosticsManager.subsystem, category: "Diagnostics")
    private var observers: [NSObjectProtocol] = []

    private init() {}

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

        if let marker = try? String(contentsOf: Self.sessionMarkerURL, encoding: .utf8) {
            if marker.hasPrefix("active") {
                let started = Double(marker.dropFirst("active".count).trimmingCharacters(in: .whitespaces))
                previousExit = .unexpected(startedAt: started.map(Date.init(timeIntervalSince1970:)))
            } else {
                previousExit = .clean
            }
        } else {
            previousExit = .unknown
        }

        NSSetUncaughtExceptionHandler(prisimUncaughtExceptionHandler)

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("App entered background", category: "Lifecycle")
            self?.setSessionActive(false)
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setSessionActive(true)
            self?.record("App entering foreground", category: "Lifecycle")
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("App will terminate", category: "Lifecycle")
            self?.setSessionActive(false)
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("Memory warning (footprint \(Self.formatBytes(Self.memoryFootprint())))", level: .warning, category: "Lifecycle")
        })

        if case .unexpected = previousExit {
            record("Previous session ended unexpectedly", level: .warning, category: "Lifecycle")
        }
        if FileManager.default.fileExists(atPath: Self.lastExceptionURL.path) {
            record("An uncaught exception report from an earlier session is available", level: .warning, category: "Lifecycle")
        }
        record("App launched (\(Self.appVersionString), iOS \(UIDevice.current.systemVersion))", category: "Lifecycle")
        setSessionActive(true)
    }

    /// Writes the session marker file (only while diagnostics is on; turning it off removes the marker).
    private func setSessionActive(_ active: Bool) {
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
        } else {
            logger.info("Diagnostics logging turned off")
            setSessionActive(false)
        }
    }

    // MARK: - Recording

    /// Records a non-sensitive event. `message` must not contain URLs, titles, cookies or keys.
    func record(_ message: String, level: Level = .info, category: String) {
        guard isEnabled else { return }
        let clean = Self.redact(message)
        switch level {
        case .info: logger.info("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .warning: logger.warning("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .error: logger.error("[\(category, privacy: .public)] \(clean, privacy: .public)")
        }
        lock.lock()
        events.append(Event(date: Date(), level: level, category: category, message: clean))
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
        lock.unlock()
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
    func recordContentProcessTermination(frontmost: Bool, crashesInLast30s: Int, willReload: Bool) {
        guard isEnabled else { return }
        updateCounters { $0.contentProcessTerminations += 1 }
        record(
            "Web content process terminated (\(frontmost ? "visible" : "background") tab, \(crashesInLast30s) in 30 s, "
                + "\(willReload ? "reloading" : "not reloading"), footprint \(Self.formatBytes(Self.memoryFootprint())))",
            level: .error, category: "WebKit"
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
        var lines = [
            "Pre-iOS 16.4 polyfills: \(WebCompatibility.needsPre164Compat ? "active" : "not needed (iOS 16.4+)")",
            "Set methods polyfill: \(WebCompatibility.needsSetMethods ? "active" : "not needed (iOS 17+)")",
            "Promise.withResolvers / AbortSignal.any polyfills: \(WebCompatibility.needsPre174Compat ? "active" : "not needed (iOS 17.4+)")",
            "CSS compat bridge: \(WebCompatibility.needsCSSBridge ? "active" : "not needed (iOS 17.5+)")",
            "iOS 15 polyfills: \(Self.legacyPolyfillsActive ? "active" : "not needed (iOS 16+)")",
            "Navigation failures: \(c.navigationFailures), web content process terminations: \(c.contentProcessTerminations)",
            "JavaScript errors recorded: \(c.javaScriptErrors)",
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

    // MARK: - Clear

    /// Wipes the ring buffer, `Application Support/Prisim/Diagnostics/`, cached exported reports in tmp, and the
    /// session marker.
    func clearData() {
        lock.lock()
        events.removeAll()
        webCounters = WebCounters()
        lock.unlock()
        let fm = FileManager.default
        try? fm.removeItem(at: Self.diagnosticsDirectory)
        let tmp = fm.temporaryDirectory
        if let files = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.hasPrefix("prisim-diagnostics-") && file.pathExtension == "txt" {
                try? fm.removeItem(at: file)
            }
        }
        previousExit = .unknown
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
        var tabs: [String] = []
    }

    /// Writes `tmp/prisim-diagnostics-<timestamp>.txt` and returns its URL.
    @MainActor
    func exportReportFile(health: SubsystemHealth) async -> URL? {
        let header = Self.headerLines()
        let events = recentEvents
        let previous = previousExit
        let osLog = await Task.detached(priority: .userInitiated) { Self.recentOSLogLines() }.value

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
        if let exception = try? String(contentsOf: Self.lastExceptionURL, encoding: .utf8), !exception.isEmpty {
            lines.append("Last uncaught exception:")
            lines.append(Self.redact(exception))
        } else {
            lines.append("Last uncaught exception: none recorded")
        }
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
        lines.append("Tabs:")
        lines.append(contentsOf: health.tabs.map { "  " + $0 })
        lines.append("Web Compatibility:")
        lines.append(contentsOf: webCompatLines().map { "  " + Self.redact($0) })
        lines.append("")
        lines.append("== Recent App Events (\(events.count)) ==")
        if !isEnabled { lines.append("(Diagnostics logging is off: no new events are recorded.)") }
        for event in events {
            lines.append("\(Self.timestampFormatter.string(from: event.date)) [\(event.level.rawValue)] [\(event.category)] \(event.message)")
        }
        lines.append("")
        lines.append("== System Log (Prisim, last 10 minutes) ==")
        lines.append(contentsOf: osLog)
        lines.append("")

        let stamp = Self.fileStampFormatter.string(from: Date())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prisim-diagnostics-\(stamp).txt")
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            record("Exported diagnostics report", category: "Diagnostics")
            return url
        } catch {
            recordError("Failed to write diagnostics report: \(error.localizedDescription)", category: "Diagnostics")
            return nil
        }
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
        "ag_lockApp", "ag_lockPrivateTabs", enabledKey,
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
            lines.append("\(timestampFormatter.string(from: entry.date)) [\(level)] [\(entry.category)] \(redact(entry.composedMessage))")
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

    private static let urlPattern = try? NSRegularExpression(
        pattern: #"(?i)\b(?:[a-z][a-z0-9+.\-]*://|www\.)[^\s"'<>]+"#
    )

    /// Removes anything URL-shaped (`scheme://…`, `www.…`) from a message.
    static func redact(_ text: String) -> String {
        guard let urlPattern else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return urlPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "<url redacted>")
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
