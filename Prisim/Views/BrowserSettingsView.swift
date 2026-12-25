import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// App-wide appearance override, persisted as `ag_appearance` and applied to the key window.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Applies the override to every window of the app (sheets and full-screen covers inherit it).
    @MainActor
    static func apply(_ rawValue: String) {
        let style = (AppAppearance(rawValue: rawValue) ?? .system).interfaceStyle
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.forEach { $0.overrideUserInterfaceStyle = style }
        }
    }
}

/// Browser settings sheet: an iOS Settings-style root list (Customization, Spark AI, Privacy, Extensions,
/// Task Manager, Diagnostics & Support) that pushes into a detail page per section.
struct BrowserSettingsView: View {
    enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
        case customization, ai, privacy, extensions, taskManager, diagnostics

        var id: String { rawValue }

        var title: String {
            switch self {
            case .customization: return String(localized: "Customization")
            case .ai: return String(localized: "Spark AI")
            case .privacy: return String(localized: "Privacy")
            case .extensions: return String(localized: "Extensions / Userscripts")
            case .taskManager: return String(localized: "Task Manager")
            case .diagnostics: return String(localized: "Diagnostics & Support")
            }
        }

        var icon: String {
            switch self {
            case .customization: return "paintbrush.fill"
            case .ai: return "sparkles"
            case .privacy: return "hand.raised.fill"
            case .extensions: return "puzzlepiece.extension.fill"
            case .taskManager: return "cpu"
            case .diagnostics: return "stethoscope"
            }
        }

        var tint: Color {
            switch self {
            case .customization: return .blue
            case .ai: return .purple
            case .privacy: return .teal
            case .extensions: return .orange
            case .taskManager: return .green
            case .diagnostics: return .indigo
            }
        }
    }

    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var contentBlocker: ContentBlockerManager
    @ObservedObject var agentController: AgentTakeoverController
    @ObservedObject var userscriptManager: UserscriptManager
    @ObservedObject var siteSettingsManager: SiteSettingsManager
    /// Keeps the Proxy / Tor Relay row's "On" badge current.
    @ObservedObject private var proxyRelay = ProxyRelayManager.shared
    /// Shared WebExtension settings (e.g. Allow Extensions in Private Mode).
    @ObservedObject private var webExtensions = WebExtensionManager.shared
    @ObservedObject var historyManager: HistoryManager
    @ObservedObject var downloadManager: DownloadManager
    /// Bookmarks / Favorites for Backup & Restore (not observed: Settings shows no bookmark state).
    let bookmarksManager: BookmarksManager
    /// API keys and bridge token (Keychain-backed).
    @ObservedObject private var secrets = SecretStore.shared
    /// The current provider configuration, used to refresh the model list and quota.
    let agentConfig: AgentRunConfig
    /// Masks Private tab titles in the Task Manager while Private Browsing is locked.
    let hidePrivateContent: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    /// Section to open straight into on first appear (`.customization` just shows the root list unless
    /// `pushesInitialTab` is true, which `-AGOpenSettingsTab` uses).
    private let initialTab: SettingsTab
    /// True when the requested section (including Customization) is pushed at once instead of starting at the root.
    private let pushesInitialTab: Bool
    /// Navigation path of the settings stack (root list -> section detail).
    @State private var path: [SettingsTab] = []
    @State private var didApplyInitialTab = false
    /// `settingsRoot`'s `.task` runs once: `.task` restarts every time the root list reappears (each "< Settings").
    @State private var didRunInitialTask = false
    @State private var showCustomBlocklists = false
    @State private var didOpenCustomBlocklistsFromLaunch = false
    @State private var showClearConfirmation = false
    @State private var showCloseAllAndClearConfirmation = false
    @State private var clearedBanner = false
    /// Time range of the last Clear Browsing Data run (drives the confirmation banner).
    @State private var lastClearedRange: BrowsingDataTimeRange = .allTime
    @State private var showResetPromptConfirmation = false
    @State private var showClearChatsConfirmation = false

    // Backup & Restore
    @State private var backupDocument: PrisimBackupDocument?
    @State private var isPreparingBackup = false
    @State private var showBackupImporter = false
    @State private var isImportingBackup = false
    @State private var backupAlert: BackupAlert?

    // Diagnostics
    @AppStorage(DiagnosticsManager.enabledKey) private var diagnosticsEnabled = DiagnosticsManager.enabledDefault
    /// "accepted" / "declined" / "" (not answered yet).
    @AppStorage(DiagnosticsManager.shareConsentKey) private var diagnosticsShareConsent = ""
    @State private var diagnosticsReport: DiagnosticsReportFile?
    @State private var isExportingDiagnostics = false
    @State private var diagnosticsExportFailed = false
    @State private var showClearDiagnosticsConfirmation = false
    @State private var diagnosticsCleared = false
    @State private var showReportIssueSheet = false

    // Customization
    @AppStorage(AppDefaults.bottomBarEnabledKey) private var bottomBarEnabled = AppDefaults.bottomBarEnabled
    @AppStorage(AppDefaults.appearanceKey) private var appearance = AppDefaults.appearance.rawValue
    @AppStorage(GlassSettings.liquidGlassEnabledKey) private var liquidGlassEnabled = GlassSettings.liquidGlassEnabledDefault
    @AppStorage(GlassSettings.frostedBlurKey) private var frostedBlur = GlassSettings.frostedBlurDefault
    @AppStorage(GlassSettings.frostedTintOpacityKey) private var frostedTintOpacity = GlassSettings.frostedTintOpacityDefault
    @AppStorage(GlassSettings.frostedTintHexKey) private var frostedTintHex = GlassSettings.frostedTintHexDefault
    @AppStorage(GlassSettings.frostedRimKey) private var frostedRim = GlassSettings.frostedRimDefault
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.defaultLayout.rawValue
    @AppStorage(BrowsingPrefs.splitViewEnabledKey) private var splitViewEnabled = BrowsingPrefs.defaultSplitViewEnabled
    @AppStorage(BrowsingPrefs.splitViewOutlineKey) private var splitViewOutlineEnabled = true
    @AppStorage(PageTranslationBridge.autoTranslateKey) private var autoTranslatePages = PageTranslationBridge.autoTranslateDefault
    @AppStorage(PageTranslationBridge.targetLanguageKey) private var translateTargetLanguage = PageTranslationBridge.defaultTargetLanguageCode
    @AppStorage(SearchEngine.storageKey) private var searchEngine = SearchEngine.defaultEngine.rawValue
    @AppStorage("ag_startupBehavior") private var startupBehavior: String = "lastPage"
    @AppStorage(WebsiteDarkMode.globalKey) private var websiteDarkMode = WebsiteDarkMode.defaultEnabled
    @AppStorage(BrowserChromeState.hideOnScrollKey) private var hideBarOnScroll = true
    @AppStorage(WebViewHostView.pullToRefreshKey) private var pullToRefresh = WebViewHostView.pullToRefreshDefault
    @AppStorage(InputAutoZoom.storageKey) private var disableInputAutoZoom = InputAutoZoom.defaultEnabled
    @AppStorage(BrowserTab.allowsLinkPreviewKey) private var allowsLinkPreview = true
    @AppStorage(MayoThemeKeys.preset) private var mayoThemePreset = MayoThemeKeys.defaultPreset.rawValue
    @AppStorage(MayoThemeKeys.bgHex) private var mayoCustomBgHex = MayoThemeKeys.defaultBgHex
    @AppStorage(MayoThemeKeys.bgOpacity) private var mayoCustomBgOpacity = MayoThemeKeys.defaultBgOpacity
    @AppStorage(MayoThemeKeys.textHex) private var mayoCustomTextHex = MayoThemeKeys.defaultTextHex
    @AppStorage(MayoThemeKeys.accentHex) private var mayoCustomAccentHex = MayoThemeKeys.defaultAccentHex
    @AppStorage(MayoThemeKeys.bubbleHex) private var mayoCustomBubbleHex = MayoThemeKeys.defaultBubbleHex
    @AppStorage(MayoThemeKeys.snowflakes) private var mayoCustomSnowflakes = false
    @AppStorage(MayoThemeKeys.imageDimming) private var mayoCustomImageDimming = MayoThemeKeys.defaultImageDimming
    @AppStorage(MayoThemeKeys.imageVersion) private var mayoCustomImageVersion = 0
    /// A file-existence check: this initializer runs on every re-init of the view (each parent re-render while
    /// Settings is open), and `load()` read and fully decoded the JPEG each time on the main thread.
    @State private var hasCustomBgImage = MayoDrawerBackgroundImageStore.hasStoredImage

    // Privacy
    @AppStorage("ag_lockApp") private var lockApp = false
    @AppStorage("ag_lockPrivateTabs") private var lockPrivateTabs = false
    @AppStorage("ag_disableAIInPrivateTabs") private var disableAIInPrivateTabs = true
    @AppStorage(NavigationPrivacy.httpsOnlyKey) private var httpsOnly = false
    @AppStorage(SponsorBlock.enabledKey) private var sponsorBlockEnabled = SponsorBlock.defaultEnabled
    @AppStorage(HistoryRetention.storageKey) private var historyRetentionDays = HistoryRetention.forever.rawValue

    // AI
    @AppStorage("ag_aiEnabled") private var aiEnabled = true
    @AppStorage("bridgeMode") private var bridgeMode = AgentDefaults.provider.rawValue
    @AppStorage("selectedAgentModel") private var selectedAgentModel = AgentDefaults.model
    @AppStorage("bridgeServerURL") private var macBridgeURL = AgentDefaults.macBridgeURL
    @AppStorage("cloudBridgeURL") private var cloudBridgeURL = AgentDefaults.cloudBridgeURL
    @AppStorage("ag_systemPrompt") private var systemPrompt = AgentDefaults.systemPrompt
    @AppStorage("ag_maxSteps") private var maxSteps = AgentDefaults.maxSteps
    /// Last finite step budget, restored when "Unlimited Steps" is switched off.
    @AppStorage("ag_lastFiniteMaxSteps") private var lastFiniteMaxSteps = AgentDefaults.maxSteps
    @State private var maxStepsText = ""
    @FocusState private var maxStepsFieldFocused: Bool
    @AppStorage("ag_agentScreenshotWhenStuck") private var agentScreenshotWhenStuck = false
    @AppStorage(ChatRetention.storageKey) private var chatRetentionRaw = ChatRetention.defaultRetention.rawValue
    @AppStorage(AgentDefaults.dontSaveChatsKey) private var dontSaveChats = AgentDefaults.dontSaveChats
    @AppStorage("ollamaBaseURL") private var ollamaBaseURL = AgentDefaults.ollamaBaseURL
    @AppStorage("ollamaModel") private var ollamaModel = AgentDefaults.ollamaModel
    @State private var newCustomModelID = ""
    @State private var newCustomModelName = ""
    @State private var newCustomThinkingLevel = ""

    init(
        tabManager: BrowserTabManager,
        contentBlocker: ContentBlockerManager,
        agentController: AgentTakeoverController,
        userscriptManager: UserscriptManager,
        siteSettingsManager: SiteSettingsManager,
        historyManager: HistoryManager,
        downloadManager: DownloadManager,
        bookmarksManager: BookmarksManager,
        initialTab: SettingsTab = .customization,
        pushInitialTab: Bool = false,
        agentConfig: AgentRunConfig,
        hidePrivateContent: Bool = false
    ) {
        self.tabManager = tabManager
        self.hidePrivateContent = hidePrivateContent
        self.contentBlocker = contentBlocker
        self.agentController = agentController
        self.userscriptManager = userscriptManager
        self.siteSettingsManager = siteSettingsManager
        self.historyManager = historyManager
        self.downloadManager = downloadManager
        self.bookmarksManager = bookmarksManager
        self.agentConfig = agentConfig
        self.initialTab = initialTab
        let pushesInitialTab = pushInitialTab || initialTab != .customization
        self.pushesInitialTab = pushesInitialTab
        _path = State(initialValue: pushesInitialTab ? [initialTab] : [])
    }

    var body: some View {
        settingsNavigation
            .onChange(of: appearance) { newValue in
                AppAppearance.apply(newValue)
            }
    }

    /// iOS 16+: a path-driven `NavigationStack`. iOS 15: a stack `NavigationView` whose rows are
    /// `NavigationLink(tag:selection:)`s bound to the same `path`, so deep links (`initialTab`) work on both.
    @ViewBuilder
    private var settingsNavigation: some View {
        Group {
            if #available(iOS 16.0, *) {
                NavigationStack(path: $path) {
                    settingsRoot
                        .navigationDestination(for: SettingsTab.self) { tab in
                            destination(for: tab)
                        }
                }
            } else {
                NavigationView { settingsRoot }
                    .navigationViewStyle(.stack)
            }
        }
        .sheet(item: $diagnosticsReport) { report in
            ShareSheet(items: [report.url])
        }
        .sheet(isPresented: $showReportIssueSheet) {
            ReportIssueSheet(healthProvider: { diagnosticsHealth() })
        }
        .alert("Couldn't Export Diagnostics", isPresented: $diagnosticsExportFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var settingsRoot: some View {
        rootList
            .navigationTitle(Text("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneToolbarItem }
            .onAppear(perform: applyInitialTabOnce)
            .task(id: initialTab) {
                guard !didRunInitialTask else { return }
                didRunInitialTask = true
                // iOS 15 only (see `applyInitialTabOnce`).
                if #available(iOS 16.0, *) {} else if pushesInitialTab && path.isEmpty {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    path = [initialTab]
                }
                #if DEBUG
                // `-AGExportDiagnostics YES` / `-AGClearDiagnostics YES` (with `-AGOpenSettingsTab customization`).
                if UserDefaults.standard.bool(forKey: "AGClearDiagnostics") {
                    DiagnosticsManager.shared.clearData()
                    diagnosticsCleared = true
                }
                if UserDefaults.standard.bool(forKey: "AGExportDiagnostics") {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await exportDiagnostics()
                }
                if UserDefaults.standard.bool(forKey: "AGOpenGlassSettings") {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    path = [.customization]
                }
                if UserDefaults.standard.bool(forKey: "AGOpenCustomization") {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    path = [.customization]
                }
                #endif
            }
    }

    /// iOS 15 bridge between `NavigationLink(tag:selection:)` and the one-level `path`.
    private var legacySelection: Binding<SettingsTab?> {
        Binding(
            get: { path.last },
            set: { path = $0.map { [$0] } ?? [] }
        )
    }

    private func sectionRowLabel(_ tab: SettingsTab) -> some View {
        HStack(spacing: 12) {
            SettingsIconTile(systemName: tab.icon, color: tab.tint)
            Text(tab.title)
                .foregroundColor(.primary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func sectionRow(_ tab: SettingsTab) -> some View {
        if #available(iOS 16.0, *) {
            NavigationLink(value: tab) { sectionRowLabel(tab) }
        } else {
            NavigationLink(tag: tab, selection: legacySelection) {
                destination(for: tab)
            } label: {
                sectionRowLabel(tab)
            }
        }
    }

    /// Native iOS Settings-style root: one row per section, each with a coloured icon tile.
    private var rootList: some View {
        List {
            Section {
                ForEach(SettingsTab.allCases) { tab in
                    sectionRow(tab)
                }
            }

            Section {} footer: {
                Text(versionFooter)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
        }
        .listStyle(.insetGrouped)
    }

    private var communitySupportSection: some View {
        Section {
            ForEach(CommunityLink.allCases) { link in
                Button {
                    openURL(link.url)
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconTile(systemName: link.icon, color: link.tint)
                        Text(link.title)
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Community & Support")
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Toggle(isOn: $diagnosticsEnabled) {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "stethoscope", color: .gray)
                    Text("Diagnostics Logging")
                }
            }
            .onChange(of: diagnosticsEnabled) {
                DiagnosticsManager.shared.enabledDidChange($0)
                // Attach / drop the page JS error capture script.
                contentBlocker.diagnosticsSettingDidChange()
            }

            diagnosticsSharingRow

            Button {
                showReportIssueSheet = true
            } label: {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "exclamationmark.bubble.fill", color: .orange)
                    Text("Report an Issue")
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("ReportIssue")

            Button {
                Task { await exportDiagnostics() }
            } label: {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "square.and.arrow.up", color: .blue)
                    Text("Export Diagnostics")
                        .foregroundColor(.primary)
                    Spacer()
                    if isExportingDiagnostics { ProgressView() }
                }
                .padding(.vertical, 2)
            }
            .disabled(isExportingDiagnostics)
            .accessibilityIdentifier("ExportDiagnostics")

            Button {
                showClearDiagnosticsConfirmation = true
            } label: {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "trash.fill", color: .red)
                    Text(diagnosticsCleared ? "Diagnostics Data Cleared" : "Clear Diagnostics Data")
                        .foregroundColor(diagnosticsCleared ? .secondary : .red)
                    Spacer()
                    if diagnosticsCleared {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .transition(.opacity)
                    }
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("ClearDiagnostics")
            // On the button, so the dialog (a popover on iOS 26+) points at it rather than the middle of the list.
            .confirmationDialog(
                "Clear Diagnostics Data?",
                isPresented: $showClearDiagnosticsConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear Diagnostics Data", role: .destructive) {
                    DiagnosticsManager.shared.clearData()
                    withAnimation { diagnosticsCleared = true }
                    Haptics.success()
                    Task {
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        withAnimation { diagnosticsCleared = false }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes recorded app events, saved crash reports and exported diagnostics files.")
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Records app errors and events (no browsing history, URLs, page titles, cookies or API keys). With Share Anonymous Diagnostics on, a redacted report is sent to help improve Prisim; otherwise nothing leaves this device unless you share an exported report.")
        }
    }

    /// Unanswered: the same question as the first-launch prompt, with Share / No Thanks. Answered: a toggle.
    @ViewBuilder
    private var diagnosticsSharingRow: some View {
        if DiagnosticsManager.ShareConsent(rawValue: diagnosticsShareConsent) == nil {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "paperplane.fill", color: .green)
                    Text("Would you like to share anonymous, privacy-safe diagnostics to help improve Prisim?")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    Button("No Thanks") { answerDiagnosticsSharing(false) }
                        .buttonStyle(.bordered)
                    Button("Share") { answerDiagnosticsSharing(true) }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, 4)
        } else {
            Toggle(isOn: Binding(
                get: { diagnosticsShareConsent == DiagnosticsManager.ShareConsent.accepted.rawValue },
                set: { answerDiagnosticsSharing($0) }
            )) {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "paperplane.fill", color: .green)
                    Text("Share Anonymous Diagnostics")
                }
            }
            .accessibilityIdentifier("ShareDiagnostics")
        }
    }

    private func answerDiagnosticsSharing(_ share: Bool) {
        if share {
            DiagnosticsManager.shared.acceptSharing()
        } else {
            DiagnosticsManager.shared.declineSharing()
        }
        UserDefaults.standard.set(true, forKey: "ag_diagnosticsPromptShown")
        contentBlocker.diagnosticsSettingDidChange()
    }

    private func exportDiagnostics() async {
        isExportingDiagnostics = true
        defer { isExportingDiagnostics = false }
        if let url = await DiagnosticsManager.shared.exportReportFile(health: diagnosticsHealth()) {
            diagnosticsReport = DiagnosticsReportFile(url: url)
        } else {
            diagnosticsExportFailed = true
        }
    }

    /// Counts and states only: no tab URLs or titles, list sources, file names or extension names.
    private func diagnosticsHealth() -> DiagnosticsManager.SubsystemHealth {
        .collect(
            tabManager: tabManager,
            contentBlocker: contentBlocker,
            userscriptManager: userscriptManager,
            downloadManager: downloadManager
        )
    }

    /// "Prisim 1.2 · Open Source", or "Prisim · Open Source" when the bundle has no version.
    private var versionFooter: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        if let version, !version.isEmpty {
            return String(localized: "Prisim \(version) · Open Source")
        }
        return String(localized: "Prisim · Open Source")
    }

    @ToolbarContentBuilder
    private var doneToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                dismiss()
            } label: {
                Text("Done")
            }
            .compatFontWeight(.semibold)
        }
    }

    @ViewBuilder
    private func destination(for tab: SettingsTab) -> some View {
        switch tab {
        case .customization:
            ScrollViewReader { proxy in
                Form { customizationSections }
                    .navigationTitle(tab.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { doneToolbarItem }
                #if DEBUG
                    // Launch argument `-AGOpenGlassSettings YES`: Customization scrolled to Glass (screenshots).
                    .task {
                        guard UserDefaults.standard.bool(forKey: "AGOpenGlassSettings") else { return }
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        withAnimation { proxy.scrollTo(Self.glassSectionID, anchor: .top) }
                    }
                #endif
            }
        case .ai:
            Form { aiSections }
                .navigationTitle(tab.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
                // Re-runs when AI is toggled, the provider changes, or the credential/base URL changes. The short
                // delay coalesces typing in key/URL fields; an unchanged config reuses the cached model list.
                .task(id: "\(aiEnabled)|\(AgentTakeoverController.modelsCacheFingerprint(for: agentConfig))") {
                    guard aiEnabled else { return }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled else { return }
                    await agentController.refreshModels(config: agentConfig)
                    // The quota endpoint only exists on the Antigravity bridge.
                    if provider.isBridge {
                        await agentController.refreshUsage(bridgeBaseURL: agentConfig.bridgeBaseURL, bridgeToken: agentConfig.bridgeToken)
                    }
                }
                .confirmationDialog(
                    "Reset the system prompt to Spark's default?",
                    isPresented: $showResetPromptConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Reset to Default", role: .destructive) {
                        systemPrompt = AgentDefaults.systemPrompt
                    }
                    Button("Cancel", role: .cancel) {}
                }
        case .privacy:
            Form { privacySections }
                .onAppear {
                    #if DEBUG
                    // `-AGTestDNSProvider adguard|mullvad|nextdns|quad9`: runs the System DNS Protection menu action
                    // (simctl has no touch injection).
                    if let raw = UserDefaults.standard.string(forKey: "AGTestDNSProvider"),
                       let provider = SystemDNSProvider(rawValue: raw) {
                        UserDefaults.standard.removeObject(forKey: "AGTestDNSProvider")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { openDNSProvider(provider) }
                    }
                    #endif
                }
                .navigationTitle(tab.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
                // Launch argument `-AGOpenCustomBlocklists YES` (with `-AGOpenSettingsTab privacy`): screenshots.
                .compatNavigationDestination(isPresented: $showCustomBlocklists) {
                    CustomBlocklistsView(manager: contentBlocker.customBlocklists, blockAnnoyances: $contentBlocker.blockAnnoyances)
                }
                .task {
                    guard !didOpenCustomBlocklistsFromLaunch,
                          UserDefaults.standard.bool(forKey: "AGOpenCustomBlocklists") else { return }
                    didOpenCustomBlocklistsFromLaunch = true
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    showCustomBlocklists = true
                }
                .confirmationDialog(
                    "Clear Browsing Data",
                    isPresented: $showClearConfirmation,
                    titleVisibility: .visible
                ) {
                    ForEach(BrowsingDataTimeRange.allCases) { range in
                        Button("Clear \(range.title)", role: .destructive) {
                            Haptics.warning()
                            Task { await clearBrowsingData(range) }
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Last Hour and Today remove website data, cookies, caches and history from that period. All Time also removes Spark chat history, downloaded files and site settings. Bookmarks, userscripts and API keys are kept.")
                }
        case .extensions:
            ExtensionsSettingsView(userscriptManager: userscriptManager)
                // Like the other sections. `.automatic` went large when Settings opened straight on Extensions, and
                // that large title was drawn over the first row.
                .navigationBarTitleDisplayMode(.inline)
        case .taskManager:
            // Pushed onto this stack; Done / switching tabs closes the whole Settings sheet.
            TaskManagerView(
                tabManager: tabManager,
                downloadManager: downloadManager,
                contentBlocker: contentBlocker,
                agentController: agentController,
                hidePrivateContent: hidePrivateContent,
                embedded: true,
                onClose: { dismiss() }
            )
        case .diagnostics:
            Form {
                diagnosticsSection
                communitySupportSection
            }
            .navigationTitle(tab.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneToolbarItem }
        }
    }

    /// Opens straight into the requested section the first time the sheet appears; `< Settings` still goes back.
    private func applyInitialTabOnce() {
        guard !didApplyInitialTab else { return }
        didApplyInitialTab = true
        guard pushesInitialTab else { return }
        // iOS 16+: `NavigationStack` already starts on `initialTab` (the path set in `init`). Pushing it again here
        // while the sheet was presenting stacked the section twice, so the first "< Settings" seemed to do nothing.
        if #available(iOS 16.0, *) { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path = [initialTab]
        }
    }

    // MARK: - Customization

    private var isDuoUnfoldedNow: Bool {
        BrowsingPrefs.isIPhoneDuo && min(UIScreen.main.bounds.width, UIScreen.main.bounds.height) >= 600
    }

    @ViewBuilder
    private var customizationSections: some View {
        Section {
            Picker(selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("Theme", icon: "circle.lefthalf.filled", tint: .indigo)
            }
            .pickerStyle(.menu)

            Toggle(isOn: $websiteDarkMode) {
                settingLabel(
                    "Website Dark Mode",
                    subtitle: WebsiteDarkMode.isAvailable
                        ? "Shows websites in dark colors. Turn it on or off for a single site from the page menu."
                        : "Unavailable in this build.",
                    icon: "moon.fill",
                    tint: .indigo
                )
            }
            .disabled(!WebsiteDarkMode.isAvailable)

            NavigationLink {
                Form { mayoThemeSection }
                    .navigationTitle("Spark AI Drawer")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { doneToolbarItem }
            } label: {
                HStack {
                    settingLabel("Spark AI Drawer", icon: "sparkles", tint: .purple)
                    Spacer()
                    Text((MayoThemePreset(rawValue: mayoThemePreset) ?? MayoThemeKeys.defaultPreset).title)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("System follows your device's Light and Dark mode. Private tabs always use a dark interface.")
        }

        Section {
            if isDuoUnfoldedNow {
                HStack {
                    settingLabel("Address Bar", icon: "dock.rectangle", tint: .blue)
                    Spacer()
                    Text("Top Tab Bar")
                        .foregroundColor(.secondary)
                }
            } else {
                Picker(selection: $bottomBarEnabled) {
                    Text("Top").tag(false)
                    Text("Bottom (Recommended)").tag(true)
                } label: {
                    settingLabel("Address Bar", icon: "dock.rectangle", tint: .blue)
                }
                .pickerStyle(.menu)
            }

            if !isDuoUnfoldedNow {
                NavigationLink {
                    ToolbarCustomizationView()
                } label: {
                    settingLabel("Customize Toolbar", icon: "slider.horizontal.below.rectangle", tint: .blue)
                }
            }

            Toggle(isOn: $hideBarOnScroll) {
                settingLabel(
                    "Hide Toolbar on Scroll",
                    subtitle: "The bars shrink while you scroll down and come back when you scroll up or tap the address.",
                    icon: "rectangle.compress.vertical",
                    tint: .blue
                )
            }

            NavigationLink {
                TabsGesturesSettingsView(tabManager: tabManager)
            } label: {
                settingLabel(
                    "Tabs & Gestures",
                    subtitle: "Auto-close, opening links, shake to undo and swipe gestures.",
                    icon: "square.on.square",
                    tint: .orange
                )
            }
        } header: {
            Text("Toolbar & Navigation")
        } footer: {
            Text(BrowsingPrefs.isIPhoneDuo
                 ? "iPhone Duo uses the Top Tab Bar on the unfolded inner display. On the folded cover display: " + (bottomBarEnabled ? "Bottom Tab Bar." : "Top Address Bar.")
                 : (bottomBarEnabled
                    ? "Safari-style Tab Bar: the address bar and toolbar sit together at the bottom of the screen."
                    : "Single Tab layout: the address bar is at the top and the toolbar at the bottom."))
        }

        glassSections

        Section {
            Picker(selection: $startupBehavior) {
                ForEach(StartupBehavior.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("On App Launch", icon: "arrow.up.forward.app", tint: .teal)
            }
            .pickerStyle(.menu)

            Picker(selection: $tabLayout) {
                ForEach(TabLayout.allCases) { layout in
                    Label(layout.title, systemImage: layout.systemImage).tag(layout.rawValue)
                }
            } label: {
                settingLabel("Tab Layout", icon: "square.grid.2x2", tint: .orange)
            }
            .pickerStyle(.menu)

            Toggle(isOn: $splitViewEnabled) {
                settingLabel(
                    "Split View",
                    subtitle: "Show Split View buttons to browse two tabs at once.",
                    icon: "rectangle.split.2x1",
                    tint: .indigo
                )
            }
            .onChange(of: splitViewEnabled) { enabled in
                if !enabled, tabManager.isSplitViewActive { tabManager.closeSplitView() }
            }
            if splitViewEnabled {
                Toggle(isOn: $splitViewOutlineEnabled) {
                    settingLabel(
                        "Active Pane Outline",
                        subtitle: "Show a blue border around the focused Split View pane.",
                        icon: "square.dashed",
                        tint: .blue
                    )
                }
            }
        } header: {
            Text("Start Page & Layout")
        } footer: {
            Text("Private tabs are never saved. If you close the app while in a Private tab, those tabs are discarded and you'll return to your normal tabs next time.")
        }

        Section {
            Picker(selection: $searchEngine) {
                ForEach(SearchEngine.allCases) { engine in
                    Text(engine.title).tag(engine.rawValue)
                }
            } label: {
                settingLabel("Search Engine", icon: "magnifyingglass", tint: .green)
            }
            .pickerStyle(.menu)

            NavigationLink {
                SearchAutocompleteSettingsView()
            } label: {
                settingLabel(
                    "Search & Autocomplete",
                    subtitle: "Private search engine, suggestions, !bangs and custom search engines.",
                    icon: "text.magnifyingglass",
                    tint: .teal
                )
            }

            Toggle(isOn: $autoTranslatePages) {
                settingLabel(
                    "Auto-Translate Pages",
                    subtitle: "Automatically translate pages in other languages.",
                    icon: "translate",
                    tint: .blue
                )
            }
            Picker(selection: $translateTargetLanguage) {
                ForEach(PageTranslationBridge.targetLanguages, id: \.code) { lang in
                    Text(lang.name).tag(lang.code)
                }
            } label: {
                settingLabel("Target Language", icon: "globe", tint: .teal)
            }
            .pickerStyle(.menu)
            .onChange(of: translateTargetLanguage) { _ in
                autoTranslatePages = true
            }
        } header: {
            Text("Search & Translation")
        }

        Section {
            NavigationLink {
                BrowsingPerformanceSettingsView(contentBlocker: contentBlocker, tabManager: tabManager)
            } label: {
                settingLabel(
                    "Browsing & Performance",
                    subtitle: "Data Saver, Low Power Mode, Focus Mode and address bar options.",
                    icon: "speedometer",
                    tint: .green
                )
            }

            Toggle(isOn: $pullToRefresh) {
                settingLabel(
                    "Pull to Refresh",
                    subtitle: "Pull down from the top of a page to reload it.",
                    icon: "arrow.clockwise",
                    tint: .green
                )
            }

            Toggle(isOn: $disableInputAutoZoom) {
                settingLabel(
                    "Disable Input Auto-Zoom",
                    subtitle: "Pages don't zoom in when you tap a text box with small text. Pinch to zoom still works.",
                    icon: "plus.magnifyingglass",
                    tint: .orange
                )
            }
            .onChange(of: disableInputAutoZoom) { _ in
                contentBlocker.inputAutoZoomSettingDidChange()
            }

            Toggle(isOn: $allowsLinkPreview) {
                settingLabel(
                    "Link Previews",
                    subtitle: "Touch and hold a link to preview the page before opening it.",
                    icon: "eye",
                    tint: .teal
                )
            }
            .onChange(of: allowsLinkPreview) { _ in
                tabManager.applyLinkPreviewSetting()
            }
        } header: {
            Text("Browsing")
        } footer: {
            Text("For a page without any bars, choose Fullscreen from the page menu. Swipe from the top or bottom edge, or tap Exit Fullscreen, to leave it.")
        }
    }

    @ViewBuilder
    private var mayoThemeSection: some View {
        Section {
            Picker(selection: $mayoThemePreset) {
                ForEach(MayoThemePreset.allCases) { preset in
                    Label(preset.title, systemImage: preset.systemImage).tag(preset.rawValue)
                }
            } label: {
                settingLabel("Spark Theme", icon: "sparkles", tint: .purple)
            }
            .pickerStyle(.menu)

            if mayoThemePreset == MayoThemePreset.custom.rawValue {
                ColorPicker(selection: hexBinding($mayoCustomBgHex, fallback: .black), supportsOpacity: false) {
                    settingLabel("Background Color", icon: "paintpalette.fill", tint: .indigo)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        settingLabel("Background Opacity", icon: "circle.dotted", tint: .blue)
                        Spacer()
                        Text("\(Int(round(mayoCustomBgOpacity * 100)))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $mayoCustomBgOpacity, in: 0.15...1.0, step: 0.05)
                }

                ColorPicker(selection: hexBinding($mayoCustomTextHex, fallback: .white), supportsOpacity: false) {
                    settingLabel("Letters & Text Color", icon: "textformat", tint: .orange)
                }

                ColorPicker(selection: hexBinding($mayoCustomAccentHex, fallback: MayoStyle.tint), supportsOpacity: false) {
                    settingLabel("Accent & Rim Color", icon: "wand.and.stars", tint: .purple)
                }

                ColorPicker(selection: hexBinding($mayoCustomBubbleHex, fallback: MayoStyle.tint), supportsOpacity: false) {
                    settingLabel("Message Bubble Color", icon: "bubble.right.fill", tint: .teal)
                }

                CompatPhotoPicker(onPick: { data in
                    Task { @MainActor in
                        if await MayoDrawerBackgroundImageStore.save(imageData: data) {
                            hasCustomBgImage = true
                            mayoCustomImageVersion &+= 1
                        }
                    }
                }) {
                    HStack {
                        settingLabel(
                            hasCustomBgImage ? "Change Background Image" : "Add Background Image",
                            icon: "photo.on.rectangle.angled",
                            tint: .pink
                        )
                        Spacer()
                        if hasCustomBgImage {
                            Text("Set")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if hasCustomBgImage {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            settingLabel("Image Dimming", icon: "sun.min.fill", tint: .gray)
                            Spacer()
                            Text("\(Int(round(mayoCustomImageDimming * 100)))%")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $mayoCustomImageDimming, in: 0.0...0.85, step: 0.05)
                    }

                    Button(role: .destructive) {
                        MayoDrawerBackgroundImageStore.remove()
                        hasCustomBgImage = false
                            mayoCustomImageVersion &+= 1
                    } label: {
                        Label("Remove Background Image", systemImage: "trash")
                    }
                }

                Toggle(isOn: $mayoCustomSnowflakes) {
                    settingLabel("Snowflakes Effect", icon: "snowflake", tint: .cyan)
                }

                Button("Reset Advanced Theme", role: .destructive) {
                    mayoCustomBgHex = MayoThemeKeys.defaultBgHex
                    mayoCustomBgOpacity = MayoThemeKeys.defaultBgOpacity
                    mayoCustomTextHex = MayoThemeKeys.defaultTextHex
                    mayoCustomAccentHex = MayoThemeKeys.defaultAccentHex
                    mayoCustomBubbleHex = MayoThemeKeys.defaultBubbleHex
                    mayoCustomSnowflakes = false
                    mayoCustomImageDimming = MayoThemeKeys.defaultImageDimming
                    MayoDrawerBackgroundImageStore.remove()
                    hasCustomBgImage = false
                    mayoCustomImageVersion &+= 1
                }
            }
        } footer: {
            Text(mayoThemePreset == MayoThemePreset.custom.rawValue
                 ? "Customize background color, text letters, accent rim, message bubbles, background image, and an optional snowflakes effect."
                 : "Subtle glass tints that follow Light and Dark mode. Pick Advanced to choose your own colors, add a background image or turn on snowflakes.")
        }
    }

    // MARK: Glass

    static let glassSectionID = "settings.glass"

    /// Native Liquid Glass is in use (iOS 26+ with the switch on), so the frosted style isn't shown anywhere.
    private var liquidGlassActive: Bool {
        GlassSettings.supportsLiquidGlass && liquidGlassEnabled
    }

    /// Liquid Glass switch (iOS 26+; shown disabled before) and the frosted-glass style controls.
    @ViewBuilder
    private var glassSections: some View {
        Section {
            if GlassSettings.supportsLiquidGlass {
                Toggle(isOn: $liquidGlassEnabled) {
                    settingLabel(
                        "Liquid Glass",
                        subtitle: "Apple's iOS 26 glass for the address bar, buttons and tab overview.",
                        icon: "drop.fill",
                        tint: .cyan
                    )
                }
            } else {
                Toggle(isOn: .constant(false)) {
                    settingLabel(
                        "Liquid Glass",
                        subtitle: "Requires iOS 26 or later.",
                        icon: "drop.fill",
                        tint: .cyan
                    )
                }
                .disabled(true)
            }

            FrostedGlassPreview()
                .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))

            Picker(selection: $frostedBlur) {
                ForEach(FrostedBlurStyle.allCases) { style in
                    Text(style.title).tag(style.rawValue)
                }
            } label: {
                settingLabel("Blur Style", icon: "aqi.medium", tint: .blue)
            }
            .pickerStyle(.menu)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    settingLabel("Tint Opacity", icon: "circle.lefthalf.filled", tint: .gray)
                    Spacer()
                    Text("\(Int(round(frostedTintOpacity * 100)))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Slider(value: $frostedTintOpacity, in: 0.0...0.6, step: 0.05)
            }

            HStack {
                ColorPicker(
                    selection: Binding(
                        get: { Color(hex: frostedTintHex) ?? Color(.systemBackground) },
                        set: { newColor in
                            frostedTintHex = newColor.toHex()
                            if frostedTintOpacity == 0 { frostedTintOpacity = 0.25 }
                        }
                    ),
                    supportsOpacity: false
                ) {
                    settingLabel("Tint Color", icon: "paintpalette.fill", tint: .purple)
                }
                if !frostedTintHex.isEmpty {
                    Button("Auto") { frostedTintHex = GlassSettings.frostedTintHexDefault }
                        .buttonStyle(.borderless)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    settingLabel("Border / Rim", icon: "circle.dashed", tint: .teal)
                    Spacer()
                    Text("\(Int(round(frostedRim * 100)))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Slider(value: $frostedRim, in: 0.0...2.0, step: 0.1)
            }

            Button("Reset Frosted Glass", role: .destructive) {
                GlassSettings.resetFrosted()
            }
        } header: {
            Text("Glass & Visual Effects")
        } footer: {
            Text(liquidGlassActive
                 ? "Turn off Liquid Glass to use Frosted Glass instead. Tint Color “Auto” follows Light and Dark mode."
                 : "Frosted Glass applies to the address bar, buttons and tab overview. Tint Color “Auto” follows Light and Dark mode.")
        }
        .id(Self.glassSectionID)
    }

    private func hexBinding(_ hexStorage: Binding<String>, fallback: Color) -> Binding<Color> {
        Binding(
            get: { Color(hex: hexStorage.wrappedValue) ?? fallback },
            set: { hexStorage.wrappedValue = $0.toHex() }
        )
    }

    // MARK: - AI

    private var provider: AIProvider {
        AIProvider(rawValue: bridgeMode) ?? AgentDefaults.provider
    }

    @ViewBuilder
    private var aiSections: some View {
        Section {
            Toggle(isOn: $aiEnabled.animation()) {
                settingLabel("Enable Spark AI", icon: "sparkles", tint: .purple)
            }

            NavigationLink {
                SparkleAIGuideView()
            } label: {
                settingLabel(
                    "Spark AI Guide",
                    subtitle: "Free options, API keys and the Antigravity Bridge.",
                    icon: "book.fill",
                    tint: .indigo
                )
            }
        } footer: {
            Text(aiEnabled
                 ? "Spark can chat with you and act on web pages using the provider configured below."
                 : "Spark AI is turned off. Its toolbar button and drawer are hidden.")
        }

        if aiEnabled {
            aiConfigSections
        }
    }

    @ViewBuilder
    private var aiConfigSections: some View {
        Section {
            Picker(selection: $bridgeMode) {
                Section("Built-in (Free)") {
                    ForEach(AIProvider.allCases.filter(\.isFreeBuiltIn)) { option in
                        Label(option.displayName, systemImage: option.systemImage).tag(option.rawValue)
                    }
                }
                Section("Direct API") {
                    ForEach(AIProvider.allCases.filter(\.requiresAPIKey)) { option in
                        Label(option.displayName, systemImage: option.systemImage).tag(option.rawValue)
                    }
                }
                Section("Local & On-Device") {
                    ForEach(AIProvider.allCases.filter(\.isLocal)) { option in
                        Label(option.displayName, systemImage: option.systemImage).tag(option.rawValue)
                    }
                }
                Section("Antigravity Bridge") {
                    ForEach(AIProvider.allCases.filter(\.isBridge)) { option in
                        Label(option.displayName, systemImage: option.systemImage).tag(option.rawValue)
                    }
                }
            } label: {
                settingLabel("Provider", icon: "sparkles", tint: .purple)
            }
            .pickerStyle(.menu)

            providerFields
        } header: {
            Text("Spark Provider")
        } footer: {
            providerFooter
        }

        // Ollama's model is typed above; Apple and Prisim Free AI select their model automatically.
        if !provider.isLocal && !provider.isFreeBuiltIn {
            modelSection
        }

        Section {
            Toggle(isOn: unlimitedStepsBinding) {
                settingLabel("Unlimited Steps", icon: "infinity", tint: .orange)
            }
            if !AgentDefaults.isUnlimited(maxSteps) {
                maxStepsInputRow
            }
            Toggle(isOn: $agentScreenshotWhenStuck) {
                settingLabel(
                    "Take Screenshot When Stuck",
                    subtitle: "Sends a snapshot to vision capable models when Browser Use hits a blank page, empty or unlabelled UI, or repeated failed steps.",
                    icon: "camera",
                    tint: .purple
                )
            }
        } header: {
            Text("Agent")
        } footer: {
            Text(maxStepsFooter)
        }

        Section {
            Picker(selection: $chatRetentionRaw) {
                ForEach(ChatRetention.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("Auto-Clear Chats", icon: "clock.arrow.circlepath", tint: .gray)
            }
            .pickerStyle(.menu)
            .onChange(of: chatRetentionRaw) { _ in
                agentController.pruneExpiredChatSessions()
            }

            Toggle(isOn: $dontSaveChats) {
                settingLabel(
                    "Don't Save Chats",
                    subtitle: "New Spark AI chats stay in memory only and are not written to disk.",
                    icon: "eye.slash.fill",
                    tint: .red
                )
            }

            Button(role: .destructive) {
                showClearChatsConfirmation = true
            } label: {
                Label("Clear Chats", systemImage: "trash")
            }
            .confirmationDialog(
                "Clear all Spark chats?",
                isPresented: $showClearChatsConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear Chats", role: .destructive) {
                    Haptics.warning()
                    agentController.eraseAllChatHistory()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes all saved chats and in-memory chats from this device. This cannot be undone.")
            }
        } header: {
            Text("Chat History")
        } footer: {
            Text(chatHistoryFooter)
        }

        Section {
            TextEditor(text: $systemPrompt)
                .font(.system(size: 13, design: .monospaced))
                .frame(minHeight: 180)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)

            Button(role: .destructive) {
                showResetPromptConfirmation = true
            } label: {
                Label("Reset to Default", systemImage: "arrow.counterclockwise")
            }
            .disabled(systemPrompt == AgentDefaults.systemPrompt)
        } header: {
            Text("Custom System Prompt")
        } footer: {
            Text("Keep the JSON action schema so Spark can act on pages. Applies to direct API providers; an empty prompt uses the default.")
        }

        if provider.isBridge {
            usageSection
        }
    }

    @ViewBuilder
    private var providerFields: some View {
        switch provider {
        case .mac:
            labeledField("Local Bridge URL (Local Wi-Fi)") {
                TextField(AgentDefaults.macBridgeURL, text: $macBridgeURL)
                    .keyboardType(.URL)
            }
        case .server:
            labeledField("Cloud Server URL (Codespace / Server)") {
                TextField(AgentDefaults.cloudBridgeURL, text: $cloudBridgeURL)
                    .keyboardType(.URL)
            }
            labeledField("Server Secret Token (AG_BRIDGE_TOKEN)") {
                SecureField("Optional secret token", text: secrets.binding(.cloudBridgeToken))
            }
        case .deepseek, .openai, .anthropic, .google, .openrouter:
            labeledField("\(provider.displayName) API Key") {
                SecureField(provider.apiKeyPlaceholder, text: apiKeyBinding(for: provider))
            }
        case .ollama:
            labeledField("Server Base URL (OpenAI-compatible)") {
                TextField(AgentDefaults.ollamaBaseURL, text: $ollamaBaseURL)
                    .keyboardType(.URL)
            }
            labeledField("Model Name") {
                TextField(AgentDefaults.ollamaModel, text: $ollamaModel)
                    .onChange(of: ollamaModel) { _ in
                        // Keep the shared model selection (shown in the Spark drawer) in sync.
                        selectedAgentModel = AgentDefaults.currentOllamaModel
                    }
            }
            labeledField("API Key (Optional — OpenCode, Command Code, etc.)") {
                SecureField(provider.apiKeyPlaceholder, text: secrets.binding(.ollamaAPIKey))
            }
        case .prisimFree:
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No API key needed")
                        .font(.subheadline.weight(.medium))
                    Text("Uses auto-agent for Browser Use and auto-fast for chat automatically.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .appleOnDevice:
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: AppleOnDeviceModel.isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(AppleOnDeviceModel.isAvailable ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Status")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(AppleOnDeviceModel.statusDescription())
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var providerFooter: some View {
        switch provider {
        case .mac, .server:
            Text("Requests go through your Antigravity bridge, which uses its own prompt and quota.")
        case .ollama:
            Text("Works with Ollama, LM Studio, llama.cpp server or any OpenAI-compatible endpoint. Local servers need no API key; "
                 + "for hosted ones like OpenCode Zen (https://opencode.ai/zen/v1) or Command Code, add your key above. "
                 + "On iPhone or iPad, use your computer's network address (e.g. http://192.168.1.10:11434/v1) "
                 + "and make the server listen on your network (OLLAMA_HOST=0.0.0.0).")
        case .prisimFree:
            Text("Ready out of the box with no API key. Disabled automatically in Private tabs when Disable AI in Private Tabs is on.")
        case .appleOnDevice:
            Text("No API key, runs 100% on device. Uses Apple Intelligence's foundation model (iOS 26 or later on a supported device). "
                 + "Its context is small, so long pages are shortened.")
        case .deepseek, .openai, .anthropic, .google, .openrouter:
            Text("Requests go straight from this device to \(provider.displayName). Keys are stored on this device only.")
        }
    }

    private var modelSection: some View {
        Section {
            Picker(selection: $selectedAgentModel) {
                ForEach(modelOptions) { model in
                    Text(model.name).tag(model.id)
                }
            } label: {
                settingLabel("Model", icon: "cpu", tint: .teal)
            }
            .pickerStyle(.menu)

            VStack(alignment: .leading, spacing: 6) {
                Text("Custom Model ID")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(provider.defaultModel, text: $selectedAgentModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 14, design: .monospaced))
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Model ID (e.g. claude-sonnet-5-5)", text: $newCustomModelID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 14, design: .monospaced))
                    TextField("Display Name (optional)", text: $newCustomModelName)
                        .autocorrectionDisabled(true)
                    if supportsThinkingLevels(provider) {
                        Picker("Thinking Level", selection: $newCustomThinkingLevel) {
                            Text("Default").tag("")
                            Text("Minimal").tag("minimal")
                            Text("Low").tag("low")
                            Text("Medium").tag("medium")
                            Text("High").tag("high")
                            Text("Extra High").tag("xhigh")
                        }
                        .pickerStyle(.menu)
                    }
                    Button {
                        if let addedID = agentController.addCustomModel(
                            id: newCustomModelID,
                            name: newCustomModelName,
                            thinkingLevel: supportsThinkingLevels(provider) ? newCustomThinkingLevel : "",
                            for: provider
                        ) {
                            selectedAgentModel = addedID
                            newCustomModelID = ""
                            newCustomModelName = ""
                            newCustomThinkingLevel = ""
                        }
                    } label: {
                        Label("Add Model", systemImage: "plus.circle.fill")
                    }
                    .disabled(newCustomModelID.trimmed.isEmpty)
                }
                .padding(.vertical, 4)
            } label: {
                settingLabel("Add Your Own Model", icon: "plus.app", tint: .blue)
            }

            let savedCustom = agentController.customModels(for: provider)
            if !savedCustom.isEmpty {
                ForEach(savedCustom) { custom in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(custom.name)
                                .font(.subheadline)
                            Text(custom.id)
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            agentController.removeCustomModel(id: custom.id, for: provider)
                            if selectedAgentModel == custom.id {
                                selectedAgentModel = provider.defaultModel
                            }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("Model")
        } footer: {
            Text(provider == .openrouter
                 ? "Pick a model, type a custom ID, or save your own models to the list. Models ending in \":free\" need no credits (rate-limited)."
                 : "Pick a model, type a custom ID, or save your own models to the list.")
        }
    }

    private var chatHistoryFooter: String {
        let retention = ChatRetention(rawValue: chatRetentionRaw) ?? .forever
        let autoClear = retention == .forever
            ? "Saved chats are kept until you clear them."
            : "Saved chats older than \(retention.title.lowercased()) are deleted automatically when Spark starts or this setting changes."
        return dontSaveChats
            ? autoClear + " New chats stay in memory only and are never written to disk."
            : autoClear
    }

    private func supportsThinkingLevels(_ provider: AIProvider) -> Bool {
        provider == .anthropic || provider == .google || provider == .openai
    }

    private func apiKeyBinding(for provider: AIProvider) -> Binding<String> {
        secrets.binding(SecretStore.key(for: provider) ?? .deepseekAPIKey)
    }

    /// Provider models, plus the current selection if it's a custom ID not in the list.
    private var modelOptions: [AgentModelOption] {
        var models = agentController.availableModels
        let current = selectedAgentModel.trimmed
        if !current.isEmpty, !models.contains(where: { $0.id == current }) {
            models.insert(AgentModelOption(id: current, name: "\(current) (Custom)"), at: 0)
        }
        return models
    }

    private var usageSection: some View {
        Section {
            if agentController.isLoadingUsage {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Fetching quota...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let err = agentController.usageError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.orange)
            } else if agentController.quotaEntries.isEmpty {
                Text("Tap Refresh to load your Antigravity quota.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(agentController.quotaEntries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(entry.group)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(entry.remaining)%")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(entry.remaining > 25 ? .green : .orange)
                        }
                        Text(entry.window)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        ProgressView(value: Double(entry.remaining), total: 100.0)
                            .tint(entry.group.contains("Claude") ? .purple : .cyan)
                        Text("Resets: \(entry.resets_at)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }

            Button {
                Task { await agentController.refreshUsage(bridgeBaseURL: activeBridgeURL, bridgeToken: activeBridgeToken) }
            } label: {
                Label("Refresh Quota", systemImage: "arrow.clockwise")
            }
        } header: {
            Text("Antigravity Usage Quota")
        }
    }

    private var activeBridgeURL: String {
        provider == .server ? cloudBridgeURL : macBridgeURL
    }

    private var activeBridgeToken: String {
        provider == .server ? secrets.value(.cloudBridgeToken) : ""
    }

    /// Clear Data: WebKit website data, browsing history, Spark chats, downloads and site settings.
    private func clearAllBrowsingData() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
        // The wipe removed Google's `PREF` cookie: re-seed `f6=400` now so the next Google load stays dark.
        await GoogleDarkTheme.reseedAfterClear(store, isPrivate: false)
        if let privateStore = BrowserTab.existingSharedPrivateDataStore {
            await privateStore.removeData(ofTypes: types, modifiedSince: .distantPast)
            await GoogleDarkTheme.reseedAfterClear(privateStore, isPrivate: true)
        }
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        historyManager.clearAll()
        agentController.eraseAllChatHistory()
        downloadManager.removeAllDownloads()
        siteSettingsManager.removeAllSites()
        SiteContentBlocking.shared.removeAll()
        WebsiteDarkMode.shared.clearPrivateOverrides()
        tabManager.discardSavedInteractionStates()
        tabManager.clearRecentlyClosed()
        FaviconStore.shared.removeAll()
        PrivacyReportStore.shared.reset()
        clearedBanner = true
    }

    /// Clear Browsing Data for a time range; "All Time" keeps the full wipe above.
    private func clearBrowsingData(_ range: BrowsingDataTimeRange) async {
        lastClearedRange = range
        guard range != .allTime else {
            await clearAllBrowsingData()
            return
        }
        await BrowsingDataCleaner.clear(since: range.cutoff(), historyManager: historyManager, tabManager: tabManager)
        clearedBanner = true
    }

    // MARK: - Privacy

    @ViewBuilder
    private var privacySections: some View {
        Section {
            ActiveRulesSummaryRow(contentBlocker: contentBlocker)

            Toggle(isOn: $contentBlocker.ubolEnabled) {
                settingLabel(
                    "Ad & Tracker Blocker",
                    subtitle: "Rules from EasyList, EasyPrivacy, AdGuard, uBlock filters & Peter Lowe: ad servers, ad URLs, trackers, element hiding and site scriptlets.",
                    icon: "shield.checkered",
                    tint: .red
                )
            }

            if contentBlocker.ubolEnabled {
                Picker("Filtering Mode", selection: $contentBlocker.ubolMode) {
                    ForEach(UBOLFilteringMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(contentBlocker.ubolMode.description)
                    .font(.caption)
                    .foregroundColor(.secondary)

                NavigationLink {
                    CustomBlocklistsView(manager: contentBlocker.customBlocklists, blockAnnoyances: $contentBlocker.blockAnnoyances)
                } label: {
                    settingLabel(
                        "Block Lists and Rules",
                        subtitle: "Recommended stronger lists, URL subscriptions, custom rules, and compile status.",
                        icon: "list.bullet.rectangle.fill",
                        tint: .red
                    )
                }

                Toggle(isOn: $contentBlocker.blockAnnoyances) {
                    settingLabel(
                        "Block Annoyances",
                        subtitle: "Hides \"Open in app\" banners, pop-up overlays and promo prompts (AdGuard Mobile App Banners & Popups lists). Off by default.",
                        icon: "rectangle.on.rectangle.slash",
                        tint: .orange
                    )
                }
            }

            NetworkPrivacyRuleToggles(contentBlocker: contentBlocker)

            Toggle(isOn: $contentBlocker.antiFingerprintingEnabled) {
                settingLabel(
                    "Anti-Fingerprinting",
                    subtitle: "Adds per-site noise to Canvas & Audio readbacks and uses standard Safari User-Agent.",
                    icon: "hand.raised.fingers.spread.fill",
                    tint: .teal
                )
            }

            if contentBlocker.antiFingerprintingEnabled {
                Toggle(isOn: $contentBlocker.maskScreenSize) {
                    settingLabel(
                        "Mask Screen Size",
                        subtitle: "Off by default: iPhones share standard screen sizes, and spoofing JS screen dimensions can contradict CSS media queries and trigger extra CAPTCHAs.",
                        icon: "rectangle.dashed",
                        tint: .indigo
                    )
                }
                Toggle(isOn: $contentBlocker.maskTimezone) {
                    settingLabel(
                        "Mask Timezone (UTC)",
                        subtitle: "Hides your local timezone. Sites will show times in UTC.",
                        icon: "clock.badge.exclamationmark",
                        tint: .indigo
                    )
                }
            }

            Picker(selection: $contentBlocker.cookieBannerMode) {
                ForEach(CookieBannerMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            } label: {
                settingLabel(
                    "Cookie Banner Handling",
                    subtitle: contentBlocker.cookieBannerMode.description,
                    icon: "checkmark.shield.fill",
                    tint: .mint
                )
            }
            .pickerStyle(.menu)

            Toggle(isOn: $contentBlocker.blockPopups) {
                settingLabel(
                    "Block Popups & App Redirects",
                    subtitle: "Blocks pop-ups you didn't tap for and asks before a page opens another app.",
                    icon: "macwindow.badge.plus",
                    tint: .orange
                )
            }

            NavigationLink {
                AppLinksSettingsView()
            } label: {
                settingLabel(
                    "App Links",
                    subtitle: "Choose whether links may open installed apps, and reset apps you always allow.",
                    icon: "arrow.up.forward.app.fill",
                    tint: .blue
                )
            }

            Toggle(isOn: $httpsOnly) {
                settingLabel(
                    "HTTPS-Only Mode",
                    subtitle: "Upgrades http:// pages to https://. If a site has no secure version you can choose to continue.",
                    icon: "lock.shield.fill",
                    tint: .green
                )
            }

            Toggle(isOn: $contentBlocker.blockWebRTC) {
                settingLabel(
                    "Block WebRTC",
                    subtitle: "Prevents WebRTC IP leaks. Turn off to use in-browser video calls.",
                    icon: "antenna.radiowaves.left.and.right.slash",
                    tint: .blue
                )
            }

            Toggle(isOn: $contentBlocker.strictMediaPrivacy) {
                settingLabel(
                    "Restrict Media Players",
                    subtitle: "Disables Picture-in-Picture and AirPlay to prevent external AVPlayer connections.",
                    icon: "pip.remove",
                    tint: .pink
                )
            }

            Toggle(isOn: $sponsorBlockEnabled) {
                settingLabel(
                    "SponsorBlock",
                    subtitle: "Skips sponsor segments in YouTube videos (community data from sponsor.ajay.app). Only a 4-character hash prefix of the video ID is sent; the match happens on this device.",
                    icon: "forward.end.alt.fill",
                    tint: .red
                )
            }

            Toggle(isOn: $contentBlocker.backgroundPlayback) {
                settingLabel(
                    "Background Audio Playback",
                    subtitle: "Videos and music keep playing when you switch tabs, leave Prisim or lock the screen. Applies to pages loaded after the change.",
                    icon: "play.circle.fill",
                    tint: .pink
                )
            }
        } header: {
            Text("Protection")
        } footer: {
            Text("Changes apply immediately to all open tabs. Reload a page to re-evaluate blocked resources.")
        }

        Section {
            Menu {
                ForEach(SystemDNSProvider.allCases) { provider in
                    Button {
                        openDNSProvider(provider)
                    } label: {
                        Label(provider.title, systemImage: "arrow.up.right.square")
                    }
                }
            } label: {
                HStack {
                    settingLabel(
                        "System DNS Protection",
                        subtitle: "Block ads & trackers in every app with an encrypted DNS profile from a provider you trust.",
                        icon: "network",
                        tint: .indigo
                    )
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
                // A Menu label centers multi-line text; keep the subtitle leading like the other rows.
                .multilineTextAlignment(.leading)
            }
        } header: {
            Text("System DNS Protection")
        } footer: {
            Text("Opens the provider's official setup page in a new tab. Install its profile there, then turn it on in Settings > General > VPN & Device Management. Prisim doesn't ship or install any profiles itself.")
        }

        Section {
            NavigationLink {
                ProxyRelaySettingsView()
            } label: {
                HStack {
                    settingLabel(
                        "Proxy / Tor Relay",
                        subtitle: ProxyRelayManager.isSupported
                            ? "Route Private tabs (or all tabs) through Orbot / Tor or your own SOCKS5 or HTTP CONNECT proxy."
                            : "Requires iOS 17 or later.",
                        icon: "point.3.connected.trianglepath.dotted",
                        tint: .purple
                    )
                    Spacer()
                    if proxyRelay.isActive {
                        Text("On")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("Proxy")
        }

        Section {
            Toggle(isOn: $lockApp) {
                settingLabel(
                    "Lock Prisim with Face ID",
                    subtitle: "Require Face ID or passcode to open Prisim and when returning to it. Covers all tabs.",
                    icon: "lock.app.dashed",
                    tint: .blue
                )
            }

            Toggle(isOn: $lockPrivateTabs) {
                settingLabel(
                    "Lock Private Tabs with Face ID",
                    subtitle: lockApp
                        ? "Also re-lock Private tabs when you switch back to them."
                        : "Require Face ID or passcode to view Private tabs.",
                    icon: "faceid",
                    tint: .green
                )
            }

            Toggle(isOn: Binding(
                get: { !disableAIInPrivateTabs },
                set: { disableAIInPrivateTabs = !$0 }
            )) {
                settingLabel(
                    "Allow AI in Private Tabs",
                    subtitle: disableAIInPrivateTabs
                        ? "Spark and AI translation never read or send Private Browsing pages."
                        : "Spark and AI translation can read and assist with Private Browsing pages.",
                    icon: "eye.slash.fill",
                    tint: .purple
                )
            }

            if WebExtensionManager.isSupported {
                Toggle(isOn: $webExtensions.allowInPrivate) {
                    settingLabel(
                        "Allow Extensions in Private Mode",
                        subtitle: webExtensions.allowInPrivate
                            ? "Extensions can see and change pages in Private tabs opened from now on. Private tabs that are already open stay extension-free until reopened."
                            : "Extensions run in regular tabs only, never in Private tabs.",
                        icon: "puzzlepiece.extension.fill",
                        tint: .orange
                    )
                }
            }

            NavigationLink {
                AllSiteSettingsView(siteSettingsManager: siteSettingsManager)
            } label: {
                settingLabel(
                    "Site Settings",
                    subtitle: "Camera, microphone, pop-ups, JavaScript & cookie usage.",
                    icon: "slider.horizontal.3",
                    tint: .orange
                )
            }

        } header: {
            Text("Private Browsing & Sites")
        }

        Section {
            Picker(selection: $historyRetentionDays) {
                ForEach(HistoryRetention.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("Auto-Delete History", icon: "clock.arrow.circlepath", tint: .gray)
            }
            .pickerStyle(.menu)
            .onChange(of: historyRetentionDays) { _ in
                historyManager.pruneExpired()
            }
        } header: {
            Text("History")
        } footer: {
            Text(historyRetentionDays == 0
                 ? "Prisim keeps your \(HistoryManager.maxEntries) most recent visits. Older ones are removed automatically. To forget a single site, use \"Forget in History\" in the page menu."
                 : "Visits older than \(HistoryRetention(rawValue: historyRetentionDays)?.title.lowercased() ?? "the chosen period") are deleted automatically, and only the \(HistoryManager.maxEntries) most recent are kept. Single sites can also be forgotten from the page menu.")
        }

        Section {
            NavigationLink {
                CookieManagerView(embedded: true)
            } label: {
                settingLabel("Manage Cookies by Website", icon: "list.bullet.rectangle.portrait", tint: .brown)
            }

            NavigationLink {
                StorageAppDataView()
            } label: {
                settingLabel(
                    "Storage & App Data",
                    subtitle: "See what Prisim stores and clear the cache without signing out.",
                    icon: "internaldrive.fill",
                    tint: .gray
                )
            }

            Button(role: .destructive) {
                showClearConfirmation = true
            } label: {
                Label("Clear Browsing Data…", systemImage: "trash")
            }

            Button(role: .destructive) {
                showCloseAllAndClearConfirmation = true
            } label: {
                Label("Close All Tabs & Clear Data…", systemImage: "xmark.bin")
            }
            .alert(CloseAllTabsAndClearData.title, isPresented: $showCloseAllAndClearConfirmation) {
                Button(CloseAllTabsAndClearData.confirmTitle, role: .destructive) {
                    Haptics.warning()
                    Task {
                        await CloseAllTabsAndClearData.run(tabManager: tabManager, historyManager: historyManager)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(CloseAllTabsAndClearData.message)
            }

            if clearedBanner {
                Text(lastClearedRange == .allTime
                     ? "Website data, history, Spark chats, downloads and site settings cleared."
                     : "Website data, cookies, caches and history from \(lastClearedRange == .lastHour ? "the last hour" : "today") cleared.")
                    .font(.caption)
                    .foregroundColor(.green)
            }
        } header: {
            Text("Cookies & Storage")
        }

        backupSection
    }

    // MARK: - Backup & Restore

    /// One-file JSON backup of bookmarks / Favorites, regular Tab Groups, userscripts and allowlisted settings
    /// (`PrisimBackup`). Never includes Keychain secrets, Private / Disappearing tabs, history, cookies, downloads
    /// or Spark chats.
    private var backupSection: some View {
        Section {
            Button {
                exportBackup()
            } label: {
                HStack {
                    settingLabel("Export Backup…", icon: "square.and.arrow.up", tint: .blue)
                    if isPreparingBackup {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isPreparingBackup)
            .fileExporter(
                isPresented: Binding(get: { backupDocument != nil }, set: { if !$0 { backupDocument = nil } }),
                document: backupDocument,
                contentType: .json,
                defaultFilename: PrisimBackup.defaultFilename
            ) { result in
                backupDocument = nil
                switch result {
                case .success:
                    Haptics.success()
                    backupAlert = BackupAlert(title: "Backup Exported",
                                              message: "Keep this file somewhere safe, like iCloud Drive or Files. Import it after reinstalling Prisim to restore your setup.")
                case .failure(let error):
                    Haptics.error()
                    backupAlert = BackupAlert(title: "Couldn't Export Backup", message: error.localizedDescription)
                }
            }

            Button {
                showBackupImporter = true
            } label: {
                HStack {
                    settingLabel("Import Backup…", icon: "square.and.arrow.down", tint: .green)
                    if isImportingBackup {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isImportingBackup)
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json]) { result in
                importBackup(result)
            }
        } header: {
            Text("Backup & Restore")
        } footer: {
            Text("Saves bookmarks and Favorites, Tab Groups, userscripts and settings to one file. API keys, passwords, Private and Disappearing tabs, history, cookies, downloads and Spark chats are never included. Importing adds to what you have; nothing is deleted.")
        }
        .alert(
            backupAlert?.title ?? "",
            isPresented: Binding(get: { backupAlert != nil }, set: { if !$0 { backupAlert = nil } })
        ) {
            Button("OK", role: .cancel) { backupAlert = nil }
        } message: {
            Text(backupAlert?.message ?? "")
        }
    }

    private struct BackupAlert {
        let title: String
        let message: String
    }

    private func exportBackup() {
        guard !isPreparingBackup else { return }
        isPreparingBackup = true
        let backup = PrisimBackup.make(bookmarksManager: bookmarksManager, tabManager: tabManager,
                                       userscriptManager: userscriptManager)
        Task { @MainActor in
            // Userscript sources can be large: encode off the main thread.
            let data = await Task.detached(priority: .userInitiated) { try? backup.encoded() }.value
            isPreparingBackup = false
            guard let data else {
                Haptics.error()
                backupAlert = BackupAlert(title: "Couldn't Export Backup", message: "The backup couldn't be created.")
                return
            }
            backupDocument = PrisimBackupDocument(data: data)
        }
    }

    private func importBackup(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            Haptics.error()
            backupAlert = BackupAlert(title: "Couldn't Open File", message: error.localizedDescription)
        case .success(let url):
            guard !isImportingBackup else { return }
            isImportingBackup = true
            Task { @MainActor in
                let read = await Task.detached(priority: .userInitiated) { () -> Result<PrisimBackup, Error> in
                    Result { try PrisimBackup.read(from: url) }
                }.value
                defer { isImportingBackup = false }
                switch read {
                case .success(let backup):
                    let summary = backup.restore(bookmarksManager: bookmarksManager, tabManager: tabManager,
                                                 userscriptManager: userscriptManager)
                    Haptics.success()
                    let note = summary.settings > 0 ? " Some settings take effect the next time Prisim opens." : ""
                    backupAlert = BackupAlert(title: "Backup Imported", message: summary.message + note)
                case .failure(let error):
                    Haptics.error()
                    backupAlert = BackupAlert(title: "Couldn't Import Backup",
                                              message: error.localizedDescription)
                }
            }
        }
    }

    /// System DNS Protection: opens the provider's official encrypted-DNS page in a new tab and closes Settings.
    private func openDNSProvider(_ provider: SystemDNSProvider) {
        tabManager.addTab(url: provider.url)
        dismiss()
    }

    // MARK: - Helpers

    // MARK: Spark Max Steps

    private static let maxStepsPresets = [10, 25, 50, 100, 250]

    private var maxStepsFooter: String {
        let safety = "Tapping Stop, a CAPTCHA or payment handoff, and stuck-loop protection still stop Spark at any time."
        if AgentDefaults.isUnlimited(maxSteps) {
            return "Spark keeps working until it finishes the task. \(safety)"
        }
        return "The most steps Spark may take (1–\(AgentDefaults.maxFiniteSteps.formatted())) before it stops and reports back. \(safety)"
    }

    private var unlimitedStepsBinding: Binding<Bool> {
        Binding(
            get: { AgentDefaults.isUnlimited(maxSteps) },
            set: { unlimited in
                if unlimited != AgentDefaults.isUnlimited(maxSteps) { Haptics.selection() }
                if unlimited {
                    if !AgentDefaults.isUnlimited(maxSteps) { lastFiniteMaxSteps = maxSteps }
                    maxStepsFieldFocused = false
                    maxSteps = AgentDefaults.unlimitedSteps
                } else {
                    let restored = AgentDefaults.isUnlimited(lastFiniteMaxSteps) ? AgentDefaults.maxSteps : lastFiniteMaxSteps
                    applyMaxSteps(restored)
                }
            }
        )
    }

    private var maxStepsInputRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                settingLabel("Max Steps", icon: "figure.walk.motion", tint: .orange)
                Spacer()
                TextField("\(AgentDefaults.maxSteps)", text: $maxStepsText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(maxWidth: 90)
                    .focused($maxStepsFieldFocused)
                    .submitLabel(.done)
                    .onSubmit { commitMaxStepsText() }
                    .accessibilityLabel("Max Steps")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.maxStepsPresets, id: \.self) { preset in
                        Button {
                            if maxSteps != preset { Haptics.selection() }
                            maxStepsFieldFocused = false
                            applyMaxSteps(preset)
                        } label: {
                            Text("\(preset)")
                                .font(.footnote.weight(.semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(maxSteps == preset ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.12))
                                )
                                .foregroundColor(maxSteps == preset ? .orange : .primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(preset) steps")
                    }
                }
            }
        }
        .onAppear { maxStepsText = "\(maxSteps)" }
        .onChange(of: maxStepsText) { text in
            // ASCII 0–9 only: `isNumber` also let `½`, `²` and other-script digits through, which `Int(_:)` rejects.
            let digits = String(text.filter { $0.isASCII && $0.wholeNumberValue != nil }.prefix(5))
            if digits != text { maxStepsText = digits; return }
            // Save as the user types; 0/empty is ignored here (minimum 1) and restored on submit/blur.
            if let value = Int(digits), value >= 1 {
                let clamped = min(value, AgentDefaults.maxFiniteSteps)
                if clamped != maxSteps { maxSteps = clamped }
                lastFiniteMaxSteps = clamped
            }
        }
        .onChange(of: maxStepsFieldFocused) { focused in
            if !focused { commitMaxStepsText() }
        }
        .onChange(of: maxSteps) { value in
            if !maxStepsFieldFocused, !AgentDefaults.isUnlimited(value) { maxStepsText = "\(value)" }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if maxStepsFieldFocused {
                    Spacer()
                    Button("Done") { maxStepsFieldFocused = false }
                }
            }
        }
    }

    private func applyMaxSteps(_ value: Int) {
        let clamped = min(max(value, 1), AgentDefaults.maxFiniteSteps)
        maxSteps = clamped
        lastFiniteMaxSteps = clamped
        maxStepsText = "\(clamped)"
    }

    private func commitMaxStepsText() {
        guard !AgentDefaults.isUnlimited(maxSteps) else { return }
        if let value = Int(maxStepsText), value >= 1 {
            applyMaxSteps(value)
        } else {
            maxStepsText = "\(maxSteps)"
        }
    }

    private func settingLabel(_ title: String, subtitle: String? = nil, icon: String, tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } icon: {
            Image(systemName: icon)
                .foregroundColor(tint)
        }
    }

    private func labeledField<Field: View>(_ title: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            field()
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .font(.system(size: 14, design: .monospaced))
        }
    }
}

/// External community / help links shown at the bottom of the Settings root list.
private enum CommunityLink: String, CaseIterable, Identifiable {
    case discord, github, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .discord: return String(localized: "Join our Discord Server")
        case .github: return String(localized: "GitHub Repository")
        case .help: return String(localized: "Contact / Get Help")
        }
    }

    var icon: String {
        switch self {
        case .discord: return "bubble.left.and.bubble.right.fill"
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .help: return "lifepreserver.fill"
        }
    }

    var tint: Color {
        switch self {
        case .discord: return .indigo
        case .github: return .gray
        case .help: return .teal
        }
    }

    var url: URL {
        switch self {
        case .discord: return URL(string: "https://discord.gg/8jyZ5fVtjF")!
        case .github: return URL(string: "https://github.com/Alzaden/PrisimBrowser")!
        case .help: return URL(string: "https://github.com/Alzaden/PrisimBrowser/issues")!
        }
    }
}

/// iOS Settings-style icon: a white SF Symbol on a coloured rounded square.
private struct SettingsIconTile: View {
    let systemName: String
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(color)
            .frame(width: 29, height: 29)
            .overlay(
                Image(systemName: systemName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
            )
            .accessibilityHidden(true)
    }
}

// MARK: - Custom Blocklists

/// Settings > Privacy > Custom Blocklists: URL subscriptions (AdBlock Plus / uBlock Origin `.txt`, hosts files) and
/// hand-written custom rules, converted on-device into the `com.alzaden.prisim.custom` content rule list.
struct CustomBlocklistsView: View {
    @ObservedObject var manager: CustomBlocklistManager
    /// Settings > Privacy > Block Annoyances, mirrored here as a recommended (bundled, no download) list.
    var blockAnnoyances: Binding<Bool>?
    @State private var newURL = ""
    @State private var isSubscribing = false
    @State private var subscribeError: String?
    @State private var showImporter = false
    @State private var importError: String?

    /// URL subscriptions the user added themselves (the recommended ones have their own section).
    private var userSubscriptions: [CustomBlocklistSubscription] {
        manager.subscriptions.filter { !RecommendedBlocklist.urls.contains($0.url) }
    }

    var body: some View {
        Form {
            Section {
                ForEach(RecommendedBlocklist.all) { list in
                    recommendedRow(list)
                }
                if let blockAnnoyances {
                    Toggle(isOn: blockAnnoyances) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Block Annoyances")
                            Text("Built in, no download: \"Open in app\" banners, pop-up overlays and promo prompts.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Toggle(isOn: $manager.autoUpdateEnabled) {
                    Label("Auto-Update Subscribed Lists", systemImage: "arrow.triangle.2.circlepath")
                }
            } header: {
                Text("Recommended Stronger Lists")
            } footer: {
                Text("Prisim's built-in lists are kept lean for speed. Turn on any of these for stronger blocking: they're downloaded privately only when switched on, and kept up to date automatically (at most every 48 hours, when Prisim opens).")
            }

            Section {
                ForEach(userSubscriptions) { subscription in
                    subscriptionRow(subscription)
                }
                HStack(spacing: 10) {
                    Image(systemName: "link")
                        .foregroundColor(.secondary)
                    TextField("https://example.com/filters.txt", text: $newURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.done)
                        .onSubmit(subscribe)
                    if isSubscribing {
                        ProgressView()
                    } else {
                        Button("Add", action: subscribe)
                            .disabled(newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let subscribeError {
                    Text(subscribeError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                if manager.subscriptions.contains(where: { !CustomBlocklistManager.isLocalImport($0) }) {
                    Button {
                        Task { await manager.updateAll() }
                    } label: {
                        Label("Update All Lists", systemImage: "arrow.clockwise")
                    }
                    .disabled(!manager.updatingIDs.isEmpty)
                }
            } header: {
                Text("Subscribe by URL")
            } footer: {
                Text("Paste the link to an AdBlock Plus / uBlock Origin filter list (.txt) or a hosts file. Lists are downloaded privately (no cookies) and converted on your device.")
            }

            Section {
                Toggle(isOn: $manager.customRulesEnabled) {
                    Label("Use Custom Rules", systemImage: "hand.raised.square.fill")
                }
                NavigationLink {
                    CustomRulesEditorView(manager: manager)
                } label: {
                    HStack {
                        Label("Edit Rules", systemImage: "square.and.pencil")
                        Spacer()
                        Text("\(manager.customRuleLineCount)")
                            .foregroundColor(.secondary)
                    }
                }
                Button {
                    showImporter = true
                } label: {
                    Label("Import from File…", systemImage: "square.and.arrow.down")
                }
                if let importError {
                    Text(importError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            } header: {
                Text("Custom Rules")
            } footer: {
                Text("One rule per line: ||ads.example.com^ blocks a domain, 0.0.0.0 example.com (hosts format) or a bare domain also works, @@||example.com^ allows a domain, and example.com##.banner hides elements. Raw WebKit content-blocker JSON is supported too.")
            }

            Section {
                HStack {
                    Text("Active Rules")
                    Spacer()
                    if manager.isCompiling {
                        ProgressView()
                    } else {
                        Text(manager.hasEnabledSources ? manager.status.ruleCount.formatted() : "Off")
                            .foregroundColor(.secondary)
                    }
                }
                if manager.status.truncated > 0 {
                    Text("\(manager.status.truncated.formatted()) rules were left out: WebKit allows at most 150,000 rules per list.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                if manager.status.skippedLines > 0 {
                    Text("\(manager.status.skippedLines.formatted()) lines use syntax WebKit can't run (scriptlets, redirects, regex or procedural filters) and were skipped.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let error = manager.status.error {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            } header: {
                Text("Status")
            } footer: {
                Text("Custom blocklists apply to all tabs, even when the built-in Ad & Tracker Blocker is off, and are paused on sites where you turn blocking off.")
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.plainText, .json, .text, .data]) { result in
            Task { @MainActor in
                do {
                    try await manager.importRules(from: result.get())
                    importError = nil
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
    }

    private func subscriptionRow(_ subscription: CustomBlocklistSubscription) -> some View {
        let isLocal = CustomBlocklistManager.isLocalImport(subscription)
        return Toggle(isOn: Binding(
            get: { subscription.isEnabled },
            set: { manager.setEnabled($0, for: subscription.id) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(subscription.title)
                    .lineLimit(1)
                Text(isLocal ? String(localized: "Imported file") : subscription.url)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if manager.updatingIDs.contains(subscription.id) {
                    Text("Updating…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let error = subscription.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                } else {
                    Text(subtitle(for: subscription))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                manager.remove(subscription.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            if !isLocal {
                Button {
                    Task { await manager.update(subscription.id) }
                } label: {
                    Label("Update", systemImage: "arrow.clockwise")
                }
                .tint(.blue)
            }
        }
        .contextMenu {
            if !isLocal {
                Button {
                    Task { await manager.update(subscription.id) }
                } label: {
                    Label("Update", systemImage: "arrow.clockwise")
                }
                Button {
                    SecurePasteboard.copyLink(subscription.url)
                } label: {
                    Label("Copy URL", systemImage: "doc.on.doc")
                }
            }
            Button(role: .destructive) {
                manager.remove(subscription.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func recommendedRow(_ list: RecommendedBlocklist) -> some View {
        let subscription = manager.subscription(forURL: list.url)
        let isSubscribing = manager.subscribingURLs.contains(list.url)
        return Toggle(isOn: Binding(
            get: { manager.isRecommendedListOn(list) },
            set: { enabled in
                // Errors are kept in `manager.recommendedErrors` (they outlive this screen).
                Task { try? await manager.setRecommendedList(list, enabled: enabled) }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(list.title)
                    .lineLimit(1)
                Text(list.summary)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if isSubscribing || (subscription.map { manager.updatingIDs.contains($0.id) } ?? false) {
                    Text("Downloading…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let error = manager.recommendedErrors[list.url] ?? subscription?.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                } else if let subscription, subscription.isEnabled {
                    Text(subtitle(for: subscription))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .disabled(isSubscribing)
        .contextMenu {
            if let subscription {
                Button {
                    Task { await manager.update(subscription.id) }
                } label: {
                    Label("Update", systemImage: "arrow.clockwise")
                }
            }
            Button {
                SecurePasteboard.copyLink(list.url)
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
        }
    }

    private func subtitle(for subscription: CustomBlocklistSubscription) -> String {
        let rules = String(localized: "\(subscription.ruleCount.formatted()) rules")
        guard let updated = subscription.lastUpdated else { return rules }
        return rules + " · " + String(localized: "Updated \(updated.formatted(.relative(presentation: .named)))")
    }

    private func subscribe() {
        let url = newURL
        guard !url.trimmingCharacters(in: .whitespaces).isEmpty, !isSubscribing else { return }
        isSubscribing = true
        subscribeError = nil
        Task {
            do {
                try await manager.subscribe(to: url)
                newURL = ""
            } catch {
                subscribeError = error.localizedDescription
            }
            isSubscribing = false
        }
    }
}

/// Plain-text editor for the custom rules. Very large imported rule sets aren't loaded into the editor.
private struct CustomRulesEditorView: View {
    @ObservedObject var manager: CustomBlocklistManager
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = false
    @State private var showClearConfirmation = false
    private static let editableLimit = 400_000

    private var isTooLarge: Bool { manager.customRulesText.utf8.count > Self.editableLimit }

    var body: some View {
        Group {
            if isTooLarge {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("\(manager.customRuleLineCount.formatted()) rules")
                        .font(.headline)
                    Text("This rule set is too large to edit here. Clear it to start over, or import a new file.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 14, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .padding(.horizontal, 8)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("||ads.example.com^\n0.0.0.0 tracker.example.com\n@@||allowed.example.com^\nexample.com##.banner")
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.6))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .navigationTitle("Custom Rules")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !isTooLarge {
                    Button("Save") {
                        manager.setCustomRules(text)
                        dismiss()
                    }
                    .compatFontWeight(.semibold)
                    .disabled(text == manager.customRulesText)
                }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Clear All", role: .destructive) { showClearConfirmation = true }
                    .disabled(manager.customRulesText.isEmpty && text.isEmpty)
            }
        }
        .confirmationDialog("Remove all custom rules?", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("Clear All Rules", role: .destructive) {
                text = ""
                manager.setCustomRules("")
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if !isTooLarge { text = manager.customRulesText }
        }
    }
}

/// An exported diagnostics report, presented in a share sheet.
private struct DiagnosticsReportFile: Identifiable {
    let url: URL
    var id: String { url.path }
}


/// Settings > Privacy > System DNS Protection: official encrypted DNS (DoH / DoT) setup pages. Prisim only links to
/// them; it never bundles or installs a `.mobileconfig` itself.
enum SystemDNSProvider: String, CaseIterable, Identifiable {
    case adguard, mullvad, nextdns, quad9

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adguard: return "AdGuard DNS"
        case .mullvad: return "Mullvad Adblock DNS"
        case .nextdns: return "NextDNS"
        case .quad9: return "Quad9"
        }
    }

    var url: URL {
        switch self {
        case .adguard: return URL(string: "https://adguard-dns.io/en/public-dns.html")!
        case .mullvad: return URL(string: "https://mullvad.net/en/help/dns-over-https-and-dns-over-tls")!
        case .nextdns: return URL(string: "https://my.nextdns.io/")!
        case .quad9: return URL(string: "https://www.quad9.net/service/service-addresses-and-features")!
        }
    }
}

/// Settings → Diagnostics → Report an Issue: lets users send a note and redacted diagnostics report directly.
private struct ReportIssueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let healthProvider: () -> DiagnosticsManager.SubsystemHealth

    @State private var note = ""
    @State private var isSending = false
    @State private var sendError: String?
    @State private var didSend = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    ZStack(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("Describe the bug or issue (optional)…")
                                .foregroundColor(.secondary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                        }
                        TextEditor(text: $note)
                            .frame(minHeight: 110)
                            .onChange(of: note) { newValue in
                                if newValue.count > 500 { note = String(newValue.prefix(500)) }
                            }
                    }
                    HStack {
                        Spacer()
                        Text("\(note.count)/500")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("What happened?")
                } footer: {
                    Text("Sends your note and a redacted diagnostics report to the Prisim team. No browsing history, URLs, page titles, cookies, or API keys are included.")
                }

                if let sendError {
                    Section {
                        Text(sendError)
                            .font(.subheadline)
                            .foregroundColor(.red)
                    }
                }

                Section {
                    Button {
                        Task { await send() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSending {
                                ProgressView()
                            } else if didSend {
                                Label("Report Sent — Thank You!", systemImage: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.headline)
                            } else {
                                Text("Send Report")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isSending || didSend)
                }
            }
            .navigationTitle("Report an Issue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSending)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func send() async {
        isSending = true
        sendError = nil
        let health = healthProvider()
        let result = await DiagnosticsManager.shared.sendManualReport(note: note, health: health)
        isSending = false
        switch result {
        case .success:
            didSend = true
            Haptics.success()
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            dismiss()
        case .failure(let message):
            sendError = message
        }
    }
}
