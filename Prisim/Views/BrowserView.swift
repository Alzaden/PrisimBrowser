import Combine
import SwiftUI
import WebKit

/// Main browser shell: Safari-style chrome (top or bottom address bar), regular/private WKWebView tabs, and the AI assistant UI.
struct BrowserView: View {
    @StateObject private var tabManager = BrowserTabManager()
    // Owned here but *not observed* by this view (`UnobservedOwner` never publishes): every child that shows their
    // state observes them itself. Observing them here re-rendered the whole browser (chrome, web view host, start
    // page) on every Spark step / streamed token, speech transcript update, history write and download progress tick.
    @StateObject private var agentOwner = UnobservedOwner(AgentTakeoverController())
    @StateObject private var speechOwner = UnobservedOwner(SpeechRecognizerManager())
    @StateObject private var contentBlocker = ContentBlockerManager()
    @StateObject private var userscriptOwner = UnobservedOwner(UserscriptManager())
    @StateObject private var bookmarksOwner = UnobservedOwner(BookmarksManager())
    @StateObject private var historyOwner = UnobservedOwner(HistoryManager())
    @StateObject private var macroOwner = UnobservedOwner(PromptMacroManager())
    private var userscriptManager: UserscriptManager { userscriptOwner.object }
    private var macroManager: PromptMacroManager { macroOwner.object }
    private var siteSettingsManager: SiteSettingsManager { siteSettingsOwner.object }
    private var agentController: AgentTakeoverController { agentOwner.object }
    private var speechManager: SpeechRecognizerManager { speechOwner.object }
    private var bookmarksManager: BookmarksManager { bookmarksOwner.object }
    private var historyManager: HistoryManager { historyOwner.object }
    /// Shared with the app delegate, which hands it background-download events from iOS. Not observed (see above):
    /// Downloads, Task Manager and Settings observe it themselves.
    private let downloadManager = DownloadManager.shared
    /// Mirror of `agentController.isRunning`, the only piece of Spark state this view's layout depends on.
    @State private var agentIsRunning = false
    @StateObject private var biometricAuth = BiometricAuthManager()
    @StateObject private var siteSettingsOwner = UnobservedOwner(SiteSettingsManager())
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme

    @AppStorage("bridgeMode") private var bridgeMode: String = AgentDefaults.provider.rawValue
    @AppStorage("bridgeServerURL") private var macBridgeURL: String = AgentDefaults.macBridgeURL
    @AppStorage("cloudBridgeURL") private var cloudBridgeURL: String = AgentDefaults.cloudBridgeURL
    /// API keys and the bridge token live in the Keychain (see `SecretStore`), not in UserDefaults.
    @ObservedObject private var secrets = SecretStore.shared
    /// Fullscreen and Hide Toolbar on Scroll.
    @ObservedObject private var chrome = BrowserChromeState.shared
    @AppStorage("selectedAgentModel") private var selectedAgentModel: String = AgentDefaults.model
    @AppStorage("ag_systemPrompt") private var agentSystemPrompt: String = AgentDefaults.systemPrompt
    @AppStorage("ag_maxSteps") private var agentMaxSteps: Int = AgentDefaults.maxSteps
    @AppStorage("ag_browserUseEnabled") private var browserUseEnabled: Bool = true
    @AppStorage("ag_aiEnabled") private var aiEnabled: Bool = true
    @AppStorage(AppDefaults.bottomBarEnabledKey) private var bottomBarEnabled: Bool = AppDefaults.bottomBarEnabled
    @AppStorage(AppDefaults.appearanceKey) private var appAppearanceRaw: String = AppDefaults.appearance.rawValue

    private var effectiveChromeColorScheme: ColorScheme {
        if tabManager.activeTab.isPrivate { return .dark }
        switch AppAppearance(rawValue: appAppearanceRaw) ?? AppDefaults.appearance {
        case .dark: return .dark
        case .light: return .light
        case .system: return systemColorScheme
        }
    }
    @AppStorage("ag_lockApp") private var lockApp: Bool = false
    /// One-time "share anonymous diagnostics" alert (first launch, once any App Lock screen is unlocked), shown
    /// until the user answers Share / No Thanks (here or in Settings → Diagnostics).
    @AppStorage(DiagnosticsManager.shareConsentKey) private var diagnosticsShareConsent: String = ""
    private var diagnosticsPromptShown: Bool { DiagnosticsManager.ShareConsent(rawValue: diagnosticsShareConsent) != nil }
    @State private var showDiagnosticsPrompt = false
    /// In-app update ping (`UpdateChecker`): the alert for a newer version.
    @ObservedObject private var updateChecker = UpdateChecker.shared
    @State private var updatePrompt: UpdateChecker.UpdateInfo?
    @AppStorage("ag_lockPrivateTabs") private var lockPrivateTabs: Bool = false
    @AppStorage("ag_disableAIInPrivateTabs") private var disableAIInPrivateTabs: Bool = true
    @AppStorage(BrowsingPrefs.focusModeKey) private var focusMode = false
    @AppStorage(BrowsingPrefs.toolbarSwipeKey) private var toolbarSwipeEnabled = true
    @AppStorage(BrowsingPrefs.pinchForTabsKey) private var pinchForTabs = false
    @AppStorage(BrowsingPrefs.shakeToUndoCloseTabKey) private var shakeToUndoCloseTab = true

    private var activeBridgeURL: String {
        bridgeMode == "server" ? cloudBridgeURL : macBridgeURL
    }

    private var activeBridgeToken: String {
        bridgeMode == "server" ? secrets.value(.cloudBridgeToken) : ""
    }

    private var aiProvider: AIProvider {
        AIProvider(rawValue: bridgeMode) ?? AgentDefaults.provider
    }

    /// True when "Disable AI in Private Tabs" is on and the visible tab is private: Spark and AI
    /// translation must not read or send anything from this page.
    private var isAIBlockedForActiveTab: Bool {
        AIPrivacyGate.blocksAI(isPrivate: tabManager.activeTab.isPrivate, aiDisabledInPrivateTabs: disableAIInPrivateTabs)
    }

    private var agentConfig: AgentRunConfig {
        AgentRunConfig(
            provider: aiProvider,
            model: selectedAgentModel,
            // Includes the optional `ollamaAPIKey` for Local / Custom OpenAI (empty for keyless local servers).
            apiKey: secrets.apiKey(for: aiProvider),
            bridgeBaseURL: activeBridgeURL,
            bridgeToken: activeBridgeToken,
            systemPrompt: agentSystemPrompt,
            maxSteps: agentMaxSteps,
            browserUseEnabled: browserUseEnabled
        )
    }

    @State private var showAgentDrawer: Bool = false
    @State private var showTabSwitcher: Bool = false
    @State private var showBrowserSettings: Bool = false
    @State private var settingsInitialTab: BrowserSettingsView.SettingsTab = .customization
    /// True when Settings was opened by `-AGOpenSettingsTab <tab>`: also push Customization instead of the root list.
    @State private var settingsPushInitialTab: Bool = false
    @State private var showUserscripts: Bool = false
    @State private var showExtensions: Bool = false
    @State private var showTaskManager: Bool = false
    @State private var showBookmarks: Bool = false
    @State private var showHistory: Bool = false
    @State private var showDownloads: Bool = false
    @State private var showReadingList: Bool = false
    /// Shake to Undo Close Tab: the confirmation for reopening the last closed tab.
    @State private var showUndoCloseTab: Bool = false
    @State private var showFindInPage: Bool = false
    @State private var findQuery: String = ""
    @State private var findMatchCount: Int = 0
    @State private var findActiveIndex: Int = 0
    @State private var readerArticle: ReaderArticle? = nil
    @State private var showShareSheet: Bool = false
    @State private var showSiteSettings: Bool = false
    @State private var agentPrompt: String = ""
    @State private var findTask: Task<Void, Never>?
    @State private var findGeneration: Int = 0
    /// The tab Find in Page searched (and highlighted). Closing the bar clears that tab: it runs after the selection
    /// moved (another tab, or the other Split View pane, where the old pane's highlights stayed on screen).
    @State private var findTabID: UUID?
    /// HTTPS-Only Mode: plain-HTTP URL the user may choose to continue to after the upgrade failed.
    @State private var httpsFallbackURL: URL?
    /// Page `alert()` / `confirm()` / `prompt()` currently shown for the active tab.
    @State private var jsDialog: JSDialogRequest?
    @State private var jsDialogText: String = ""
    /// External-app URL (tel:, mailto:, app links) awaiting the user's confirmation.
    @State private var externalAppURL: URL?

    /// "Private Browsing Locked" screen: only with "Lock Private Tabs" on, a Private tab showing and no unlock yet.
    /// (With "Lock Prisim" on, the app lock screen covers everything instead.) Never shown with both settings off.
    private var isPrivateLocked: Bool {
        guard lockPrivateTabs, tabManager.activeTab.isPrivate else { return false }
        return !biometricAuth.isPrivateUnlocked
    }

    /// "Lock Prisim": every tab, the tab overview and the chrome stay hidden until Face ID / passcode succeeds.
    private var isAppLocked: Bool {
        lockApp && !biometricAuth.isAppUnlocked
    }

    /// Set when the app should ask for Face ID the next time it becomes active (launch and every return from the
    /// background). Consumed once, so a cancelled prompt (which itself flips the scene to inactive and back)
    /// doesn't re-prompt in a loop; the lock screen's Unlock button is there for retries.
    @State private var appLockPromptPending: Bool = true
    @State private var privateLockPromptPending: Bool = true
    @State private var isAppActive: Bool = UIApplication.shared.applicationState == .active

    /// Hide page content from the app switcher snapshot / screen while the app isn't active (ignoring
    /// the Face ID system sheet itself) and either App Lock or Lock Private Tabs (on a Private tab) is on.
    private var showsPrivacyCover: Bool {
        !isAppActive && !biometricAuth.isAuthenticating
            && (lockApp || (lockPrivateTabs && tabManager.activeTab.isPrivate))
    }

    /// Shows the one-time diagnostics alert once the app is active and not behind the App Lock screen.
    /// Uses `UIApplication.applicationState`: SwiftUI's `scenePhase` isn't kept current under the UIKit
    /// `UIHostingController` root (it reads `.background` at launch).
    private func presentDiagnosticsPromptIfNeeded() {
        guard !diagnosticsPromptShown, !showDiagnosticsPrompt, !isAppLocked,
              UIApplication.shared.applicationState == .active else { return }
        showDiagnosticsPrompt = true
        DiagnosticsManager.shared.record("First-launch diagnostics prompt shown", category: "Diagnostics")
    }

    /// "Share" turns diagnostics on and sends an anonymous "accepted" ping; "No Thanks" turns diagnostics off and
    /// sends a single anonymous "declined" ping.
    private func answerDiagnosticsPrompt(share: Bool) {
        if share {
            DiagnosticsManager.shared.acceptSharing()
        } else {
            DiagnosticsManager.shared.declineSharing()
        }
        UserDefaults.standard.set(true, forKey: "ag_diagnosticsPromptShown")
        contentBlocker.diagnosticsSettingDidChange()
        showDiagnosticsPrompt = false
        // The update alert waits for this one to be dismissed.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            presentUpdatePromptIfNeeded()
        }
    }

    /// The first-launch diagnostics sharing alert and the in-app update alert (a separate modifier keeps `body`'s
    /// modifier chain within the type checker's limits).
    private var diagnosticsAndUpdateAlerts: DiagnosticsAndUpdateAlerts {
        DiagnosticsAndUpdateAlerts(
            showDiagnosticsPrompt: $showDiagnosticsPrompt,
            updatePrompt: $updatePrompt,
            updateChecker: updateChecker,
            answerDiagnosticsPrompt: answerDiagnosticsPrompt(share:),
            presentUpdatePromptIfNeeded: { presentUpdatePromptIfNeeded($0) }
        )
    }

    /// Shows the update alert once nothing else is in the way (App Lock, the diagnostics prompt).
    /// `published`: the value from `$pendingUpdate` (`@Published` emits before the property itself changes).
    private func presentUpdatePromptIfNeeded(_ published: UpdateChecker.UpdateInfo? = nil) {
        guard let pending = published ?? updateChecker.pendingUpdate, updatePrompt == nil,
              !showDiagnosticsPrompt, !isAppLocked,
              diagnosticsPromptShown || UserDefaults.standard.bool(forKey: UpdateChecker.forcePromptKey),
              UIApplication.shared.applicationState == .active else { return }
        updatePrompt = pending
    }

    /// Asks for Face ID once per activation while "Lock Prisim" is on. Like the diagnostics prompt, this reads
    /// `UIApplication.applicationState` (and is re-run on `didBecomeActiveNotification`): SwiftUI's `scenePhase`
    /// isn't kept current under the UIKit `UIHostingController` root and reads `.background` on a cold launch, which
    /// left the lock screen up without ever presenting Face ID.
    private func promptAppUnlockIfNeeded() {
        guard appLockPromptPending, UIApplication.shared.applicationState == .active else { return }
        appLockPromptPending = false
        guard isAppLocked else { return }
        Task { _ = await biometricAuth.authenticate(reason: "Unlock Prisim", scope: .app) }
    }

    /// Asks for Face ID once per lock cycle when "Lock Private Tabs" is active and not hidden behind App Lock.
    private func promptPrivateUnlockIfNeeded() {
        guard privateLockPromptPending,
              !isAppLocked,
              isPrivateLocked,
              UIApplication.shared.applicationState == .active,
              !biometricAuth.isAuthenticating else { return }
        privateLockPromptPending = false
        Task { _ = await biometricAuth.authenticate(reason: "Unlock Private Browsing Tabs", scope: .privateTabs) }
    }

    /// Full-screen lock for "Lock Prisim", above the page, the chrome and Spark.
    @ViewBuilder
    private var appLockOverlay: some View {
        if isAppLocked {
            ZStack {
                Color(.systemBackground)
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 52))
                        .foregroundColor(.secondary)
                    Text("Prisim Is Locked")
                        .font(.title3.weight(.bold))
                    Text("Unlock with Face ID or your passcode to continue browsing.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    if let error = biometricAuth.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    Button {
                        Task { _ = await biometricAuth.authenticate(reason: "Unlock Prisim", scope: .app) }
                    } label: {
                        Text("Unlock")
                            .font(.headline)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(biometricAuth.isAuthenticating)
                }
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func privacyCover(_ isVisible: Bool) -> some View {
        if isVisible {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.85)
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.white.opacity(0.8))
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
    }

    @State private var bottomChromeHeight: CGFloat = 100
    /// Bottom edge kept clear of the bar on pages with an obscured bottom edge (`PageEdgeLayout.obscuresBottom`). Stays
    /// at the expanded bar's height while the bar is collapsed: following it re-laid out those pages mid-scroll.
    @State private var obscuredChromeHeight: CGFloat = 100
    /// Focus Mode's pending change of `obscuredChromeHeight`, waiting for scrolling to stop.
    @State private var obscuredChromeTask: Task<Void, Never>?
    /// Bumped by every request to open the Tab Switcher (see `showTabSwitcherAfterPreview`).
    @State private var tabSwitcherRequest = 0
    /// The Tabs button never waits longer than this for the page's preview.
    private static let tabSwitcherPreviewTimeout: TimeInterval = 0.12
    @State private var topChromeHeight: CGFloat = 104
    /// Live offsets of a tab swipe (the address capsule dragged sideways, Safari iOS 26). They change on every frame
    /// of the drag, so they live in `TabSwipeState`, which only the sliding layers observe: this view (and the whole
    /// `TopBarView`) isn't re-evaluated per frame. Owned here but not observed (`UnobservedOwner`).
    @StateObject private var tabSwipeOwner = UnobservedOwner(TabSwipeState())
    private var tabSwipe: TabSwipeState { tabSwipeOwner.object }
    /// True while a tab swipe has moved the page; flips only when a swipe starts and when it ends.
    @State private var isTabSwiping = false
    /// The active tab's `pageEdgeLayout` (iOS 26 Safari top / bottom edge treatment), mirrored from its publisher
    /// because this view doesn't observe the tab itself.
    @State private var activeEdgeLayout: PageEdgeLayout = .edgeToEdge
    /// True from a committed tab swipe until its neighbour is swapped in. A new drag in that window is ignored:
    /// the pending swap would otherwise reset the offset (and jump the page) mid-drag.
    @State private var isCommittingTabSwipe = false
    /// Width of the page area, for the tab-swipe distances.
    @State private var pageWidth: CGFloat = 390
    /// Space between the sliding page and the neighbouring tab's preview.
    private static let tabSwipeGap: CGFloat = 36
    /// Corner radius of the pages while they slide.
    private static let tabSwipeCornerRadius: CGFloat = 44
    /// Wider than tall (landscape, iPad): Split View puts its panes side by side, and its menu icon follows.
    @State private var isWideLayout: Bool = false
    /// True while the address field is being edited (bound into `TopBarView`).
    @State private var isAddressBarFocused: Bool = false
    /// Home-indicator inset, measured with the keyboard excluded (the GeometryReader's own inset includes it).
    @State private var bottomHomeInset: CGFloat = 0
    /// True after the current background transition flushed Spark and tab state. `scenePhase` and the UIKit
    /// notifications can all fire for the same transition (and `scenePhase` can lag), so persistence runs once.
    @State private var hasPersistedForBackground = false

    /// In bottom-bar mode the Safari bar only rises above the keyboard when the user is typing into our own
    /// chrome; a focused webpage input leaves it pinned at the bottom, behind the keyboard, like Safari.
    private var bottomBarRidesKeyboard: Bool {
        isAddressBarFocused || showAgentDrawer || showFindInPage
    }

    /// Single guarded background persistence path: flushes any debounced Spark chat write and saves the open
    /// regular tabs before the app can be suspended or quit.
    private func persistForBackgroundIfNeeded() {
        guard !hasPersistedForBackground else { return }
        hasPersistedForBackground = true
        agentController.flushPendingSave()
        tabManager.persistOpenTabsNow()
    }

    private func safariBar(_ part: SafariBarPart, trailingSafeInset: CGFloat = 0) -> some View {
        TopBarView(
            tab: tabManager.activeTab,
            tabManager: tabManager,
            bookmarksManager: bookmarksManager,
            historyManager: historyManager,
            tabCount: tabManager.tabs.count,
            isAgentActive: agentIsRunning || showAgentDrawer,
            isBottomBar: bottomBarEnabled,
            part: part,
            onToggleAgentDrawer: {
                Haptics.light()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showAgentDrawer.toggle()
                    if !showAgentDrawer {
                        speechManager.stopRecording()
                    }
                }
            },
            onOpenTabSwitcher: { openTabSwitcher() },
            onOpenBookmarks: { showBookmarks = true },
            onOpenHistory: { showHistory = true },
            onOpenDownloads: { showDownloads = true },
            onOpenFindInPage: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFindInPage = true
                }
            },
            onOpenReaderMode: { openReaderMode() },
            onSharePage: { showShareSheet = true },
            onOpenSiteSettings: { showSiteSettings = true },
            onOpenUserscripts: { showUserscripts = true },
            onOpenSettings: { openSettings(.customization) },
            onTranslate: { languageName in
                // Translation sends the page's text to the AI provider, so it obeys the private-tab AI switch.
                guard !isAIBlockedForActiveTab else {
                    tabManager.activeTab.translateError = "AI translation is disabled in Private tabs."
                    return
                }
                // Uses the provider/model/key currently selected for Spark (same config resolution).
                tabManager.activeTab.translateInPlace(
                    to: languageName,
                    config: agentConfig,
                    translator: agentController
                )
            },
            onNewTab: { tabManager.addTabFromUser(isPrivate: false) },
            onNewPrivateTab: { tabManager.addTabFromUser(isPrivate: true) },
            onNewDisappearingTab: { tabManager.addDisappearingTab() },
            onCloseTab: { tabManager.closeTab(tabManager.activeTab) },
            onOpenExtensions: { showExtensions = true },
            onOpenTaskManager: { showTaskManager = true },
            isCollapsed: (part == .full || part == .duoTopBar) && chromeCollapsed,
            trailingSafeInset: trailingSafeInset,
            onExpand: { chrome.expandBars() },
            onTabSwipeChanged: { dx in tabSwipeChanged(dx) },
            onTabSwipeEnded: { dx, predicted in tabSwipeEnded(dx, predicted: predicted) },
            tabSwipeState: part == .full ? tabSwipe : nil,
            onHideDistractingItems: {
                if showFindInPage { closeFindInPage() }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    HideDistractingItems.start(on: tabManager.activeTab)
                }
            },
            onOpenReadingList: { showReadingList = true },
            onReopenClosedTab: tabManager.lastClosedTab == nil ? nil : { tabManager.reopenLastClosedTab() },
            openTabsProvider: {
                let isPrivate = tabManager.activeTab.isPrivate
                return tabManager.tabs.filter { $0.isPrivate == isPrivate }.map { ($0.id, $0.title, $0.urlString) }
            },
            onSwitchToTab: { id in
                if let target = tabManager.tabs.first(where: { $0.id == id }) { tabManager.selectTab(target) }
            },
            isSplitViewActive: tabManager.isSplitViewActive,
            splitSideBySide: isWideLayout,
            onToggleSplitView: { toggleSplitView() },
            // The top layout's separate toolbar has no address field, so it doesn't share the focus state.
            isURLFocused: part == .toolbarOnly ? .constant(false) : $isAddressBarFocused
        )
    }

    private var findBar: some View {
        FindInPageBarView(
            floating: bottomBarEnabled,
            query: $findQuery,
            matchCount: findMatchCount,
            activeIndex: findActiveIndex,
            onSearch: { scheduleFindInPage() },
            onStep: { delta in stepFindInPage(delta) },
            onClose: { closeFindInPage() }
        )
    }

    /// Tabs whose web view is in the window: only the visible one, so WebKit throttles every background page
    /// (timers, animation frames, rendering). The web views themselves live on in their tabs, so switching back keeps
    /// the page and its scroll position. A tab Spark's Browser Use is driving stays mounted (hidden) until the
    /// run ends, so the run isn't throttled when the user switches away.
    private var mountedTabs: [BrowserTab] {
        let activeID = tabManager.activeTab.id
        let driven = agentIsRunning ? agentController.drivenWebView : nil
        return tabManager.tabs.filter { tab in
            if tab.id == activeID || tabManager.isInSplitPair(tab.id) { return true }
            guard let driven, let live = tab.liveWebView else { return false }
            return live === driven
        }
    }

    @ViewBuilder
    private func webViews(topInset: CGFloat, leadingInset: CGFloat = 0,
                          bottomInset: CGFloat, trailingInset: CGFloat = 0,
                          extendUnderTopEdge: Bool = false,
                          activeEdgeLayout: PageEdgeLayout = .edgeToEdge,
                          obscuredBottomInset: CGFloat? = nil) -> some View {
        if tabManager.isSplitViewActive,
           let primary = tabManager.splitPrimaryTab, let secondary = tabManager.splitSecondaryTab {
            splitWebViews(primary: primary, secondary: secondary,
                          topInset: topInset, leadingInset: leadingInset,
                          bottomInset: bottomInset, trailingInset: trailingInset,
                          extendUnderTopEdge: extendUnderTopEdge)
        } else {
            singleWebViews(topInset: topInset, leadingInset: leadingInset,
                           bottomInset: bottomInset, trailingInset: trailingInset,
                           extendUnderTopEdge: extendUnderTopEdge,
                           activeEdgeLayout: activeEdgeLayout,
                           obscuredBottomInset: obscuredBottomInset)
        }
    }

    private func webViewContainer(for tab: BrowserTab, topInset: CGFloat, leadingInset: CGFloat = 0,
                                  bottomInset: CGFloat, trailingInset: CGFloat = 0,
                                  extendUnderTopEdge: Bool = false,
                                  edgeLayout: PageEdgeLayout = .edgeToEdge,
                                  obscuredBottomInset: CGFloat? = nil,
                                  onTouchDown: (() -> Void)? = nil) -> some View {
        WebViewContainer(
            webView: tab.webView,
            topInset: topInset,
            leadingInset: leadingInset,
            bottomInset: bottomInset,
            trailingInset: trailingInset,
            extendUnderTopEdge: extendUnderTopEdge,
            obscureTop: edgeLayout.obscuresTop,
            obscureBottom: edgeLayout.obscuresBottom,
            obscuredBottomInset: obscuredBottomInset,
            onPullToRefresh: { [weak tab] in
                guard let tab else { return }
                if tab.pageError != nil {
                    tab.retryFailedLoad()
                } else if let webView = tab.liveWebView, webView.url != nil {
                    webView.reload()
                }
            },
            onPinchToTabs: pinchForTabs ? { openTabSwitcher() } : nil,
            onTouchDown: onTouchDown
        )
        .environment(\.colorScheme, tab.isPrivate ? .dark : effectiveChromeColorScheme)
    }

    /// Split View (Duo): both paired tabs on screen; touching a pane gives it the address bar and toolbar.
    private func splitWebViews(primary: BrowserTab, secondary: BrowserTab,
                               topInset: CGFloat, leadingInset: CGFloat = 0,
                               bottomInset: CGFloat, trailingInset: CGFloat = 0,
                               extendUnderTopEdge: Bool = false) -> some View {
        ZStack {
            // A tab Spark is driving outside the pair stays mounted (hidden), as in the single-tab layout.
            ForEach(mountedTabs.filter { !tabManager.isInSplitPair($0.id) }) { tab in
                webViewContainer(for: tab, topInset: topInset, leadingInset: leadingInset,
                                 bottomInset: bottomInset, trailingInset: trailingInset,
                                 extendUnderTopEdge: extendUnderTopEdge)
                    .opacity(0)
                    .allowsHitTesting(false)
            }
            SplitDuoView(
                primary: primary,
                secondary: secondary,
                focusedPane: tabManager.focusedSplitPane,
                ratio: tabManager.splitRatio,
                topInset: topInset,
                leadingInset: leadingInset,
                bottomInset: bottomInset,
                trailingInset: trailingInset,
                pane: { tab, pane, top, leading, bottom, trailing in
                    splitPane(tab, pane, topInset: top, leadingInset: leading,
                              bottomInset: bottom, trailingInset: trailing,
                              extendUnderTopEdge: extendUnderTopEdge)
                },
                onFocus: { focusSplitPane($0) },
                onRatioChange: { tabManager.splitRatio = $0 },
                onSwap: { withAnimation(.easeInOut(duration: 0.2)) { tabManager.swapSplitPanes() } },
                onReset: { withAnimation(.easeInOut(duration: 0.2)) { tabManager.resetSplitRatio() } },
                onClose: { withAnimation(.easeInOut(duration: 0.2)) { tabManager.closeSplitView() } }
            )
        }
    }

    private func splitPane(_ tab: BrowserTab, _ pane: BrowserTabManager.SplitPane,
                           topInset: CGFloat, leadingInset: CGFloat = 0,
                           bottomInset: CGFloat, trailingInset: CGFloat = 0,
                           extendUnderTopEdge: Bool = false) -> some View {
        ZStack {
            webViewContainer(for: tab, topInset: topInset, leadingInset: leadingInset,
                             bottomInset: bottomInset, trailingInset: trailingInset,
                             extendUnderTopEdge: extendUnderTopEdge) {
                // Called from UIKit's touch dispatch: defer the state change out of it, and only when it moves focus.
                guard tabManager.activeTabID != tab.id else { return }
                DispatchQueue.main.async { focusSplitPane(pane) }
            }
            WakingTabPreview(tab: tab).id(tab.id)
            // The SwiftUI overlays below are keyed by tab: Swap Panes then rebuilds them for the tab now in this slot
            // instead of reusing the other tab's (the Start Page kept the other slot's stale, much narrower layout).
            // The web view container is deliberately not keyed: two live containers for one `WKWebView` would keep
            // taking it from each other (a layout feedback loop and a blank pane after a few swaps).
            BrowserErrorPanelView(
                tab: tab,
                topInset: topInset,
                leadingInset: leadingInset,
                bottomInset: bottomInset,
                trailingInset: trailingInset
            )
                .simultaneousGesture(TapGesture().onEnded { focusSplitPane(pane) })
                .id(tab.id)
            // The Safari Start Page in a fresh pane, exactly as in a normal new tab; it leaves once a page loads.
            FavoritesStartView(
                tab: tab,
                bookmarksManager: bookmarksManager,
                historyManager: historyManager,
                trackerBlockingOn: contentBlocker.ubolEnabled,
                topInset: topInset,
                leadingInset: leadingInset,
                bottomInset: bottomInset,
                trailingInset: trailingInset,
                onOpenSettings: { openSettings(.customization) }
            )
            .simultaneousGesture(TapGesture().onEnded { focusSplitPane(pane) })
            .id(tab.id)
        }
    }

    private func focusSplitPane(_ pane: BrowserTabManager.SplitPane) {
        guard tabManager.isSplitViewActive, tabManager.focusedSplitPane != pane else { return }
        tabManager.focusSplitPane(pane)
    }

    /// Split View from the page / tabs menu: opens Duo with a new tab next to this one, or leaves it.
    private func toggleSplitView() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if tabManager.isSplitViewActive {
                tabManager.closeSplitView()
            } else {
                if showFindInPage { closeFindInPage() }
                tabManager.openSplitViewWithNewTab()
            }
        }
    }

    private func singleWebViews(topInset: CGFloat, leadingInset: CGFloat = 0,
                                bottomInset: CGFloat, trailingInset: CGFloat = 0,
                                extendUnderTopEdge: Bool = false,
                                activeEdgeLayout: PageEdgeLayout = .edgeToEdge,
                                obscuredBottomInset: CGFloat? = nil) -> some View {
        let activeID = tabManager.activeTab.id
        return ZStack {
            ForEach(mountedTabs) { tab in
                // Only the visible tab gets its sampled edge treatment; hidden (Spark-driven) tabs stay edge-to-edge.
                webViewContainer(for: tab, topInset: topInset, leadingInset: leadingInset,
                                 bottomInset: bottomInset, trailingInset: trailingInset,
                                 extendUnderTopEdge: extendUnderTopEdge,
                                 edgeLayout: tab.id == activeID ? activeEdgeLayout : .edgeToEdge,
                                 obscuredBottomInset: obscuredBottomInset)
                    .opacity(tab.id == activeID ? 1 : 0)
                    .allowsHitTesting(tab.id == activeID)
            }
            WakingTabPreview(tab: tabManager.activeTab).id(tabManager.activeTab.id)
            // Offline / failed-load panel for the visible tab, edge-to-edge with inner safe-area insets.
            BrowserErrorPanelView(
                tab: tabManager.activeTab,
                topInset: topInset,
                leadingInset: leadingInset,
                bottomInset: bottomInset,
                trailingInset: trailingInset
            )
            // Favorites start page (On App Launch > Open to Favorites) until the tab loads something.
            // Runs edge-to-edge under the floating glass bar and pads its own content.
            FavoritesStartView(
                tab: tabManager.activeTab,
                bookmarksManager: bookmarksManager,
                historyManager: historyManager,
                trackerBlockingOn: contentBlocker.ubolEnabled,
                topInset: topInset,
                leadingInset: leadingInset,
                bottomInset: bottomInset,
                trailingInset: trailingInset,
                onOpenSettings: { openSettings(.customization) }
            )
        }
    }

    /// Bars shrink while scrolling down (Hide Toolbar on Scroll), never while the user works in the chrome.
    private var chromeCollapsed: Bool {
        chrome.barsCollapsed && !showFindInPage && !isAddressBarFocused && !showAgentDrawer
    }

    // MARK: Tab swipe (drag the address capsule sideways)

    /// The previous (-1) / next (+1) tab in the visible tab's space (Private, ungrouped tabs, or its Tab Group).
    private func adjacentTab(_ step: Int) -> BrowserTab? {
        let current = tabManager.activeTab
        let siblings = tabManager.tabs(in: current.space)
        guard let index = siblings.firstIndex(where: { $0.id == current.id }) else { return nil }
        let target = index + step
        return siblings.indices.contains(target) ? siblings[target] : nil
    }

    /// A finger moving left reveals the next tab; moving right, the previous one.
    private func swipeStep(for dx: CGFloat) -> Int { dx < 0 ? 1 : -1 }

    /// iOS-style rubber band: resistance grows with distance, never passing `limit`.
    private func rubberBand(_ x: CGFloat, limit: CGFloat) -> CGFloat {
        let sign: CGFloat = x < 0 ? -1 : 1
        let d = max(limit, 1)
        return sign * (1 - 1 / (abs(x) * 0.55 / d + 1)) * d
    }

    /// The page slides faster than the thumb on the address capsule, so a short flick reveals most of the neighbour.
    private static let tabSwipeSensitivity: CGFloat = 1.75

    /// Finishing slide of a committed tab swipe. A fixed-duration ease-out (not a spring) so the page has fully
    /// arrived when the live tab is swapped in: the old 0.24 s spring was still ~3% (≈10–15 pt) short at the 0.22 s
    /// swap, so the page visibly jumped the rest of the way at the instant swap (the "stutter" on tab switch).
    private static let tabSwipeCommitDuration: Double = 0.24
    private static var tabSwipeCommitAnimation: Animation {
        .timingCurve(0.25, 0.9, 0.3, 1, duration: tabSwipeCommitDuration)
    }
    /// Swap one frame after the slide ends so it never lands on the animation's last frame.
    private static var tabSwipeSwapDelay: Double { tabSwipeCommitDuration + 1.0 / 60.0 }

    private func tabSwipeChanged(_ dx: CGFloat) {
        // Settings > Gestures > Toolbar Swipe turns the address-capsule tab swipe off.
        // Not in Split View: the slide would carry both panes, and the neighbour would only replace one of them.
        guard toolbarSwipeEnabled, !isCommittingTabSwipe, !tabManager.isSplitViewActive else { return }
        // Not laid out yet (zero width): every threshold below would be 0.
        guard pageWidth > 1 else { return }
        let scaled = dx * Self.tabSwipeSensitivity
        let step = swipeStep(for: scaled)
        let hasTarget = adjacentTab(step) != nil
        // Allow extra travel past the last tab (next direction) so the `+` New Tab preview slides in clearly.
        let isPastLastTab = step == 1 && !hasTarget
        let offset: CGFloat
        if hasTarget {
            // Never slide past the neighbour's full page.
            let limit = pageWidth + Self.tabSwipeGap
            offset = scaled < 0 ? max(scaled, -limit) : min(scaled, limit)
        } else {
            offset = rubberBand(scaled, limit: pageWidth * (isPastLastTab ? 0.58 : 0.42))
        }
        tabSwipe.set(offset: offset, capsule: 0)
        if isTabSwiping != (offset != 0) { isTabSwiping = offset != 0 }
    }

    private func tabSwipeEnded(_ rawDX: CGFloat, predicted rawPredicted: CGFloat) {
        guard toolbarSwipeEnabled || tabSwipe.offset != 0, !isCommittingTabSwipe else { return }
        guard tabSwipe.offset != 0 || !tabManager.isSplitViewActive else { return }
        guard pageWidth > 1 else {
            // Zero width: any distance would commit. Settle back instead.
            tabSwipe.set(offset: 0, capsule: 0)
            if isTabSwiping { isTabSwiping = false }
            return
        }
        let dx = rawDX * Self.tabSwipeSensitivity
        let predicted = rawPredicted * Self.tabSwipeSensitivity
        let step = swipeStep(for: dx)
        let flung = abs(predicted) > pageWidth * 0.35 && (predicted < 0) == (dx < 0)
        if let target = adjacentTab(step), abs(dx) > pageWidth * 0.28 || flung {
            let direction: CGFloat = step == 1 ? -1 : 1
            isCommittingTabSwipe = true
            // One detent tick as the swipe commits to the neighbouring tab (never during the live drag).
            Haptics.selection()
            withAnimation(Self.tabSwipeCommitAnimation) {
                tabSwipe.set(offset: direction * (pageWidth + Self.tabSwipeGap), capsule: 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.tabSwipeSwapDelay) {
                // The neighbour's preview now fills the screen: swap in its live page without animation while keeping the address bar stationary.
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    tabManager.selectTab(target)
                    tabSwipe.set(offset: 0, capsule: 0)
                    isTabSwiping = false
                }
                isCommittingTabSwipe = false
            }
            return
        }
        // Past the last tab (step == 1, no next tab): open a new tab in the current space!
        // Never create a new tab when sliding past the first tab (step == -1).
        // Thresholds are on the scaled distance; slightly higher than before so a short flick past the last tab
        // doesn't spawn a tab by accident now that the slide is 1.75x.
        if step == 1 && adjacentTab(1) == nil && (abs(dx) > 90 || (flung && dx < -50)) {
            isCommittingTabSwipe = true
            Haptics.medium()
            let currentSpace = tabManager.activeTab.space
            withAnimation(Self.tabSwipeCommitAnimation) {
                tabSwipe.set(offset: -(pageWidth + Self.tabSwipeGap), capsule: 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.tabSwipeSwapDelay) {
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    tabManager.addTabFromUser(isPrivate: currentSpace == .privateTabs, groupID: currentSpace.groupID)
                    tabSwipe.set(offset: 0, capsule: 0)
                    isTabSwiping = false
                }
                isCommittingTabSwipe = false
            }
            return
        }
        withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
            tabSwipe.set(offset: 0, capsule: 0)
            isTabSwiping = false
        }
    }

    /// The neighbouring tab's preview, sliding in beside the page during a tab swipe. A Start Page neighbour is the
    /// real Start Page with the live page's insets, so nothing pops in (tiles, sections) when it becomes the active tab.
    private func tabSwipeNeighbor(topInset: CGFloat, leadingInset: CGFloat,
                                  bottomInset: CGFloat, trailingInset: CGFloat) -> some View {
        TabSwipeNeighborLayer(
            state: tabSwipe,
            spacing: pageWidth + Self.tabSwipeGap,
            cornerRadius: Self.tabSwipeCornerRadius,
            neighbor: { dx in adjacentTab(swipeStep(for: dx)) },
            startPage: { tab in
                FavoritesStartView(
                    tab: tab,
                    bookmarksManager: bookmarksManager,
                    historyManager: historyManager,
                    trackerBlockingOn: contentBlocker.ubolEnabled,
                    topInset: topInset,
                    leadingInset: leadingInset,
                    bottomInset: bottomInset,
                    trailingInset: trailingInset,
                    onOpenSettings: { openSettings(.customization) }
                )
            }
        )
    }

    /// Focus Mode: once the bars collapse, the compact address strip goes too (only the page shows).
    private var chromeHiddenForFocus: Bool {
        chromeCollapsed && focusMode
    }

    @ViewBuilder
    private var compactAddressBar: some View {
        if !focusMode {
            CompactAddressBar(tab: tabManager.activeTab) { chrome.expandBars() }
        }
    }

    /// Toolbar Swipe: a horizontal swipe across the address bar / toolbar switches to the neighbouring tab.
    private var toolbarSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard toolbarSwipeEnabled, !isAddressBarFocused else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 70, abs(dx) > abs(dy) * 2 else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    tabManager.selectAdjacentTab(offset: dx < 0 ? 1 : -1)
                }
            }
    }

    private func openTabSwitcher() {
        // Light tap for the Tabs button; a pull-up on the address bar already fired a medium one (coalesced).
        Haptics.light()
        // Grab a fresh preview of the current page before the overview covers it. In Split View the other pane
        // never leaves the screen (which is when a tab normally gets its preview), so it's captured here too.
        if tabManager.isSplitViewActive,
           let other = [tabManager.splitPrimaryTab, tabManager.splitSecondaryTab]
               .compactMap({ $0 }).first(where: { $0.id != tabManager.activeTabID }) {
            other.captureSnapshot()
        }
        showTabSwitcherAfterPreview()
    }

    /// Opens the Tab Switcher once the active page's preview is captured, or after a short timeout: a hung page answers
    /// late or never, and the Tabs button must not feel dead meanwhile (its card then updates when the preview arrives).
    private func showTabSwitcherAfterPreview() {
        tabSwitcherRequest += 1
        let request = tabSwitcherRequest
        // Only the first of the two opens it: a late one must not reopen a switcher the user already closed.
        let open = {
            guard tabSwitcherRequest == request else { return }
            tabSwitcherRequest += 1
            showTabSwitcher = true
        }
        tabManager.activeTab.captureSnapshot { open() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tabSwitcherPreviewTimeout) { open() }
    }

    /// Follows the bar's height for pages with an obscured bottom edge, except while it's collapsed. Focus Mode hides the
    /// whole bar, so the page does get that space, once scrolling has stopped.
    private func updateObscuredChromeHeight(_ height: CGFloat) {
        obscuredChromeTask?.cancel()
        obscuredChromeTask = nil
        guard chromeCollapsed else {
            if obscuredChromeHeight != height { obscuredChromeHeight = height }
            return
        }
        guard chromeHiddenForFocus else { return }
        obscuredChromeTask = Task { @MainActor in
            while let scrollView = tabManager.activeTab.liveWebView?.scrollView,
                  scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
                guard (try? await Task.sleep(nanoseconds: 150_000_000)) != nil else { return }
            }
            guard !Task.isCancelled, chromeHiddenForFocus else { return }
            obscuredChromeHeight = height
        }
    }

    /// "Open Copied Link" banner, shown only while the address bar is focused (never floating during normal browsing).
    private func copiedLinkBar(floating: Bool) -> some View {
        CopiedLinkBarView(hidden: !isAddressBarFocused || showTabSwitcher || isAppLocked || isPrivateLocked,
                          floating: floating,
                          onOpen: openCopiedLink)
    }

    /// Opens the copied link in a new tab of the current kind: Private stays Private, a Disappearing tab opens a new
    /// Disappearing tab (no history / session writes either way), otherwise a normal tab.
    private func openCopiedLink() {
        guard let url = CopiedLinkOffer.shared.takeURL() else { return }
        Haptics.light()
        let active = tabManager.activeTab
        if active.isDisappearing {
            tabManager.openInDisappearingTab(url)
        } else {
            tabManager.openTab(url: url, isPrivate: active.isPrivate, openedBy: nil)
        }
    }

    /// Home Screen Quick Action. Open Copied Link reads the pasteboard here only, because the user chose it.
    private func performQuickAction(_ action: HomeScreenQuickAction) {
        // On a cold launch this can run before the launch `.task` has started.
        installTabConfigurator()
        showTabSwitcher = false
        switch action {
        case .newTab:
            tabManager.addTabFromUser(isPrivate: false)
        case .newPrivateTab:
            tabManager.addTabFromUser(isPrivate: true)
        case .newDisappearingTab:
            tabManager.addDisappearingTab()
        case .openCopiedLink:
            if let url = CopiedLinkOffer.shared.takeURL() {
                tabManager.openTab(url: url, isPrivate: false, openedBy: nil)
            } else {
                tabManager.addTabFromUser(isPrivate: false)
            }
        }
    }

    /// Bookmarks / Favorites: the current tab, or a new one with Open Bookmarks in New Tab.
    private func openLibraryURL(_ urlString: String) {
        let active = tabManager.activeTab
        if BrowsingPrefs.openBookmarksInNewTab, !active.showsFavoritesPage, !active.urlString.isEmpty,
           let url = URL(string: urlString), url.scheme != nil {
            tabManager.openTab(url: url, isPrivate: active.isPrivate, openedBy: active)
        } else {
            active.navigate(to: urlString)
        }
    }

    /// Reading List: the saved offline copy (or the live page), in this tab or a new one.
    private func openReadingItem(_ item: ReadingListItem, offline: Bool) {
        let archive = offline ? ReadingListManager.shared.archiveURL(for: item) : nil
        let active = tabManager.activeTab
        if BrowsingPrefs.openBookmarksInNewTab, !active.showsFavoritesPage, !active.urlString.isEmpty {
            if let archive {
                tabManager.addTab(url: nil, isPrivate: active.isPrivate, isDisappearing: active.isDisappearing)
                tabManager.activeTab.openOfflineArchive(archive)
            } else if let url = URL(string: item.urlString) {
                tabManager.openTab(url: url, isPrivate: active.isPrivate, openedBy: active)
            }
        } else if let archive {
            active.openOfflineArchive(archive)
        } else {
            active.navigate(to: item.urlString)
        }
    }

    /// True on iPhone Duo's unfolded inner display (large rounded corners, minimal safe area in landscape/fullscreen).
    private func isDuoInnerDisplay(_ proxy: GeometryProxy) -> Bool {
        BrowsingPrefs.isIPhoneDuo && min(proxy.size.width, proxy.size.height) >= 600
    }

    private func effectiveTopInset(_ proxy: GeometryProxy) -> CGFloat {
        max(proxy.safeAreaInsets.top, isDuoInnerDisplay(proxy) ? 16 : 0)
    }

    private func effectiveSideInset(_ raw: CGFloat, _ proxy: GeometryProxy) -> CGFloat {
        max(raw, isDuoInnerDisplay(proxy) ? 16 : 0)
    }

    private func effectiveFullscreenBottomInset(_ proxy: GeometryProxy) -> CGFloat {
        max(proxy.safeAreaInsets.bottom, isDuoInnerDisplay(proxy) ? 16 : 0)
    }

    /// Fullscreen: the page alone, with a small exit pill and edge-swipe strips.
    private func fullscreenLayout(_ proxy: GeometryProxy) -> some View {
        let top = effectiveTopInset(proxy)
        let bottom = effectiveFullscreenBottomInset(proxy)
        let duoInner = isDuoInnerDisplay(proxy)
        let leading: CGFloat = duoInner ? 16 : 0
        let trailing: CGFloat = duoInner ? 16 : 0
        return ZStack {
            sideSafeAreaClear(webViews(topInset: top, leadingInset: leading,
                                       bottomInset: bottom, trailingInset: trailing),
                              proxy, topInset: top, bottomInset: bottom)
                .ignoresSafeArea()
            privateLockOverlay.ignoresSafeArea().zIndex(20)
            FullscreenExitControls { chrome.exitFullscreen() }
                .zIndex(50)
        }
    }

    /// Side safe areas (landscape notch) stay clear of the page with `PageSideFills`; on iPhone Duo's unfolded inner
    /// display the web view renders edge-to-edge behind the status column while horizontal obscured/scroll insets keep
    /// interactive content clear of the column and rounded corners.
    @ViewBuilder
    private func sideSafeAreaClear<Page: View>(_ page: Page, _ proxy: GeometryProxy,
                                               topInset: CGFloat, bottomInset: CGFloat) -> some View {
        if isDuoInnerDisplay(proxy) {
            page
        } else {
            page
                .padding(.leading, effectiveSideInset(proxy.safeAreaInsets.leading, proxy))
                .padding(.trailing, effectiveSideInset(proxy.safeAreaInsets.trailing, proxy))
                .background(
                    PageSideFills(primary: tabManager.splitPrimaryTab ?? tabManager.activeTab,
                                  secondary: tabManager.splitSecondaryTab,
                                  ratio: tabManager.splitRatio,
                                  topInset: topInset,
                                  bottomInset: bottomInset)
                        .ignoresSafeArea()
                )
        }
    }

    @ViewBuilder
    private var privateLockOverlay: some View {
        if isPrivateLocked {
            ZStack {
                Color(.systemBackground).opacity(0.98)
                VStack(spacing: 16) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 52))
                        .foregroundColor(.secondary)
                    Text("Private Browsing Locked")
                        .font(.title3.weight(.bold))
                    Text("Unlock with Face ID or your passcode to view Private tabs.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    if let error = biometricAuth.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    Button {
                        Task {
                            _ = await biometricAuth.authenticate(reason: "Unlock Private Browsing Tabs", scope: .privateTabs)
                        }
                    } label: {
                        Text("Unlock")
                            .font(.headline)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                }
            }
        }
    }

    private var agentLayer: some View {
        VStack(spacing: 8) {
            if !aiEnabled {
                EmptyView()
            } else if showAgentDrawer && isAIBlockedForActiveTab {
                privateAIDisabledNotice
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if showAgentDrawer {
                AgentDrawerView(
                    promptText: $agentPrompt,
                    bridgeMode: $bridgeMode,
                    selectedModelID: $selectedAgentModel,
                    browserUseEnabled: $browserUseEnabled,
                    config: agentConfig,
                    pageTitle: tabManager.activeTab.title,
                    pageURL: tabManager.activeTab.urlString,
                    isPrivate: tabManager.activeTab.isPrivate,
                    speechManager: speechManager,
                    controller: agentController,
                    macroManager: macroManager,
                    onSubmit: {
                        guard !isAIBlockedForActiveTab else { return }
                        let goal = agentPrompt
                        agentPrompt = ""
                        // Chat-only replies stay in the drawer's thread; Browser Use hides it so the page is visible.
                        if browserUseEnabled {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                showAgentDrawer = false
                            }
                        }
                        agentController.startTakeover(
                            goal: goal,
                            webView: tabManager.activeTab.webView,
                            config: agentConfig,
                            pageTitle: tabManager.activeTab.title,
                            // A Disappearing tab's chat stays memory-only like a Private tab's (never written to
                            // the saved chat history). The AI gate itself still follows `isPrivate` only.
                            isPrivate: tabManager.activeTab.isPrivate || tabManager.activeTab.isDisappearing
                        )
                    },
                    onOpenSettings: {
                        speechManager.stopRecording()
                        openSettings(.ai)
                    },
                    onDismiss: {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            showAgentDrawer = false
                        }
                    }
                )
                .padding(.top, 8)
                // Offered all the room above the keyboard / bar first, so its chat thread shrinks to fit
                // instead of the composer being pushed underneath the keyboard.
                .layoutPriority(1)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else {
                AgentStatusPillView(
                    controller: agentController,
                    onOpenDetails: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            showAgentDrawer = true
                        }
                    }
                )
                .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
    }

    /// `agentLayer` for the top-address-bar layout. That layout ignores the keyboard (so a focused webpage input
    /// doesn't lift the toolbar), so the layer would otherwise run underneath the keyboard. `visibleBottom` is the
    /// global y where the keyboard (or the bottom safe area) begins; whatever part of the page area lies below it
    /// is kept clear, so Spark always sits above the keyboard.
    private func keyboardAvoidingAgentLayer(visibleBottom: CGFloat) -> some View {
        GeometryReader { area in
            agentLayer
                .padding(.bottom, max(0, area.frame(in: .global).maxY - visibleBottom))
        }
    }

    /// Shown instead of the Spark drawer on a Private tab while "Disable AI in Private Tabs" is on.
    private var privateAIDisabledNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.purple)
                Text("Spark is off in Private tabs")
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        showAgentDrawer = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("Close")
            }
            Text("Page content from Private Browsing is never sent to an AI provider. You can change this in Settings → Privacy.")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Button {
                showAgentDrawer = false
                openSettings(.privacy)
            } label: {
                Label("Privacy Settings", systemImage: "gearshape")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 12)
    }

    /// Unfolded iPhone Duo: always uses Top Bar + Horizontal Tab Strip, full-bleed edge-to-edge page underneath.
    private func duoTopTabBarLayout(_ proxy: GeometryProxy) -> some View {
        let top = max(topChromeHeight, effectiveTopInset(proxy))
        return ZStack(alignment: .top) {
            sideSafeAreaClear(webViews(topInset: top, leadingInset: 16, bottomInset: 0, trailingInset: 16),
                              proxy, topInset: top, bottomInset: 0)
                .ignoresSafeArea()
            privateLockOverlay.ignoresSafeArea().zIndex(20)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    safariBar(.duoTopBar, trailingSafeInset: proxy.safeAreaInsets.trailing)
                        .padding(.top, max(proxy.safeAreaInsets.top, 8))
                        .simultaneousGesture(toolbarSwipeGesture)
                    if showFindInPage { findBar }
                    copiedLinkBar(floating: true)
                    TranslateBarView(tab: tabManager.activeTab, floating: true)
                    AppLinkOfferBarView(tab: tabManager.activeTab, floating: true)
                    BlockedRedirectBarView(tab: tabManager.activeTab, floating: true)
                    MediaDownloadBarView(tab: tabManager.activeTab, floating: true)
                    HideDistractionsBar(tab: tabManager.activeTab, floating: true)
                }
                .background(
                    PageSideFills(
                        primary: tabManager.splitPrimaryTab ?? tabManager.activeTab,
                        secondary: tabManager.splitSecondaryTab,
                        ratio: tabManager.splitRatio,
                        topInset: top,
                        bottomInset: 0,
                        leadingInset: 16,
                        trailingInset: 16,
                        forceSideBySide: isWideLayout
                    )
                    .ignoresSafeArea(edges: [.top, .horizontal])
                )
                .background(
                    GeometryReader { g in
                        Color.clear.preference(key: TopChromeHeightKey.self, value: g.size.height)
                    }
                )
                Spacer(minLength: 0)
                agentLayer
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .environment(\.colorScheme, effectiveChromeColorScheme)
        .onPreferenceChange(TopChromeHeightKey.self) { h in
            guard !isAddressBarFocused else { return }
            if h > 0, abs(h - topChromeHeight) > 0.5 { topChromeHeight = h }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            if chrome.isFullscreen {
                fullscreenLayout(proxy)
            } else if isDuoInnerDisplay(proxy) {
                duoTopTabBarLayout(proxy)
            } else if bottomBarEnabled {
                // Safari "Tab Bar" layout: page runs edge-to-edge, address + toolbar float at the bottom.
                // `proxy.safeAreaInsets.bottom` includes the keyboard while it's up; `bottomHomeInset` never does.
                let keyboardUp = proxy.safeAreaInsets.bottom > bottomHomeInset + 40
                let barRaised = bottomBarRidesKeyboard && keyboardUp
                let top = effectiveTopInset(proxy)
                let duoInner = isDuoInnerDisplay(proxy)
                let leading: CGFloat = duoInner ? 16 : 0
                let trailing: CGFloat = duoInner ? 16 : 0
                // iOS 26 Safari edge treatment for the visible page (always `.edgeToEdge` before iOS 26, in Split
                // View and on the Start Page, so those layouts are unchanged).
                let edge = tabManager.isSplitViewActive ? PageEdgeLayout.edgeToEdge : activeEdgeLayout
                let showsTopEdgeStrip = edge.obscuresTop && edge.topBarColor != nil && !isTabSwiping
                ZStack {
                    // Behind the sliding pages during a tab swipe.
                    Color.black.opacity(isTabSwiping ? 0.92 : 0).ignoresSafeArea()
                    tabSwipeNeighbor(topInset: top, leadingInset: leading,
                                     bottomInset: bottomChromeHeight, trailingInset: trailing)
                        .ignoresSafeArea()
                    sideSafeAreaClear(webViews(topInset: top,
                                               leadingInset: leading,
                                               bottomInset: bottomChromeHeight,
                                               trailingInset: trailing,
                                               extendUnderTopEdge: true,
                                               activeEdgeLayout: edge,
                                               obscuredBottomInset: max(obscuredChromeHeight, bottomChromeHeight)),
                                      proxy, topInset: top, bottomInset: bottomChromeHeight)
                        .clipShape(RoundedRectangle(cornerRadius: isTabSwiping ? Self.tabSwipeCornerRadius : 0,
                                                    style: .continuous))
                        .modifier(TabSwipeSlide(state: tabSwipe))
                        .ignoresSafeArea()
                    // Pure optical progressive blur above/behind the status bar: zero white/material tint.
                    // Tight Safari-matched radius so scrolled icons soften slightly instead of turning to white blobs.
                    // Over a fixed-header page's solid status-bar strip (below) there is nothing to blur.
                    VStack(spacing: 0) {
                        StatusBarVariableBlur(maxBlurRadius: 2.5)
                            .frame(height: max(0, top - 10))
                            .opacity(isTabSwiping || showsTopEdgeStrip ? 0 : 1)
                        Spacer(minLength: 0)
                    }
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
                    // Safari iOS 26: a full-width fixed header stays below the status bar (top obscured inset) and
                    // the strip behind the clock takes its colour; a fixed bottom bar / full-height app stays above
                    // the floating bar, which floats over a matching strip. Normal scrolling pages get neither.
                    if !tabManager.isSplitViewActive, !isTabSwiping, edge.obscuresTop || edge.obscuresBottom {
                        PageEdgeStrips(tab: tabManager.activeTab, topHeight: top,
                                       bottomHeight: max(obscuredChromeHeight, bottomChromeHeight))
                            .allowsHitTesting(false)
                            .ignoresSafeArea()
                    }
                    privateLockOverlay.ignoresSafeArea().zIndex(20)
                    VStack(spacing: 0) {
                        // Spark fills the space above the bar. While the drawer is open the bar rides the
                        // keyboard, so the drawer always ends above both the bar and the keyboard.
                        agentLayer
                        // iOS 26 Safari: no toolbar band. Banners and the bar float as glass over the page, which
                        // runs edge-to-edge underneath (see `WebViewContainer` for the obscured-inset handling).
                        VStack(spacing: 8) {
                            MediaDownloadBarView(tab: tabManager.activeTab, floating: true)
                            AppLinkOfferBarView(tab: tabManager.activeTab, floating: true)
                            BlockedRedirectBarView(tab: tabManager.activeTab, floating: true)
                            TranslateBarView(tab: tabManager.activeTab, floating: true)
                            HideDistractionsBar(tab: tabManager.activeTab, floating: true)
                            copiedLinkBar(floating: true)
                            if showFindInPage { findBar }
                            if !chromeHiddenForFocus { safariBar(.full) }
                        }
                        .padding(.horizontal, isDuoInnerDisplay(proxy) ? 8 : 0)
                        // Focus Mode: once the bars collapse, the whole glass bar goes too (only the page shows).
                        .padding(.top, chromeHiddenForFocus ? 0 : 8)
                        .padding(.bottom, chromeHiddenForFocus ? 0 : (barRaised ? 8 : max(8, bottomHomeInset - 12)))
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(key: ChromeHeightKey.self, value: g.size.height)
                            }
                        )
                    }
                    // Pinned (default): ignore the keyboard so a focused webpage input doesn't lift the bar.
                    .ignoresSafeArea(bottomBarRidesKeyboard ? .container : .all, edges: .bottom)
                }
                .background(
                    GeometryReader { g in
                        Color.clear
                            .onAppear {
                                bottomHomeInset = g.safeAreaInsets.bottom
                                pageWidth = g.size.width
                            }
                            .onChange(of: g.safeAreaInsets.bottom) { bottomHomeInset = $0 }
                            .onChange(of: g.size.width) { pageWidth = $0 }
                    }
                    .ignoresSafeArea(.keyboard)
                )
                .onPreferenceChange(ChromeHeightKey.self) { h in
                    // While the address bar is being edited (suggestions, hidden toolbar) or rides the keyboard,
                    // keep the page's viewport stable underneath instead of re-laying it out on every keystroke.
                    guard !barRaised, !isAddressBarFocused else { return }
                    // Focus Mode hides the whole bar, so the page gets the full height (a 0 height is real then).
                    guard h > 0 || chromeHiddenForFocus else { return }
                    if abs(h - bottomChromeHeight) > 0.5 { bottomChromeHeight = h }
                    updateObscuredChromeHeight(h)
                }
            } else {
                // Safari "Single Tab" layout: address bar on top, toolbar on the bottom.
                VStack(spacing: 0) {
                    if chromeCollapsed {
                        compactAddressBar
                    } else {
                        safariBar(.addressOnly)
                            .simultaneousGesture(toolbarSwipeGesture)
                    }
                    if showFindInPage { findBar }
                    copiedLinkBar(floating: false)
                    TranslateBarView(tab: tabManager.activeTab)
                    AppLinkOfferBarView(tab: tabManager.activeTab)
                    BlockedRedirectBarView(tab: tabManager.activeTab)
                    MediaDownloadBarView(tab: tabManager.activeTab)
                    ZStack {
                        webViews(topInset: 0, bottomInset: 0)
                        privateLockOverlay
                        // `proxy` respects the keyboard, so its bottom edge is the top of the keyboard while it's up.
                        keyboardAvoidingAgentLayer(visibleBottom: proxy.frame(in: .global).maxY)
                    }
                    HideDistractionsBar(tab: tabManager.activeTab, floating: false)
                    if !chromeCollapsed {
                        safariBar(.toolbarOnly)
                            .simultaneousGesture(toolbarSwipeGesture)
                    }
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { isWideLayout = g.size.width > g.size.height }
                    .onChange(of: g.size) { isWideLayout = $0.width > $0.height }
            }
            .ignoresSafeArea()
        )
        .overlay { appLockOverlay }
        .overlay { privacyCover(showsPrivacyCover) }
        // Each alert sits on its own host view so it can't collide with the HTTPS-Only alert below.
        .background { jsDialogPresenter }
        .background { externalAppPresenter }
        // Website Dark Mode updates, scroll-to-hide tracking, offline auto-retry and the geolocation pre-prompt.
        .background { BrowserFeatureHost(tabManager: tabManager, contentBlocker: contentBlocker) }
        // On-device translation session host (iOS 18+); a no-op on older systems.
        .background { PageTranslationHostView() }
        .onReceive(tabManager.activeTab.$pendingDialog) { dialog in
            if dialog?.id != jsDialog?.id { jsDialogText = dialog?.defaultText ?? "" }
            jsDialog = dialog
        }
        .onReceive(tabManager.activeTab.$pendingExternalURL) { url in
            externalAppURL = url
        }
        // Home Screen Quick Actions (cold launches wait in `QuickActionRouter` until this subscribes).
        .onReceive(QuickActionRouter.shared.$pending) { action in
            guard let action else { return }
            QuickActionRouter.shared.pending = nil
            DispatchQueue.main.async { performQuickAction(action) }
        }
        // Shake to Undo Close Tab (`ShakeDetectingWindow` posts the shake).
        .onReceive(NotificationCenter.default.publisher(for: .prisimDeviceDidShake)) { _ in
            guard shakeToUndoCloseTab, tabManager.lastClosedTab != nil, !showTabSwitcher, !isAppLocked,
                  jsDialog == nil, externalAppURL == nil else { return }
            showUndoCloseTab = true
        }
        .alert(
            "Undo Close Tab?",
            isPresented: $showUndoCloseTab,
            presenting: tabManager.lastClosedTab
        ) { _ in
            Button("Reopen") { tabManager.reopenLastClosedTab() }
            Button("Cancel", role: .cancel) {}
        } message: { closed in
            Text(verbatim: closed.title.isEmpty ? (closed.url.host ?? closed.url.absoluteString) : closed.title)
        }
        // Show Keyboard on New Tab: focus the address bar once the new tab (and any closing overview) has settled.
        .onReceive(tabManager.$pendingAddressFocus) { pending in
            guard pending else { return }
            tabManager.pendingAddressFocus = false
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 450_000_000)
                chrome.expandBars()
                isAddressBarFocused = true
            }
        }
        .fullScreenCover(isPresented: $showTabSwitcher) {
            TabSwitcherView(
                tabManager: tabManager,
                bookmarksManager: bookmarksManager,
                hidePrivateContent: lockPrivateTabs && !biometricAuth.isPrivateUnlocked,
                onUnlockPrivate: {
                    Task { _ = await biometricAuth.authenticate(reason: "Unlock Private Browsing Tabs", scope: .privateTabs) }
                },
                onCloseAllAndClearData: {
                    await CloseAllTabsAndClearData.run(tabManager: tabManager, historyManager: historyManager)
                }
            )
            // The overview is a separate presentation, so it needs its own app lock and cover for private previews.
            .overlay { appLockOverlay }
            .overlay {
                privacyCover(!isAppActive && !biometricAuth.isAuthenticating
                             && (lockApp || (lockPrivateTabs && tabManager.tabs.contains(where: \.isPrivate))))
            }
        }
        // Sheets are separate presentations too: each gets the app lock so returning to Prisim never shows them unlocked.
        .sheet(isPresented: $showBookmarks) {
            BookmarksView(
                bookmarksManager: bookmarksManager,
                onSelectURL: { url in openLibraryURL(url) },
                onOpenReadingItem: { item, offline in openReadingItem(item, offline: offline) }
            )
            .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showReadingList) {
            ReadingListView { item, offline in openReadingItem(item, offline: offline) }
                .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showHistory) {
            HistoryView(historyManager: historyManager) { url in
                tabManager.activeTab.navigate(to: url)
            }
            .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showDownloads) {
            DownloadsView(downloadManager: downloadManager)
                .overlay { appLockOverlay }
        }
        .sheet(item: $readerArticle) { article in
            ReaderModeView(article: article)
                .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = URL(string: tabManager.activeTab.urlString) {
                ShareSheet(items: [url])
            } else {
                ShareSheet(items: [tabManager.activeTab.urlString])
            }
        }
        // Reading `settingsInitialTab` here makes the body depend on it, so the sheet below is built with the
        // section `openSettings` just chose (otherwise its content closure can capture a stale value).
        .onChange(of: settingsInitialTab) { _ in }
        .onChange(of: settingsPushInitialTab) { _ in }
        .sheet(isPresented: $showBrowserSettings) {
            BrowserSettingsView(
                tabManager: tabManager,
                contentBlocker: contentBlocker,
                agentController: agentController,
                userscriptManager: userscriptManager,
                siteSettingsManager: siteSettingsManager,
                historyManager: historyManager,
                downloadManager: downloadManager,
                bookmarksManager: bookmarksManager,
                initialTab: settingsInitialTab,
                pushInitialTab: settingsPushInitialTab,
                agentConfig: agentConfig,
                hidePrivateContent: lockPrivateTabs && !biometricAuth.isPrivateUnlocked
            )
            .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showSiteSettings) {
            let currentURL = tabManager.activeTab.urlString
            SiteSettingsView(
                host: SiteSettingsManager.normalizedHost(from: currentURL),
                isHTTPS: currentURL.lowercased().hasPrefix("https://"),
                siteSettingsManager: siteSettingsManager,
                isPrivate: tabManager.activeTab.isPrivate,
                dataStore: tabManager.activeTab.webViewConfiguration.websiteDataStore
            )
            .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showUserscripts) {
            UserscriptsView(userscriptManager: userscriptManager)
                .overlay { appLockOverlay }
        }
        .sheet(isPresented: $showExtensions) {
            CompatNavigationStack {
                ExtensionsSettingsView(userscriptManager: userscriptManager)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showExtensions = false }
                        }
                    }
            }
            .overlay { appLockOverlay }
        }
        .onReceive(NotificationCenter.default.publisher(for: .prisimExtensionPageDidOpen)) { _ in
            showBrowserSettings = false
            showExtensions = false
        }
        .sheet(isPresented: $showTaskManager) { taskManagerSheet }
        .onChange(of: aiEnabled) { enabled in
            // Turning Spark off closes the drawer and halts any in-flight run (its status pill is hidden too).
            guard !enabled else { return }
            speechManager.stopRecording()
            agentController.stopTakeover()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                showAgentDrawer = false
            }
        }
        .onChange(of: lockApp) { enabled in
            // Turning the lock on from Settings keeps this session open; it takes effect on the next return.
            // Turning it off clears any stale locked state so no lock screen lingers.
            biometricAuth.markAppUnlocked()
            if !enabled && !lockPrivateTabs { biometricAuth.clearLockState() }
        }
        .onChange(of: lockPrivateTabs) { enabled in
            // "Lock Private Tabs" turned off: drop the stale lock (and its error) so Private tabs show right away.
            if !enabled && !lockApp { biometricAuth.clearLockState() }
        }
        .onChange(of: disableAIInPrivateTabs) { disabled in
            // Turning the switch on while a Private tab is showing halts Spark right away, as does a Spark run
            // still driving a Private tab in the background.
            if disabled {
                let activeIsPrivate = tabManager.activeTab.isPrivate
                let drivenIsPrivate = BrowserTabRegistry.tab(for: agentController.drivenWebView)?.isPrivate == true
                if activeIsPrivate { speechManager.stopRecording() }
                if activeIsPrivate || drivenIsPrivate { agentController.stopTakeover() }
            }
            // Private tabs drop or regain the translation bridge script; open Private tabs reload to match.
            Task { @MainActor in
                await contentBlocker.privateAIGateDidChange(tabs: tabManager.tabs)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                hasPersistedForBackground = false
            } else {
                // Flush any debounced Spark chat write and save the open regular tabs before the app can be
                // suspended or quit (the same guarded path as the UIKit lifecycle notifications below).
                persistForBackgroundIfNeeded()
            }
            // Re-arm the Private Browsing lock (and the whole-app lock) whenever the app goes to the background.
            if phase == .background {
                biometricAuth.lock()
                if lockApp {
                    biometricAuth.lockApp()
                    appLockPromptPending = true
                }
            }
            switch phase {
            case .background:
                // Keep the app alive under the audio background mode, but only while a page is actually playing
                // media (never in Low Power Mode); it stops once the media pauses or ends (20-minute cap as a backstop).
                if contentBlocker.backgroundPlayback {
                    BackgroundKeepAlive.shared.startIfMediaPlaying(in: tabManager.tabs.compactMap(\.liveWebView))
                }
                // "Forget in History" sites that no tab shows any more leave the history now.
                historyManager.cleanForgottenSites(keepingOpen: tabManager.tabs.map(\.restorableURL))
            case .active:
                BackgroundKeepAlive.shared.stop()
                historyManager.pruneExpired()
                promptAppUnlockIfNeeded()
                presentDiagnosticsPromptIfNeeded()
            default:
                break
            }
        }
        // `$isRunning` publishes in willSet; `drivenWebView` is assigned before it, so `mountedTabs` sees both.
        .onReceive(agentController.$isRunning.removeDuplicates()) { running in
            agentIsRunning = running
        }
        .onReceive(tabManager.activeTab.$httpsUpgradeFailedURL) { url in
            httpsFallbackURL = url
        }
        .alert(
            "Secure Connection Unavailable",
            isPresented: Binding(
                get: { httpsFallbackURL != nil },
                set: { if !$0 { httpsFallbackURL = nil } }
            ),
            presenting: httpsFallbackURL
        ) { url in
            Button("Continue with HTTP", role: .destructive) {
                httpsFallbackURL = nil
                tabManager.activeTab.continueOverHTTP(url)
            }
            Button("Cancel", role: .cancel) {
                httpsFallbackURL = nil
                tabManager.activeTab.httpsUpgradeFailedURL = nil
            }
        } message: { url in
            Text("HTTPS-Only Mode couldn't load \(url.host ?? "this site") securely. Continuing sends your traffic unencrypted.")
        }
        // Re-checked when the App Lock screen is unlocked (so the alert never appears behind it) and on activation.
        .onChange(of: isAppLocked) { locked in
            if !locked {
                presentDiagnosticsPromptIfNeeded()
                promptPrivateUnlockIfNeeded()
            }
        }
        .onChange(of: isPrivateLocked) { locked in
            if locked {
                promptPrivateUnlockIfNeeded()
            }
        }
        // Track UIKit lifecycle notifications directly (SwiftUI's `scenePhase` can lag under UIHostingController).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            isAppActive = false
            persistForBackgroundIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            isAppActive = false
            persistForBackgroundIfNeeded()
            biometricAuth.lock()
            privateLockPromptPending = true
            if lockApp {
                biometricAuth.lockApp()
                appLockPromptPending = true
            }
            if contentBlocker.backgroundPlayback {
                BackgroundKeepAlive.shared.startIfMediaPlaying(in: tabManager.tabs.compactMap(\.liveWebView))
            }
            historyManager.cleanForgottenSites(keepingOpen: tabManager.tabs.map(\.restorableURL))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            isAppActive = true
            hasPersistedForBackground = false
            BackgroundKeepAlive.shared.stop()
            historyManager.pruneExpired()
            promptAppUnlockIfNeeded()
            promptPrivateUnlockIfNeeded()
            presentDiagnosticsPromptIfNeeded()
            presentUpdatePromptIfNeeded()
        }
        .modifier(diagnosticsAndUpdateAlerts)
        .task {
            #if DEBUG || PRISIM_BENCH
            PerfBench.mark("first-frame")
            #endif
            // Before anything below can suspend: a tab opened early must not load unfiltered.
            installTabConfigurator()
            // Gap API bridge: extensions' `chrome.bookmarks` / `chrome.history` read Prisim's own stores.
            WebExtensionManager.shared.bookmarksManager = bookmarksManager
            WebExtensionManager.shared.historyManager = historyManager
            // Open Copied Link: watch activation / pasteboard changes (never reads the pasteboard until Open is tapped).
            CopiedLinkOffer.shared.start()
            // "Lock Prisim" / "Lock Private Tabs": ask right away on launch.
            promptAppUnlockIfNeeded()
            promptPrivateUnlockIfNeeded()
            // Right after the first frame: one blank web view warms WebKit's processes for the first page / new tab, but
            // only when no tab has a web view yet. The visible tab's own web view (mounted with the first frame) already
            // starts them; a throwaway one would only add a WebContent process (memory, CPU) during the first page load.
            if !tabManager.tabs.contains(where: { $0.liveWebView != nil }) {
                WebViewPrewarmer.prewarm()
            }
            // First launch: the one-time diagnostics alert, after the first frame (and after App Lock, if on).
            // In its own task, so its delay never holds up the first page load.
            if !diagnosticsPromptShown {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    presentDiagnosticsPromptIfNeeded()
                    #if DEBUG
                    // `-AGAnswerDiagnosticsPrompt share|off`: answers the alert after 4 s (no touch injection in simctl).
                    if let answer = UserDefaults.standard.string(forKey: "AGAnswerDiagnosticsPrompt"), showDiagnosticsPrompt {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        answerDiagnosticsPrompt(share: answer != "off")
                    }
                    #endif
                }
            }
            // 24-hour auto-report (opt-in only): the report's subsystem snapshot comes from this view's managers.
            DiagnosticsManager.shared.healthProvider = { [tabManager, contentBlocker, userscriptManager, downloadManager] in
                .collect(
                    tabManager: tabManager,
                    contentBlocker: contentBlocker,
                    userscriptManager: userscriptManager,
                    downloadManager: downloadManager
                )
            }
            Task { @MainActor in
                // Let the launch settle (first page, filter lists) before building / uploading a report.
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                await DiagnosticsManager.shared.autoUploadIfDue()
            }
            // In-app update ping (launch + foreground, throttled to every 6 hours).
            UpdateChecker.shared.start()
            if cloudBridgeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cloudBridgeURL = AgentDefaults.cloudBridgeURL
            }
            // The tab Spark's Browser Use is driving is never put to sleep mid-run.
            tabManager.keepsTabAwake = { [weak agentController = agentController] tab in
                guard let agentController, agentController.isRunning,
                      let driven = agentController.drivenWebView, let live = tab.liveWebView else { return false }
                return live === driven
            }
            // Wipe everything tied to Private Browsing once its last tab is gone.
            tabManager.onPrivateBrowsingEnded = {
                agentController.discardPrivateChat()
                siteSettingsManager.clearPrivateConfigs()
                SiteContentBlocking.shared.endPrivateSession()
                WebsiteDarkMode.shared.clearPrivateOverrides()
                downloadManager.purgePrivateDownloads()
                biometricAuth.lock()
            }
            wireTabCallbacks()
            let applyAll: () -> Void = {
                Task { @MainActor in
                    await contentBlocker.prepareAndApply(
                        to: tabManager.tabs,
                        userscripts: userscriptManager.buildWKUserScripts()
                    )
                }
            }
            contentBlocker.onSettingsChanged = applyAll
            userscriptManager.onScriptsChanged = {
                contentBlocker.invalidateAll()
                applyAll()
            }
            // Attach userscripts/privacy scripts to the launch tab right away, then wait (briefly) for the
            // filter lists so the first page is filtered too. Cached lists load in milliseconds; a first-launch
            // compile takes longer, so the initial page is never held for more than ~1.5s. Lists attach to open
            // tabs as each one finishes, and a page that loaded before they were ready reloads once
            // (`ContentBlockerManager.noteMainFrameLoad`).
            let launchScripts = userscriptManager.buildWKUserScripts()
            for tab in tabManager.tabs where tab.hasWebConfiguration {
                contentBlocker.configure(tab, userscripts: launchScripts)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                tabManager.startPendingLoads()
            }
            await contentBlocker.prepareAndApply(to: tabManager.tabs, userscripts: launchScripts)
            tabManager.startPendingLoads()
            updateStatusBarStyle()
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "AGTestPrisimFreeAI") {
                await agentController.runPrisimFreeAISelfTest()
            }
            // Regression check for lazy session restore: select a dormant tab through the normal path.
            if UserDefaults.standard.bool(forKey: "AGVerifyLazyRestore"),
               let sleeping = tabManager.tabs.first(where: { $0.isSleeping }) {
                assert(!sleeping.hasWebConfiguration)
                tabManager.selectTab(sleeping)
                assert(sleeping.contentBlocker === contentBlocker)
                assert(sleeping.liveWebView?.configuration.userContentController.userScripts.isEmpty == false)
            }
            #endif
            // Launch argument `-AGOpenURL <url>` (layout checks in scripts/build_and_verify.sh).
            if let url = UserDefaults.standard.string(forKey: "AGOpenURL"), !url.isEmpty {
                tabManager.activeTab.navigate(to: url)
            }
            // Launch arguments `-AGCollapseBars YES` / `-AGEditAddress YES` (screenshots of the minimised glass
            // pill and of address editing; simctl can't scroll or tap).
            if UserDefaults.standard.bool(forKey: "AGCollapseBars") {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                // Scrolled into the page first (at the very top the bar always shows in full).
                _ = try? await tabManager.activeTab.liveWebView?.evaluateJavaScript("window.scrollTo(0, 900); 0")
                try? await Task.sleep(nanoseconds: 500_000_000)
                chrome.collapseForScreenshot()
            }
            if UserDefaults.standard.bool(forKey: "AGEditAddress") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                isAddressBarFocused = true
            }
            #if DEBUG
            await runDebugVerificationHooks()
            #endif
            #if DEBUG || PRISIM_BENCH
            // `-AGSplitURL <url>` (benchmarks): opens Split View with that page in the second pane.
            if let url = UserDefaults.standard.string(forKey: "AGSplitURL").flatMap(URL.init(string:)) {
                tabManager.openSplitViewWithNewTab(url: url)
            }
            #endif
            // Launch argument `-AGOpenTabSwitcher YES` (used by scripts/build_and_verify.sh for screenshots).
            if UserDefaults.standard.bool(forKey: "AGOpenTabSwitcher") {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                showTabSwitcherAfterPreview()
            }
            // Launch arguments `-AGOpenAgentDrawer YES` / `-AGOpenSettingsTab <customization|ai|privacy|extensions>`
            // (used by scripts/build_and_verify.sh for screenshots).
            if aiEnabled, UserDefaults.standard.bool(forKey: "AGOpenAgentDrawer") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                // `-AGSparkleDemoChat YES` (the older `-AGMayoDemoChat` still works).
                if UserDefaults.standard.bool(forKey: "AGSparkleDemoChat")
                    || UserDefaults.standard.bool(forKey: "AGMayoDemoChat") {
                    agentController.loadDemoConversation()
                }
                withAnimation { showAgentDrawer = true }
            } else if let tab = UserDefaults.standard.string(forKey: "AGOpenSettingsTab")
                        .flatMap(BrowserSettingsView.SettingsTab.init(rawValue:)) {
                // `-AGOpenSettingsDelay <seconds>` (default 2): lets an `-AGOpenURL` page finish first.
                let delay = max(2, UserDefaults.standard.double(forKey: "AGOpenSettingsDelay"))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // The launch argument opens the named section directly, including Customization.
                openSettings(tab, pushInitialTab: true)
            }
        }
        .onChange(of: tabManager.tabs.map(\.id)) { _ in
            // The tab a Spark run was working in closed (Close Tab, Close All, Auto-Close, a closed Split View pane):
            // stop the run. The run holds the web view, so Browser Use kept reading, clicking and loading in a page no
            // longer on screen (for a Private tab, after its browsing session had ended).
            if agentController.isRunning, let driven = agentController.drivenWebView,
               !tabManager.tabs.contains(where: { $0.liveWebView === driven }) {
                agentController.stopTakeover()
            }
            for tab in tabManager.tabs where tab.onPageVisited == nil { wire(tab) }
            // A "Forget in History" site whose last tab just closed leaves the history.
            if !historyManager.forgetSites.isEmpty {
                historyManager.cleanForgottenSites(keepingOpen: tabManager.tabs.map(\.restorableURL))
            }
            Task { @MainActor in
                await contentBlocker.prepareAndApply(
                    to: tabManager.tabs,
                    userscripts: userscriptManager.buildWKUserScripts()
                )
            }
        }
        .onChange(of: tabManager.activeTabID) { _ in
            // Hide Distracting Items belongs to the page it was started on.
            for tab in tabManager.tabs where tab.isHidingDistractions && tab.id != tabManager.activeTabID {
                HideDistractingItems.finish(on: tab)
            }
            if !tabManager.activeTab.isPrivate {
                biometricAuth.lock()
            }
            if showFindInPage { closeFindInPage() }
            updateStatusBarStyle()
        }
        // `activeTab` is a nested ObservableObject, so observe its publisher directly
        // (an `.onChange(of: tabManager.activeTab.isLightPageBackground)` would never re-evaluate).
        // `@Published` emits before the property itself changes, so pass the new value through.
        .onReceive(statusBarTab.$isLightPageBackground.removeDuplicates()) { isLight in
            updateStatusBarStyle(isLightPage: isLight)
        }
        .onReceive(statusBarTab.$showsFavoritesPage.removeDuplicates()) { showsFavorites in
            updateStatusBarStyle(showsFavoritesPage: showsFavorites)
        }
        // Emits the current value on (re)subscription, so switching tabs picks up the new tab's edges too.
        .onReceive(tabManager.activeTab.$pageEdgeLayout.removeDuplicates()) { layout in
            if activeEdgeLayout != layout { activeEdgeLayout = layout }
            updateStatusBarStyle(edgeLayout: layout)
        }
        // Stacked Split View: the status bar sits over the first pane, whichever pane has focus.
        .onChange(of: tabManager.splitPrimaryTabID) { _ in
            updateStatusBarStyle()
            tabManager.splitPrimaryTab?.refreshPageBackgroundColor()
            tabManager.splitSecondaryTab?.refreshPageBackgroundColor()
        }
        .onChange(of: tabManager.splitSecondaryTabID) { _ in
            updateStatusBarStyle()
            tabManager.splitPrimaryTab?.refreshPageBackgroundColor()
            tabManager.splitSecondaryTab?.refreshPageBackgroundColor()
        }
        .onChange(of: isWideLayout) { _ in updateStatusBarStyle() }
        .onChange(of: bottomBarEnabled) { _ in
            isAddressBarFocused = false
            updateStatusBarStyle()
            tabManager.splitPrimaryTab?.refreshPageBackgroundColor()
            tabManager.splitSecondaryTab?.refreshPageBackgroundColor()
            tabManager.activeTab.refreshPageBackgroundColor()
        }
        .onChange(of: appAppearanceRaw) { _ in
            updateStatusBarStyle()
        }
        // Appearance = System: the phone switching Dark / Light Mode must restyle the status bar live too.
        .onChange(of: systemColorScheme) { _ in
            updateStatusBarStyle()
        }
        .onChange(of: bridgeMode) { _ in
            // Each provider has its own model namespace; start from its default when switching.
            selectedAgentModel = aiProvider.defaultModel
        }
        .onChange(of: showTabSwitcher) { _ in
            updateStatusBarStyle()
        }
    }

    #if DEBUG
    /// Debug-only launch arguments for screenshot verification (simctl can't tap, drag or long-press):
    /// `-AGExtraTabs "url1,url2"` opens more tabs (the first tab stays selected), `-AGTabGroup <name>` creates a Tab
    /// Group holding the last extra tab, `-AGTabKind private|disappearing` opens a tab of that kind on launch,
    /// `-AGHideDistractions YES` starts Hide Distracting Items and selects the
    /// element at the middle of the page (`-AGHideDistractionsHide YES` also hides it), `-AGTabSwipeOffset <pt>`
    /// freezes a tab-swipe mid-drag.
    private func runDebugVerificationHooks() async {
        let defaults = UserDefaults.standard
        // `-AGTabKind private|disappearing` opens a tab of that kind on launch (isolation QA; simctl can't tap).
        if let kind = defaults.string(forKey: "AGTabKind")?.lowercased() {
            let target = defaults.string(forKey: "AGOpenURL").flatMap(URL.init(string:))
                ?? URL(string: "https://example.com")
            switch kind {
            case "private":
                tabManager.addTab(url: target, isPrivate: true)
            case "disappearing":
                tabManager.addDisappearingTab(url: target)
            default:
                break
            }
        }
        if let list = defaults.string(forKey: "AGExtraTabs"), !list.isEmpty {
            let first = tabManager.activeTab
            let urls = list.split(separator: ",").compactMap { URL(string: String($0)) }
            for url in urls { tabManager.addTab(url: url) }
            if let name = defaults.string(forKey: "AGTabGroup"), let last = tabManager.tabs.last {
                tabManager.createTabGroup(named: name, moving: [last])
            }
            tabManager.selectTab(first)
        }
        if defaults.bool(forKey: "AGHideDistractions") {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            HideDistractingItems.start(on: tabManager.activeTab)
            try? await Task.sleep(nanoseconds: 800_000_000)
            let pick = "(function(){var e=document.elementFromPoint(innerWidth/2, innerHeight*0.42); if(e) e.click(); return 0;})()"
            tabManager.activeTab.liveWebView?.evaluateJavaScript(pick, in: nil, in: HideDistractingItems.world,
                                                                 completionHandler: nil)
            if defaults.bool(forKey: "AGHideDistractionsHide") {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                tabManager.activeTab.liveWebView?.evaluateJavaScript(
                    "window.__prisimHide && window.__prisimHide.hide(); 0", in: nil, in: HideDistractingItems.world,
                    completionHandler: nil)
            }
        }
        let swipe = defaults.double(forKey: "AGTabSwipeOffset")
        if swipe != 0 {
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            tabSwipeChanged(CGFloat(swipe))
        }
    }
    #endif

    /// Native presentation of page dialogs (`alert`, `confirm`, `prompt`).
    private var jsDialogPresenter: some View {
        Color.clear
            .alert(
                jsDialog?.title ?? "",
                isPresented: Binding(
                    get: { jsDialog != nil && !isPromptDialog },
                    set: { if !$0 { finishJSDialog(confirmed: false) } }
                ),
                presenting: jsDialog
            ) { dialog in
                switch dialog.kind {
                case .alert:
                    Button("OK") { finishJSDialog(confirmed: true) }
                case .confirm, .prompt:
                    Button("Cancel", role: .cancel) { finishJSDialog(confirmed: false) }
                    Button("OK") { finishJSDialog(confirmed: true) }
                }
            } message: { dialog in
                Text(dialog.message)
            }
            // `prompt()` needs a text field, which SwiftUI alerts drop on iOS 15 — use the compat alert.
            .compatTextFieldAlert(
                jsDialog?.title ?? "",
                isPresented: Binding(
                    get: { isPromptDialog },
                    set: { if !$0 { finishJSDialog(confirmed: false) } }
                ),
                message: jsDialog?.message,
                id: jsDialog?.id,
                fields: [CompatAlertTextField(placeholder: "", text: $jsDialogText)],
                onCancel: { finishJSDialog(confirmed: false) },
                confirmTitle: "OK",
                onConfirm: { finishJSDialog(confirmed: true) }
            )
    }

    private var isPromptDialog: Bool {
        if case .prompt = jsDialog?.kind { return true }
        return false
    }

    private func finishJSDialog(confirmed: Bool) {
        guard let dialog = jsDialog else { return }
        jsDialog = nil
        dialog.respond(confirmed, jsDialogText)
    }

    /// "Open in another app?" confirmation for non-web links.
    private var externalAppPresenter: some View {
        Color.clear
            .alert(
                "Open in Another App?",
                isPresented: Binding(
                    get: { externalAppURL != nil },
                    set: { if !$0 { cancelExternalOpen() } }
                ),
                presenting: externalAppURL
            ) { url in
                Button("Open") {
                    externalAppURL = nil
                    tabManager.activeTab.openExternalURL(url)
                }
                if let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
                    // Remembered per scheme (Settings → Privacy → App Links → Reset Allowed Apps forgets it).
                    Button("Always Allow \(scheme):") {
                        AppOpenerManager.shared.alwaysAllow(url)
                        externalAppURL = nil
                        tabManager.activeTab.openExternalURL(url)
                    }
                }
                Button("Cancel", role: .cancel) { cancelExternalOpen() }
            } message: { url in
                Text(verbatim: "This page wants to open “\(String(url.absoluteString.prefix(120)))” outside Prisim.")
            }
    }

    private func cancelExternalOpen() {
        guard externalAppURL != nil else { return }
        externalAppURL = nil
        tabManager.activeTab.pendingExternalURL = nil
    }

    private var taskManagerSheet: some View {
        TaskManagerView(
            tabManager: tabManager,
            downloadManager: downloadManager,
            contentBlocker: contentBlocker,
            agentController: agentController,
            hidePrivateContent: lockPrivateTabs && !biometricAuth.isPrivateUnlocked
        )
        .overlay { appLockOverlay }
    }

    private func openSettings(_ tab: BrowserSettingsView.SettingsTab, pushInitialTab: Bool = false) {
        settingsInitialTab = tab
        settingsPushInitialTab = pushInitialTab
        showBrowserSettings = true
    }

    /// The tab whose page is under the status bar: in side-by-side Split View it's the right (secondary) pane
    /// (top-right clock/Wi-Fi); in stacked Split View it's the top (primary) pane; otherwise the active tab.
    private var statusBarTab: BrowserTab {
        if tabManager.isSplitViewActive {
            if isWideLayout, let right = tabManager.splitSecondaryTab { return right }
            if !isWideLayout, let top = tabManager.splitPrimaryTab { return top }
        }
        return tabManager.activeTab
    }

    /// `isLightPage` / `showsFavoritesPage`: values just emitted by `statusBarTab`'s `@Published` properties, which
    /// still hold the old value while their publishers fire.
    /// `edgeLayout`: the active tab's just-emitted `pageEdgeLayout`.
    private func updateStatusBarStyle(isLightPage: Bool? = nil, showsFavoritesPage: Bool? = nil,
                                      edgeLayout: PageEdgeLayout? = nil) {
        let tab = statusBarTab
        let showsFavorites = showsFavoritesPage ?? tab.showsFavoritesPage
        // Bottom-bar layout, single page: a fixed header's colour fills the strip behind the clock, so its luminance
        // (not the page body's) decides the status bar style, e.g. white icons over threejs.org's dark header.
        let edge = edgeLayout ?? tab.pageEdgeLayout
        let headerColor: UIColor? = (bottomBarEnabled && !tabManager.isSplitViewActive && edge.obscuresTop)
            ? edge.topBarColor : nil
        // Like Safari: in the bottom-bar layout the status bar sits over the page, so match the page colour.
        // Otherwise follow the system appearance.
        // The tab overview is a full-screen cover over the root controller, so fall back to the system style there.
        if !showTabSwitcher && showsFavorites {
            StatusBarStyleStore.shared.style = effectiveChromeColorScheme == .dark ? .lightContent : .default
        } else if !showTabSwitcher && (bottomBarEnabled || BrowsingPrefs.isIPhoneDuo) {
            let isLight = isLightPage ?? tab.isLightPageBackground
            if let headerColor {
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                headerColor.getRed(&r, green: &g, blue: &b, alpha: &a)
                StatusBarStyleStore.shared.style = (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.55
                    ? .darkContent : .lightContent
            } else if effectiveChromeColorScheme == .dark && tab.pageBackgroundColor == nil {
                StatusBarStyleStore.shared.style = .lightContent
            } else {
                StatusBarStyleStore.shared.style = isLight ? .darkContent : .lightContent
            }
        } else {
            StatusBarStyleStore.shared.style = effectiveChromeColorScheme == .dark ? .lightContent : .default
        }
    }

    /// Every tab created from now on is configured (callbacks + rules + userscripts) before its first request, and
    /// joins the tabs that reload once the filter lists are ready.
    private func installTabConfigurator() {
        guard tabManager.tabConfigurator == nil else { return }
        tabManager.tabConfigurator = { tab in
            wire(tab)
            contentBlocker.configure(tab, userscripts: userscriptManager.buildWKUserScripts())
        }
    }

    private func wireTabCallbacks() {
        tabManager.tabs.forEach(wire)
    }

    private func wire(_ tab: BrowserTab) {
        tab.downloadManager = downloadManager
        tab.siteSettingsManager = siteSettingsManager
        // `weak tab`: these closures are stored on the tab itself, so a strong capture kept every closed tab alive.
        tab.onPageVisited = { [weak tab, weak historyManager = historyManager] title, url, isPrivate in
            Task { @MainActor in
                guard let tab, !tab.isDisappearing else { return }
                historyManager?.recordVisit(title: title, urlString: url, isPrivate: isPrivate)
            }
        }
        tab.onPageTitleChanged = { [weak tab, weak historyManager = historyManager] title, url, isPrivate in
            Task { @MainActor in
                guard let tab, !tab.isDisappearing else { return }
                historyManager?.updateTitle(title, urlString: url, isPrivate: isPrivate)
            }
        }
    }

    /// The find scripts return a JSON string `{count, current}` where `current` is 1-based.
    private func applyFindResult(_ result: Any?) {
        guard let json = result as? String,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            findMatchCount = 0
            findActiveIndex = 0
            return
        }
        let count = (dict["count"] as? NSNumber)?.intValue ?? 0
        let current = (dict["current"] as? NSNumber)?.intValue ?? 0
        findMatchCount = count
        findActiveIndex = max(0, current - 1)
    }

    /// Debounces typing so the (DOM-rewriting) search runs once per pause, and ignores out-of-order results.
    private func scheduleFindInPage() {
        findTask?.cancel()
        findGeneration += 1
        let generation = findGeneration
        let query = findQuery
        let tab = tabManager.activeTab
        if let previousID = findTabID, previousID != tab.id {
            tabManager.tabs.first { $0.id == previousID }?.liveWebView?
                .evaluateJavaScript(WebViewScripts.clearFindHighlightsScript, completionHandler: nil)
        }
        findTabID = tab.id
        let webView = tab.webView
        findTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, generation == findGeneration else { return }
            let result = try? await webView.evaluateJavaScript(WebViewScripts.findInPageScript(query: query))
            guard generation == findGeneration else { return }
            applyFindResult(result)
        }
    }

    private func stepFindInPage(_ delta: Int) {
        let generation = findGeneration
        let script = WebViewScripts.stepFindMatchScript(delta: delta)
        tabManager.activeTab.webView.evaluateJavaScript(script) { result, _ in
            // WebKit calls this on the main thread; hop explicitly to satisfy main-actor isolation.
            Task { @MainActor in
                guard generation == findGeneration else { return }
                applyFindResult(result)
            }
        }
    }

    private func closeFindInPage() {
        findTask?.cancel()
        findGeneration += 1
        let searched = findTabID.flatMap { id in tabManager.tabs.first { $0.id == id } } ?? tabManager.activeTab
        findTabID = nil
        // `liveWebView`: a tab that went to sleep has no highlights left, and clearing must not wake it.
        searched.liveWebView?.evaluateJavaScript(WebViewScripts.clearFindHighlightsScript, completionHandler: nil)
        findQuery = ""
        findMatchCount = 0
        findActiveIndex = 0
        withAnimation(.easeInOut(duration: 0.2)) {
            showFindInPage = false
        }
    }

    private func openReaderMode() {
        tabManager.activeTab.webView.evaluateJavaScript(WebViewScripts.extractReaderArticleScript) { result, _ in
            guard let jsonString = result as? String,
                  let data = jsonString.data(using: .utf8),
                  let article = try? JSONDecoder().decode(ReaderArticle.self, from: data) else {
                return
            }
            Task { @MainActor in
                readerArticle = article
            }
        }
    }
}

/// Compact Find-in-Page search bar with match counter and Next/Previous buttons.
private struct FindInPageBarView: View {
    var floating: Bool = false
    @Binding var query: String
    let matchCount: Int
    let activeIndex: Int
    let onSearch: () -> Void
    let onStep: (Int) -> Void
    let onClose: () -> Void
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                TextField("Find in page...", text: $query)
                    .focused($isFieldFocused)
                    // Opened from the menu: ready to type, like Safari. Not when it's rebuilt with a search in
                    // progress (layout change), so a dismissed keyboard doesn't come back.
                    .onAppear {
                        guard query.isEmpty else { return }
                        DispatchQueue.main.async { isFieldFocused = true }
                    }
                    .font(.system(size: 15))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .onChange(of: query) { _ in onSearch() }
                    .onSubmit { onStep(1) }

                if !query.isEmpty {
                    Text(matchCount == 0 ? "0/0" : "\(activeIndex + 1)/\(matchCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemFill).opacity(floating ? 0.6 : 1))
            .clipShape(RoundedRectangle(cornerRadius: floating ? 17 : 10, style: .continuous))

            Button { onStep(-1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 34, height: 34)
            }
            .disabled(matchCount == 0)

            Button { onStep(1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 34, height: 34)
            }
            .disabled(matchCount == 0)

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
                    .frame(width: 34, height: 34)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .modifier(ChromeBannerStyle(floating: floating, cornerRadius: 26, divider: false))
    }
}

/// Banners under the address bar: a flat strip in the top layout; a floating glass card above the
/// bottom glass bar (iOS 26 Safari).
private struct ChromeBannerStyle: ViewModifier {
    let floating: Bool
    var cornerRadius: CGFloat = 20
    var divider: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if floating {
            content
                .liquidGlass(.rounded(cornerRadius), interactive: false)
                .padding(.horizontal, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if divider {
            content
                .background(.bar)
                .overlay(Divider(), alignment: .bottom)
        } else {
            content.background(.bar)
        }
    }
}

/// Chrome-style compact in-page translation banner below the top bar.
private struct TranslateBarView: View {
    @ObservedObject var tab: BrowserTab
    var floating: Bool = false
    @AppStorage(PageTranslationBridge.targetLanguageKey) private var translateTargetLanguage = PageTranslationBridge.defaultTargetLanguageCode

    var body: some View {
        if !tab.isTranslationBannerDismissed && (tab.translationState != .idle || tab.isTranslating || tab.translatedLanguage != nil || tab.translateError != nil) {
            HStack(spacing: 10) {
                switch tab.translationState {
                case .translating:
                    ProgressView()
                        .controlSize(.small)
                    Text("Translating page…")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("Cancel") {
                        tab.showOriginalPage()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                case .translated(_, let targetLang):
                    Image(systemName: "translate")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                    Text(tab.isShowingOriginalTranslation ? "Original (\(targetLang) ready)" : "Translated to \(targetLang)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button(tab.isShowingOriginalTranslation ? "Show Translation" : "Show Original") {
                        tab.toggleOriginalTranslation()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                    Menu {
                        ForEach(PageTranslationBridge.targetLanguages, id: \.code) { lang in
                            Button {
                                tab.selectPersistentTargetLanguage(code: lang.code, name: lang.name)
                            } label: {
                                if translateTargetLanguage.caseInsensitiveCompare(lang.code) == .orderedSame {
                                    Label(lang.name, systemImage: "checkmark")
                                } else {
                                    Text(lang.name)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down.circle")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Button {
                        tab.isTranslationBannerDismissed = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                case .error(let err):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        tab.resetTranslationState(keepDetectedLanguage: true)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                case .idle:
                    if let err = tab.translateError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            tab.translateError = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(ChromeBannerStyle(floating: floating))
        }
    }
}

/// Non-blocking offer shown while the tab displays a standalone PDF, video or audio file (which WebKit would
/// otherwise only open / play): Download saves it to Downloads, X keeps viewing it in the browser.
private struct MediaDownloadBarView: View {
    @ObservedObject var tab: BrowserTab
    var floating: Bool = false

    var body: some View {
        if let offer = tab.mediaDownloadOffer {
            HStack(spacing: 10) {
                Image(systemName: offer.isStarted ? "checkmark.circle.fill" : offer.kind.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(offer.isStarted ? .green : .accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(offer.isStarted ? "Downloading…" : offer.kind.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                    Text(offer.filename)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if !offer.isStarted {
                    Button {
                        tab.downloadOfferedMedia()
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel("Download \(offer.filename)")
                    Button {
                        tab.mediaDownloadOffer = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Keep Viewing in Browser")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(ChromeBannerStyle(floating: floating))
            .animation(.easeInOut(duration: 0.2), value: offer.isStarted)
        }
    }
}

/// App Links set to Ask: after a tapped link to another site, offers to open it in its app (hides after a few seconds).
private struct AppLinkOfferBarView: View {
    @ObservedObject var tab: BrowserTab
    var floating: Bool = false

    var body: some View {
        if let url = tab.appLinkOffer {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                Text("Open \(url.host ?? "this link") in its app?")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Button("Open") { tab.openAppLinkOffer(always: false) }
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                if !tab.isPrivate {
                    Button("Always") { tab.openAppLinkOffer(always: true) }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                Button {
                    tab.appLinkOffer = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(ChromeBannerStyle(floating: floating))
            .task(id: url) {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if tab.appLinkOffer == url { tab.appLinkOffer = nil }
            }
        }
    }
}

/// "Open Copied Link": offered once per newly copied web link (in Prisim or another app) while the address bar is
/// focused; dismissed only on Open, X, or when the pasteboard changes to something else.
/// Watches only `CopiedLinkOffer`, so an offer never re-renders the rest of the browser.
private struct CopiedLinkBarView: View {
    @ObservedObject private var offer = CopiedLinkOffer.shared
    let hidden: Bool
    var floating: Bool = false
    let onOpen: () -> Void

    var body: some View {
        if offer.offerID != nil, !hidden {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                Text("Open Copied Link")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Button("Open", action: onOpen)
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                    .accessibilityLabel("Open Copied Link in New Tab")
                Button {
                    offer.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(ChromeBannerStyle(floating: floating))
        }
    }
}

/// Shown when pop-up blocking stopped a page from sending the tab to another site without a tap.
private struct BlockedRedirectBarView: View {
    @ObservedObject var tab: BrowserTab
    var floating: Bool = false

    var body: some View {
        if let url = tab.blockedRedirectURL {
            HStack(spacing: 10) {
                Image(systemName: "arrow.uturn.right.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                Text("Blocked redirect to \(url.host ?? "another site")")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Button("Open") { tab.openBlockedRedirect() }
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                Button {
                    tab.blockedRedirectURL = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(ChromeBannerStyle(floating: floating))
        }
    }
}

/// The side safe-area strips beside the page area. In Split View each strip follows the pane it borders: left /
/// right panes side by side, and the same top / bottom split as `SplitDuoView` when the panes are stacked.
private struct PageSideFills: View {
    let primary: BrowserTab
    let secondary: BrowserTab?
    let ratio: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    var forceSideBySide: Bool? = nil

    var body: some View {
        GeometryReader { geometry in
            if let secondary {
                if forceSideBySide ?? (geometry.size.width > geometry.size.height) {
                    let divider = SplitDuoView<EmptyView>.dividerThickness
                    let usable = max(1, geometry.size.width - leadingInset - trailingInset - divider)
                    let primaryWidth = (leadingInset + usable * ratio).rounded()
                    HStack(spacing: 0) {
                        PageSideFill(tab: primary)
                            .frame(width: primaryWidth)
                        Color(.secondarySystemBackground)
                            .frame(width: divider)
                        PageSideFill(tab: secondary)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    let divider = SplitDuoView<EmptyView>.dividerThickness
                    let usable = max(1, geometry.size.height - topInset - bottomInset - divider)
                    VStack(spacing: 0) {
                        PageSideFill(tab: primary)
                            .frame(height: (topInset + usable * ratio + divider / 2).rounded())
                        PageSideFill(tab: secondary)
                    }
                }
            } else {
                PageSideFill(tab: primary)
            }
        }
    }
}

/// iOS 26 Safari edge strips for the visible page (bottom-bar layout): the fixed header's colour behind the status bar
/// when the top edge is obscured, and the fixed bottom bar's colour (else the obscured header's, else the page
/// background) behind the floating bar when the bottom edge is. Observes only its tab, so `BrowserView` isn't re-evaluated for colour changes.
private struct PageEdgeStrips: View {
    @ObservedObject var tab: BrowserTab
    let topHeight: CGFloat
    let bottomHeight: CGFloat

    var body: some View {
        let layout = tab.showsFavoritesPage ? .edgeToEdge : tab.pageEdgeLayout
        VStack(spacing: 0) {
            if layout.obscuresTop, let color = layout.topBarColor {
                Color(color).frame(height: max(0, topHeight))
            }
            Spacer(minLength: 0)
            if layout.obscuresBottom {
                // No bottom bar of its own: a full-height app with an obscured header (threejs.org/examples)
                // continues that site chrome colour behind the floating bar, as Safari does.
                Color(layout.bottomBarColor ?? layout.topBarColor ?? tab.pageBackgroundColor ?? .systemBackground)
                    .frame(height: max(0, bottomHeight))
            }
        }
    }
}

/// Fills a side safe-area strip with the page's background: the Start Page's own backdrop on the Start Page, the
/// sampled page colour otherwise (system background until the page has been sampled).
private struct PageSideFill: View {
    @ObservedObject var tab: BrowserTab

    var body: some View {
        if tab.showsFavoritesPage {
            StartPageBackground(isPrivate: tab.isPrivate)
        } else if let color = tab.pageBackgroundColor {
            Color(color)
        } else {
            Color(.systemBackground)
        }
    }
}

private struct ChromeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TopChromeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Non-interactive host for an already-loaded neighbor `WKWebView` during a tab swipe.
private struct LiveTabSwipeWebView: UIViewRepresentable {
    static let containerTag = 0x57495045
    let webView: WKWebView

    func makeUIView(context: Context) -> Container {
        let container = Container()
        container.tag = Self.containerTag
        container.backgroundColor = .systemBackground
        attachIfOwned(container)
        return container
    }

    func updateUIView(_ container: Container, context: Context) {
        attachIfOwned(container)
    }

    static func dismantleUIView(_ container: Container, coordinator: ()) {
        for subview in container.subviews where subview.superview === container {
            subview.removeFromSuperview()
        }
    }

    private func attachIfOwned(_ container: Container) {
        guard webView.superview == nil || webView.superview === container else { return }
        if webView.superview !== container {
            // Keep the full-page frame the web view already has: the container is still zero-sized here, and
            // shrinking the web view to zero (and growing it back) made WebKit re-lay out and redraw the page as the
            // preview appeared. No autoresizing either: growing from a zero-sized container would double the frame.
            webView.autoresizingMask = []
            container.addSubview(webView)
            container.setNeedsLayout()
        }
    }

    /// Sizes the hosted web view to its bounds once SwiftUI has laid it out (never to an empty frame).
    final class Container: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            for subview in subviews where subview.frame != bounds { subview.frame = bounds }
        }
    }
}

/// A tab's last preview (or live unmounted `WKWebView` / Start Page / placeholder) for the tab-swipe transition.
private struct TabSwipePreview: View {
    @ObservedObject var tab: BrowserTab
    /// The real Start Page for `tab` (same insets as the live one), so the swap to it is seamless.
    let startPage: (BrowserTab) -> FavoritesStartView
    @State private var diskImage: UIImage?

    var body: some View {
        ZStack {
            if tab.showsFavoritesPage && tab.urlString.isEmpty {
                startPage(tab)
            } else if let liveWV = tab.liveWebView,
                      liveWV.superview == nil || liveWV.superview?.tag == LiveTabSwipeWebView.containerTag,
                      !tab.showsFavoritesPage {
                LiveTabSwipeWebView(webView: liveWV)
            } else if let snapshot = tab.snapshot ?? diskImage ?? tab.cachedCardThumbnail() {
                Color(.systemBackground)
                Image(uiImage: snapshot)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .clipped()
            } else {
                Color(.systemBackground)
                SiteIconView(urlString: tab.urlString, title: tab.title, size: 64, isPrivate: tab.isPrivate, isDisappearing: tab.isDisappearing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(tab.id)-\(tab.snapshotVersion)-\(tab.snapshot == nil)") {
            diskImage = nil
            let image = await tab.diskPreview()
            if !Task.isCancelled { diskImage = image }
        }
        .onDisappear { diskImage = nil }
    }
}

/// The saved preview of a tab that is waking up, over its still-empty web view until the page has committed and painted
/// (`BrowserTab.isAwaitingWakePaint`); otherwise a woken tab flashed blank. Laid out like `TabSwipePreview`, so a tab
/// swipe hands over without a jump. Touches pass through.
private struct WakingTabPreview: View {
    @ObservedObject var tab: BrowserTab
    @State private var diskImage: UIImage?

    var body: some View {
        ZStack {
            if tab.isAwaitingWakePaint, !tab.showsFavoritesPage, tab.pageError == nil,
               let image = tab.snapshot ?? diskImage ?? tab.cachedCardThumbnail() {
                // The clear base takes the page's size; the image fills it from the top without affecting layout.
                Color(.systemBackground)
                    .overlay(alignment: .top) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                    .clipped()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: tab.isAwaitingWakePaint)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: tab.isAwaitingWakePaint) {
            // Private and Disappearing previews exist only in memory (`diskPreview` returns nil for them).
            let image = tab.isAwaitingWakePaint ? await tab.diskPreview() : nil
            if !Task.isCancelled, tab.isAwaitingWakePaint { diskImage = image }
        }
        .onChange(of: tab.isAwaitingWakePaint) { waking in
            if !waking { diskImage = nil }
        }
    }
}

/// Owns a reference-type model for the lifetime of a view (`@StateObject`) without forwarding its changes: it never
/// publishes, so the owning view doesn't re-render when the wrapped object does. Views that display the object's
/// state observe it directly.
final class UnobservedOwner<Object: AnyObject>: ObservableObject {
    let object: Object
    init(_ object: Object) { self.object = object }
}

/// Live offsets of a tab swipe (see `BrowserView.tabSwipeOwner`). Only writes values that changed.
@MainActor
final class TabSwipeState: ObservableObject {
    /// The page's horizontal offset.
    @Published private(set) var offset: CGFloat = 0
    /// The address capsule's own (smaller) slide.
    @Published private(set) var capsuleOffset: CGFloat = 0
    /// Never moves: the capsule of the top layout's toolbar-only part, which doesn't follow tab swipes.
    static let resting = TabSwipeState()

    func set(offset: CGFloat, capsule: CGFloat) {
        if self.offset != offset { self.offset = offset }
        if capsuleOffset != capsule { capsuleOffset = capsule }
    }
}

/// Slides the page with a tab swipe. A modifier observing `TabSwipeState` itself, so a drag frame re-evaluates only
/// this (the page content it wraps is unchanged).
struct TabSwipeSlide: ViewModifier {
    @ObservedObject var state: TabSwipeState
    func body(content: Content) -> some View { content.offset(x: state.offset) }
}

/// The neighbouring tab's preview beside the sliding page; nothing while no swipe is in progress.
private struct TabSwipeNeighborLayer: View {
    @ObservedObject var state: TabSwipeState
    /// Page width plus the gap between the pages.
    let spacing: CGFloat
    let cornerRadius: CGFloat
    /// The tab revealed by a swipe of this offset (nil at either end of the tab list).
    let neighbor: (CGFloat) -> BrowserTab?
    let startPage: (BrowserTab) -> FavoritesStartView

    /// The incoming page squares its corners over the last stretch of its slide, reaching 0 exactly when it fills
    /// the screen: the live page swapped in after a committed swipe is unclipped, so a 44 pt rounded preview
    /// otherwise snapped square on the swap frame.
    private var arrivingCornerRadius: CGFloat {
        let remaining = max(0, spacing - abs(state.offset))
        return cornerRadius * min(1, remaining / 140)
    }

    var body: some View {
        if state.offset != 0 {
            if let tab = neighbor(state.offset) {
                let side: CGFloat = state.offset < 0 ? 1 : -1
                TabSwipePreview(tab: tab, startPage: startPage)
                    .clipShape(RoundedRectangle(cornerRadius: arrivingCornerRadius, style: .continuous))
                    .offset(x: state.offset + side * spacing)
                    .allowsHitTesting(false)
            } else if state.offset < 0 {
                // Past the last tab on the trailing edge: show a subtle `+` New Tab indicator.
                let progress = min(1, max(0, (abs(state.offset) - 20) / 70))
                ZStack {
                    Color(.systemGroupedBackground)
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(progress >= 1 ? 0.95 : 0.16))
                                .frame(width: 64, height: 64)
                            Image(systemName: "plus")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundColor(progress >= 1 ? .white : .accentColor)
                        }
                        .scaleEffect(0.85 + 0.15 * progress)
                        Text("New Tab")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    .opacity(Double(progress))
                }
                .clipShape(RoundedRectangle(cornerRadius: arrivingCornerRadius, style: .continuous))
                .offset(x: state.offset + spacing)
                .allowsHitTesting(false)
            }
        }
    }
}

/// Diagnostics sharing prompt + update prompt alerts for `BrowserView`.
private struct DiagnosticsAndUpdateAlerts: ViewModifier {
    @Binding var showDiagnosticsPrompt: Bool
    @Binding var updatePrompt: UpdateChecker.UpdateInfo?
    @ObservedObject var updateChecker: UpdateChecker
    let answerDiagnosticsPrompt: (Bool) -> Void
    let presentUpdatePromptIfNeeded: (UpdateChecker.UpdateInfo?) -> Void

    private func respond(_ action: UpdateChecker.Action) {
        updateChecker.handle(action)
        updatePrompt = nil
    }

    func body(content: Content) -> some View {
        content
            .alert("Help Improve Prisim", isPresented: $showDiagnosticsPrompt) {
                Button("No Thanks", role: .cancel) { answerDiagnosticsPrompt(false) }
                Button("Share") { answerDiagnosticsPrompt(true) }
            } message: {
                Text("Would you like to share anonymous, privacy-safe diagnostics to help improve Prisim?")
            }
            .onReceive(updateChecker.$pendingUpdate) { pending in
                guard pending != nil else { return }
                presentUpdatePromptIfNeeded(pending)
            }
            .alert(
                updatePrompt?.title ?? "Update Available",
                isPresented: Binding(get: { updatePrompt != nil }, set: { if !$0 { updatePrompt = nil } }),
                presenting: updatePrompt
            ) { _ in
                Button("Update Now") { respond(.updateNow) }
                Button("Remind Me Later", role: .cancel) { respond(.remindLater) }
                Button("Don't Show Again", role: .destructive) { respond(.dontShowAgain) }
            } message: { info in
                Text(info.message)
            }
    }
}

/// Pure optical progressive blur for the top status-bar area.
/// Uses `CABackdropLayer` + `CAFilter("variableBlur")` directly with zero material/white tint so scrolled
/// content shifts cleanly from sharp (just below the icons) to heavy Gaussian blur at the top edge.
private struct StatusBarVariableBlur: UIViewRepresentable {
    var maxBlurRadius: CGFloat = 16

    func makeUIView(context: Context) -> VariableBlurView {
        VariableBlurView(maxBlurRadius: maxBlurRadius)
    }

    func updateUIView(_ uiView: VariableBlurView, context: Context) {
        uiView.maxBlurRadius = maxBlurRadius
    }

    final class VariableBlurView: UIView {
        var maxBlurRadius: CGFloat {
            didSet {
                if oldValue != maxBlurRadius { updateFilter() }
            }
        }

        override class var layerClass: AnyClass {
            NSClassFromString("CABackdropLayer") ?? CALayer.self
        }

        init(maxBlurRadius: CGFloat) {
            self.maxBlurRadius = maxBlurRadius
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            layer.backgroundColor = UIColor.clear.cgColor
            layer.masksToBounds = true
            updateFilter()
        }

        required init?(coder: NSCoder) {
            self.maxBlurRadius = 16
            super.init(coder: coder)
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            layer.masksToBounds = true
            updateFilter()
        }

        private func updateFilter() {
            guard NSClassFromString("CABackdropLayer") != nil,
                  let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else {
                layer.filters = nil
                return
            }
            let selector = NSSelectorFromString("filterWithType:")
            guard filterClass.responds(to: selector) else {
                layer.filters = nil
                return
            }

            if let variableBlur = filterClass.perform(selector, with: "variableBlur")?.takeUnretainedValue() as? NSObject,
               let maskImage = Self.makeVerticalMaskImage() {
                variableBlur.setValue(maxBlurRadius, forKey: "inputRadius")
                variableBlur.setValue(maskImage, forKey: "inputMaskImage")
                variableBlur.setValue(true, forKey: "inputNormalizeEdges")
                layer.filters = [variableBlur]
                layer.mask = nil
            } else if let gaussianBlur = filterClass.perform(selector, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject {
                gaussianBlur.setValue(maxBlurRadius, forKey: "inputRadius")
                gaussianBlur.setValue(true, forKey: "inputNormalizeEdges")
                layer.filters = [gaussianBlur]
                let mask = CAGradientLayer()
                mask.frame = bounds
                mask.colors = [
                    UIColor.black.cgColor,
                    UIColor.black.withAlphaComponent(0.75).cgColor,
                    UIColor.black.withAlphaComponent(0.25).cgColor,
                    UIColor.clear.cgColor
                ]
                mask.locations = [0.0, 0.42, 0.78, 1.0]
                layer.mask = mask
            }
            layer.setValue(1.0, forKey: "scale")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.mask?.frame = bounds
        }

        /// Generates a 1×256 alpha gradient CGImage:
        /// top (y=0) = opaque (full blur / mushy), bottom (y=height) = transparent (0 blur / sharp).
        private static func makeVerticalMaskImage() -> CGImage? {
            let width = 1
            let height = 256
            let bytesPerRow = width * 4
            var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
            for y in 0..<height {
                // t = 0 at top edge (max blur), t = 1 at bottom edge (sharp)
                let t = CGFloat(y) / CGFloat(height - 1)
                // Quadratic ramp: nearly sharp at the bottom of the icons, softly blurred only toward the top edge.
                let strength = pow(max(0, 1 - t), 2.0)
                let alpha = UInt8((strength * 255).rounded())
                let offset = y * bytesPerRow
                pixels[offset + 0] = alpha
                pixels[offset + 1] = alpha
                pixels[offset + 2] = alpha
                pixels[offset + 3] = alpha
            }
            guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }
    }
}
