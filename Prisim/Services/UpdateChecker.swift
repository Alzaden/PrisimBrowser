import Foundation
import UIKit

/// In-app update ping: on launch and every return to the foreground (at most once every 6 hours) asks the Prisim
/// relay's `GET /update` for the latest version, falling back to the AltStore `source.json` on GitHub. A newer
/// version (and not snoozed / dismissed) is published in `pendingUpdate`, which `BrowserView` shows as an alert.
///
/// The request carries no identifiers; telemetry for the user's choice is anonymous (versions + iOS version only).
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
    nonisolated static let updateEndpoint = DiagnosticsManager.relayURL.appendingPathComponent("update")
    nonisolated static let sourceJSONURL = URL(string: "https://raw.githubusercontent.com/Alzaden/Prisim/main/source.json")!
    private static let releasesURL = URL(string: "https://github.com/Alzaden/PrisimBrowser/releases/latest")!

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

    func checkIfNeeded() async {
        let defaults = UserDefaults.standard
        let force = Self.forcePrompt
        guard !isChecking, pendingUpdate == nil else { return }
        if !force, let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < Self.checkInterval { return }
        isChecking = true
        defer { isChecking = false }

        var info = await Self.fetchFromRelay()
        if info == nil { info = await Self.fetchFromSourceJSON() }
        if info != nil { defaults.set(Date(), forKey: Self.lastCheckKey) }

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
        if defaults.string(forKey: Self.dismissedVersionKey) == info.latestVersion { return }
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
            UIApplication.shared.open(info.downloadURL ?? Self.releasesURL)
        case .remindLater:
            defaults.set(Date().addingTimeInterval(Self.snoozeInterval), forKey: Self.snoozedUntilKey)
        case .dontShowAgain:
            defaults.set(info.latestVersion, forKey: Self.dismissedVersionKey)
        }
        pendingUpdate = nil
        DiagnosticsManager.shared.noteUpdatePromptState("\(action.rawValue) \(info.latestVersion)")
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
            downloadURL: nonEmpty(json["downloadURL"]).flatMap(URL.init(string:))
        )
    }

    /// AltStore source: `apps[0].versions[0]`.
    nonisolated private static func fetchFromSourceJSON() async -> UpdateInfo? {
        guard let json = await fetchJSON(sourceJSONURL),
              let apps = json["apps"] as? [[String: Any]],
              let latest = (apps.first?["versions"] as? [[String: Any]])?.first,
              let version = nonEmpty(latest["version"]) else { return nil }
        return UpdateInfo(
            latestVersion: version,
            title: "Prisim \(version) Is Available",
            message: "A new version of Prisim is available with fixes and improvements. You're on \(currentVersion).",
            downloadURL: nonEmpty(latest["downloadURL"]).flatMap(URL.init(string:))
        )
    }

    // MARK: - Version comparison

    /// Numeric, component-wise comparison ("1.0.10" > "1.0.9", "1.1" == "1.1.0"); a leading "v" and any
    /// non-numeric suffix on a component ("5-beta") are ignored.
    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func components(_ version: String) -> [Int] {
            var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("v") { trimmed.removeFirst() }
            return trimmed.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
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
