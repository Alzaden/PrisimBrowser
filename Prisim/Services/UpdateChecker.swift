import Foundation
import UIKit

/// In-app update ping: on launch and every return to the foreground (at most once every 6 hours) asks the Prisim
/// relay's `GET /update` for the latest version, falling back to the AltStore `source.json` on GitHub. A newer
/// version (and not snoozed / dismissed) is published in `pendingUpdate`, which `BrowserView` shows as an alert.
///
/// The request carries no identifiers; telemetry for the user's choice is anonymous (versions + iOS version only) and
/// is sent only when Share Anonymous Diagnostics is on.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct UpdateInfo: Equatable, Identifiable, Sendable {
        let latestVersion: String
        let title: String
        let message: String
        let downloadURL: URL?
        var id: String { latestVersion }
    }

    enum Action: String {
        case updateNow = "update_now"
        case remindLater = "remind_later"
        case dontShowAgain = "dont_show_again"
    }

    static let lastCheckKey = "lastUpdateCheckAt"
    static let snoozedUntilKey = "updatePromptSnoozedUntil"
    static let dismissedVersionKey = "dismissedUpdateVersion"
    /// Launch argument `-AGForceUpdatePrompt YES`: skip the throttle, snooze, dismissal and version check.
    static let forcePromptKey = "AGForceUpdatePrompt"

    static let checkInterval: TimeInterval = 6 * 3600
    static let snoozeInterval: TimeInterval = 86_400
    /// Failed (offline) checks back off exponentially so every foreground does not retry the 15 s requests.
    static let failureCountKey = "updateCheckFailureCount"
    static let lastAttemptKey = "lastUpdateCheckAttemptAt"
    static let offlineBackoffBase: TimeInterval = 15 * 60
    nonisolated static let updateEndpoint = DiagnosticsManager.relayURL.appendingPathComponent("update")
    nonisolated static let sourceJSONURL = URL(string: "https://raw.githubusercontent.com/Alzaden/Prisim/main/source.json")
    private static let releasesURL = URL(string: "https://github.com/Alzaden/PrisimBrowser/releases/latest")

    @Published private(set) var pendingUpdate: UpdateInfo?
    private var isChecking = false
    private var observer: NSObjectProtocol?

    private init() {}

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static var forcePrompt: Bool { UserDefaults.standard.bool(forKey: forcePromptKey) }

    /// Call once (from `BrowserView`'s launch task): checks now and on every `willEnterForeground`.
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.checkIfNeeded() }
        }
        Task { await checkIfNeeded() }
    }

    /// Exponential backoff after failed checks (offline): 15 min, 30 min, 1 h, 2 h, 4 h, then 6 h.
    static func offlineBackoff(failures: Int) -> TimeInterval {
        let exponent = min(max(failures - 1, 0), 5)
        return min(checkInterval, offlineBackoffBase * pow(2, Double(exponent)))
    }

    func checkIfNeeded() async {
        let defaults = UserDefaults.standard
        let force = Self.forcePrompt
        guard !isChecking, pendingUpdate == nil else { return }
        let now = Date()
        if !force {
            if let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
               now.timeIntervalSince(last) < Self.checkInterval { return }
            let failures = defaults.integer(forKey: Self.failureCountKey)
            if failures > 0, let lastAttempt = defaults.object(forKey: Self.lastAttemptKey) as? Date,
               now.timeIntervalSince(lastAttempt) < Self.offlineBackoff(failures: failures) { return }
        }
        isChecking = true
        defer { isChecking = false }
        defaults.set(now, forKey: Self.lastAttemptKey)

        var info = await Self.fetchFromRelay()
        if info == nil { info = await Self.fetchFromSourceJSON() }
        if info != nil {
            defaults.set(Date(), forKey: Self.lastCheckKey)
            defaults.set(0, forKey: Self.failureCountKey)
        } else {
            defaults.set(defaults.integer(forKey: Self.failureCountKey) + 1, forKey: Self.failureCountKey)
        }

        if force {
            // Visual check in the Simulator: always show something, even offline. A remote version that isn't
            // newer than this build (e.g. source.json not bumped yet) would read "1.0.3 Is Available… you're on
            // 1.0.4", so fall back to a placeholder newer version then.
            let info = info.flatMap {
                Self.isVersion($0.latestVersion, newerThan: Self.currentVersion) ? $0 : nil
            }
            let latest = info?.latestVersion ?? "99.0.0"
            pendingUpdate = UpdateInfo(
                latestVersion: latest,
                title: info?.title ?? "Prisim \(latest) Is Available",
                message: info?.message ?? "A new version of Prisim is ready with fixes and improvements.",
                downloadURL: info?.downloadURL ?? Self.releasesURL
            )
            DiagnosticsManager.shared.noteUpdatePromptState("shown \(latest) (forced)")
            return
        }

        guard let info, Self.isVersion(info.latestVersion, newerThan: Self.currentVersion) else { return }
        // "Don't Show Again" covers that version (however it's spelled: "v1.0.5", "1.0.5 ") and anything older;
        // only a newer release prompts again.
        if let dismissed = defaults.string(forKey: Self.dismissedVersionKey),
           !Self.isVersion(info.latestVersion, newerThan: dismissed) { return }
        if let snoozed = defaults.object(forKey: Self.snoozedUntilKey) as? Date, snoozed > Date() { return }
        pendingUpdate = info
        DiagnosticsManager.shared.noteUpdatePromptState("shown \(info.latestVersion)")
    }

    /// The user's choice in the update alert.
    func handle(_ action: Action) {
        guard let info = pendingUpdate else { return }
        let defaults = UserDefaults.standard
        switch action {
        case .updateNow:
            if let url = info.downloadURL ?? Self.releasesURL {
                UIApplication.shared.open(url)
            }
        case .remindLater:
            defaults.set(Date().addingTimeInterval(Self.snoozeInterval), forKey: Self.snoozedUntilKey)
        case .dontShowAgain:
            defaults.set(info.latestVersion, forKey: Self.dismissedVersionKey)
        }
        pendingUpdate = nil
        DiagnosticsManager.shared.noteUpdatePromptState("\(action.rawValue) \(info.latestVersion)")
        // Only with Share Anonymous Diagnostics on: Settings promises that otherwise nothing leaves the device.
        guard DiagnosticsManager.shared.isSharingAccepted else { return }
        DiagnosticsManager.postJSON([
            "type": "update_action",
            "action": action.rawValue,
            "currentVersion": Self.currentVersion,
            "targetVersion": info.latestVersion,
            "iosVersion": UIDevice.current.systemVersion,
        ])
    }

    // MARK: - Fetching (nonisolated: the request, decoding and parsing never run on the main actor)

    nonisolated private static func fetchJSON(_ url: URL) async -> [String: Any]? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await DiagnosticsManager.relaySession.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Only `https` download links are opened: a compromised or spoofed feed can't hand `UIApplication.open` a
    /// `tel:`, `sms:`, `itms-services:` or other app URL. Anything else falls back to the GitHub releases page.
    nonisolated private static func httpsURL(_ value: Any?) -> URL? {
        guard let string = nonEmpty(value), let url = URL(string: string),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    nonisolated private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else {
            return nil
        }
        return string
    }

    /// `{ latestVersion, title, message, downloadURL }`; `latestVersion: null` means "nothing announced".
    nonisolated private static func fetchFromRelay() async -> UpdateInfo? {
        guard let json = await fetchJSON(updateEndpoint), let version = nonEmpty(json["latestVersion"]) else { return nil }
        return UpdateInfo(
            latestVersion: version,
            title: nonEmpty(json["title"]) ?? "Prisim \(version) Is Available",
            message: nonEmpty(json["message"]) ?? "A new version of Prisim is available.",
            downloadURL: httpsURL(json["downloadURL"])
        )
    }

    /// AltStore source: `apps[0].versions[0]`.
    nonisolated private static func fetchFromSourceJSON() async -> UpdateInfo? {
        guard let sourceJSONURL, let json = await fetchJSON(sourceJSONURL),
              let apps = json["apps"] as? [[String: Any]],
              let latest = (apps.first?["versions"] as? [[String: Any]])?.first,
              let version = nonEmpty(latest["version"]) else { return nil }
        return UpdateInfo(
            latestVersion: version,
            title: "Prisim \(version) Is Available",
            message: "A new version of Prisim is available with fixes and improvements. You're on \(currentVersion).",
            downloadURL: httpsURL(latest["downloadURL"])
        )
    }

    // MARK: - Version comparison

    /// Numeric, component-wise comparison ("1.0.10" > "1.0.9", "1.1" == "1.1.0"); a leading "v", surrounding
    /// whitespace and SemVer pre-release / build metadata ("1.0.5-beta.2", "1.0.5+7") are ignored, so a pre-release
    /// is never "newer" than the release it precedes ("1.0.4-beta.2" used to read as 1.0.4.2 > 1.0.4).
    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func components(_ version: String) -> [Int] {
            var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("v") { trimmed.removeFirst() }
            if let cut = trimmed.firstIndex(where: { $0 == "-" || $0 == "+" || $0 == " " }) {
                trimmed = String(trimmed[..<cut])
            }
            // Empty components ("1..2") count as 0; ASCII digits only, at most 9 per component (no Int overflow).
            return trimmed.split(separator: ".", omittingEmptySubsequences: false).map { part in
                Int(String(part.prefix(while: { $0.isASCII && $0.isNumber }).prefix(9))) ?? 0
            }
        }
        let a = components(candidate), b = components(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}
