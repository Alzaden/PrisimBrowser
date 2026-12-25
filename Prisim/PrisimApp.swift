import Combine
import SwiftUI
import UIKit

/// Drives the status bar style from SwiftUI (Safari tints it to match the page in the bottom-bar layout).
/// Read by `StatusBarHostingController.preferredStatusBarStyle`, replacing the deprecated
/// `UIApplication.setStatusBarStyle(_:animated:)`.
@MainActor
final class StatusBarStyleStore: ObservableObject {
    static let shared = StatusBarStyleStore()
    @Published var style: UIStatusBarStyle = .default
}

/// Root hosting controller whose status bar style follows `StatusBarStyleStore`.
final class StatusBarHostingController<Content: View>: UIHostingController<Content> {
    private var cancellable: AnyCancellable?

    override init(rootView: Content) {
        super.init(rootView: rootView)
        cancellable = StatusBarStyleStore.shared.$style
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                UIView.animate(withDuration: 0.25) { self?.setNeedsStatusBarAppearanceUpdate() }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var preferredStatusBarStyle: UIStatusBarStyle { StatusBarStyleStore.shared.style }
}

/// Fresh-install defaults. Registered at launch so code reading `UserDefaults` directly (not only `@AppStorage`)
/// sees the same values. Anything the user has changed, or a launch argument such as `-ag_bottomBarEnabled`,
/// takes precedence over these.
enum AppDefaults {
    static let bottomBarEnabledKey = "ag_bottomBarEnabled"
    static let appearanceKey = "ag_appearance"

    /// Address bar at the bottom (Safari's Tab Bar layout).
    static let bottomBarEnabled = true
    /// Follow the iPhone's Dark / Light Mode (users can still force Light or Dark in Settings → Appearance).
    static let appearance = AppAppearance.system

    static func register() {
        var defaults: [String: Any] = [
            bottomBarEnabledKey: bottomBarEnabled,
            appearanceKey: appearance.rawValue,
            WebsiteDarkMode.globalKey: WebsiteDarkMode.defaultEnabled,
            MayoThemeKeys.preset: MayoThemeKeys.defaultPreset.rawValue,
            WebViewHostView.pullToRefreshKey: WebViewHostView.pullToRefreshDefault,
            InputAutoZoom.storageKey: InputAutoZoom.defaultEnabled,
            DiagnosticsManager.enabledKey: DiagnosticsManager.enabledDefault,
            ChatRetention.storageKey: ChatRetention.defaultRetention.rawValue,
            AgentDefaults.dontSaveChatsKey: AgentDefaults.dontSaveChats
            // `ag_cookieBannerMode` is not registered: `ContentBlockerManager` migrates the old autoconsent switch.
        ]
        // Liquid Glass switch (iOS 26+) and the frosted-glass style.
        defaults.merge(GlassSettings.registeredDefaults) { current, _ in current }
        UserDefaults.standard.register(defaults: defaults)
    }
}

/// Home Screen Quick Actions (dynamic, so Info.plist stays untouched). Open Copied Link reads the pasteboard only
/// when the user launches Prisim with that shortcut (`BrowserView` calls `CopiedLinkOffer.takeURL()` then).
enum HomeScreenQuickAction: String, CaseIterable {
    case newTab = "prisim.quickaction.newTab"
    case newPrivateTab = "prisim.quickaction.newPrivateTab"
    case newDisappearingTab = "prisim.quickaction.newDisappearingTab"
    case openCopiedLink = "prisim.quickaction.openCopiedLink"

    private var title: String {
        switch self {
        case .newTab: return "New Tab"
        case .newPrivateTab: return "New Private Tab"
        case .newDisappearingTab: return "New Disappearing Tab"
        case .openCopiedLink: return "Open Copied Link"
        }
    }

    private var symbol: String {
        switch self {
        case .newTab: return "plus"
        case .newPrivateTab: return "hand.raised"
        case .newDisappearingTab: return "hourglass"
        case .openCopiedLink: return "link"
        }
    }

    @MainActor
    static func register() {
        UIApplication.shared.shortcutItems = allCases.map {
            UIApplicationShortcutItem(type: $0.rawValue, localizedTitle: $0.title, localizedSubtitle: nil,
                                      icon: UIApplicationShortcutIcon(systemImageName: $0.symbol), userInfo: nil)
        }
    }
}

/// Hands a Home Screen Quick Action to `BrowserView`. A cold-launch action waits here until the browser subscribes.
@MainActor
final class QuickActionRouter: ObservableObject {
    static let shared = QuickActionRouter()
    @Published var pending: HomeScreenQuickAction?

    /// Returns false for a shortcut type Prisim doesn't know (e.g. one left over from an older build).
    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard let action = HomeScreenQuickAction(rawValue: item.type) else { return false }
        pending = action
        return true
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppDefaults.register()
        // Session marker (unexpected-exit detection), uncaught-exception handler, lifecycle events.
        DiagnosticsManager.shared.start()
        // Reattach to the background download session so transfers that ran (or finished) while Prisim was
        // suspended or terminated are listed again and their files moved into Documents/Downloads.
        DownloadManager.shared.reconnectBackgroundSession()
        HomeScreenQuickAction.register()
        return true
    }

    /// iOS woke or relaunched Prisim because background downloads finished or need attention. `DownloadManager`
    /// keeps the handler and calls it on the main queue from `urlSessionDidFinishEvents(forBackgroundURLSession:)`
    /// once every event has been delivered and every file is in place.
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        DownloadManager.shared.handleEventsForBackgroundURLSession(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        // Reports shakes (Shake to Undo Close Tab).
        let window = ShakeDetectingWindow(windowScene: windowScene)
        // Follows the system Dark / Light Mode until the user picks another appearance in Settings → Customization.
        let storedAppearance = UserDefaults.standard.string(forKey: AppDefaults.appearanceKey) ?? ""
        let appearance = AppAppearance(rawValue: storedAppearance) ?? AppDefaults.appearance
        window.overrideUserInterfaceStyle = appearance.interfaceStyle
        window.rootViewController = StatusBarHostingController(rootView: BrowserView())
        window.makeKeyAndVisible()
        self.window = window
        // Cold launch from a Home Screen Quick Action.
        if let item = connectionOptions.shortcutItem { QuickActionRouter.shared.handle(item) }
    }

    /// Warm launch from a Home Screen Quick Action (Prisim was already running).
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickActionRouter.shared.handle(shortcutItem))
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        HomeScreenQuickAction.register()
    }
}

#if DEBUG || PRISIM_BENCH
import os

/// Benchmark-only timing marks (Debug builds, or a Release build with `-D PRISIM_BENCH`; never in shipping IPAs).
/// Times are measured from the kernel's process start time, so they include dyld and `main` setup. Read them with
/// `log stream --predicate 'subsystem == "com.alzaden.prisim" AND category == "Bench"'`.
enum PerfBench {
    private static let logger = Logger(subsystem: "com.alzaden.prisim", category: "Bench")
    private static var marked = Set<String>()

    /// Milliseconds since the process started.
    static var msSinceProcessStart: Int {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Int((Date().timeIntervalSince1970 - started) * 1000)
    }

    /// Logs `name` once per launch.
    @MainActor
    static func mark(_ name: String) {
        guard marked.insert(name).inserted else { return }
        logger.notice("BENCH \(name, privacy: .public) \(msSinceProcessStart) ms")
    }
}
#endif
