import PhotosUI
import SwiftUI
import UIKit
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

/// Browser settings sheet: an iOS Settings-style root list (Customization, Sparkle AI, Privacy, Extensions,
/// Task Manager) that pushes into a detail page per section.
struct BrowserSettingsView: View {
    enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
        case customization, ai, privacy, extensions, taskManager

        var id: String { rawValue }

        var title: String {
            switch self {
            case .customization: return String(localized: "Customization")
            case .ai: return String(localized: "Sparkle AI")
            case .privacy: return String(localized: "Privacy")
            case .extensions: return String(localized: "Extensions")
            case .taskManager: return String(localized: "Task Manager")
            }
        }

        var icon: String {
            switch self {
            case .customization: return "paintbrush.fill"
            case .ai: return "sparkles"
            case .privacy: return "hand.raised.fill"
            case .extensions: return "puzzlepiece.extension.fill"
            case .taskManager: return "cpu"
            }
        }

        var tint: Color {
            switch self {
            case .customization: return .blue
            case .ai: return .purple
            case .privacy: return .teal
            case .extensions: return .orange
            case .taskManager: return .green
            }
        }
    }

    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var contentBlocker: ContentBlockerManager
    @ObservedObject var agentController: AgentTakeoverController
    @ObservedObject var userscriptManager: UserscriptManager
    @ObservedObject var siteSettingsManager: SiteSettingsManager
    @ObservedObject var historyManager: HistoryManager
    @ObservedObject var downloadManager: DownloadManager
    /// API keys and bridge token (Keychain-backed).
    @ObservedObject private var secrets = SecretStore.shared
    /// The current provider configuration, used to refresh the model list and quota.
    let agentConfig: AgentRunConfig
    /// Masks Private tab titles in the Task Manager while Private Browsing is locked.
    let hidePrivateContent: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    /// Section to open straight into on first appear (`.customization` just shows the root list).
    private let initialTab: SettingsTab
    /// Navigation path of the settings stack (root list -> section detail).
    @State private var path: [SettingsTab] = []
    @State private var didApplyInitialTab = false
    @State private var showClearConfirmation = false
    @State private var clearedBanner = false
    /// Time range of the last Clear Browsing Data run (drives the confirmation banner).
    @State private var lastClearedRange: BrowsingDataTimeRange = .allTime
    @State private var showResetPromptConfirmation = false

    // Customization
    @AppStorage(AppDefaults.bottomBarEnabledKey) private var bottomBarEnabled = AppDefaults.bottomBarEnabled
    @AppStorage(AppDefaults.appearanceKey) private var appearance = AppDefaults.appearance.rawValue
    @AppStorage(TabLayout.storageKey) private var tabLayout = TabLayout.defaultLayout.rawValue
    @AppStorage(SearchEngine.storageKey) private var searchEngine = SearchEngine.defaultEngine.rawValue
    @AppStorage("ag_startupBehavior") private var startupBehavior: String = "lastPage"
    @AppStorage(WebsiteDarkMode.globalKey) private var websiteDarkMode = WebsiteDarkMode.defaultEnabled
    @AppStorage(BrowserChromeState.hideOnScrollKey) private var hideBarOnScroll = true
    @AppStorage(WebViewHostView.pullToRefreshKey) private var pullToRefresh = false
    @AppStorage(MayoThemeKeys.preset) private var mayoThemePreset = MayoThemeKeys.defaultPreset.rawValue
    @AppStorage(MayoThemeKeys.bgHex) private var mayoCustomBgHex = MayoThemeKeys.defaultBgHex
    @AppStorage(MayoThemeKeys.bgOpacity) private var mayoCustomBgOpacity = MayoThemeKeys.defaultBgOpacity
    @AppStorage(MayoThemeKeys.textHex) private var mayoCustomTextHex = MayoThemeKeys.defaultTextHex
    @AppStorage(MayoThemeKeys.accentHex) private var mayoCustomAccentHex = MayoThemeKeys.defaultAccentHex
    @AppStorage(MayoThemeKeys.bubbleHex) private var mayoCustomBubbleHex = MayoThemeKeys.defaultBubbleHex
    @AppStorage(MayoThemeKeys.snowflakes) private var mayoCustomSnowflakes = false
    @AppStorage(MayoThemeKeys.imageDimming) private var mayoCustomImageDimming = MayoThemeKeys.defaultImageDimming
    @AppStorage(MayoThemeKeys.imageVersion) private var mayoCustomImageVersion = 0
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var hasCustomBgImage = MayoDrawerBackgroundImageStore.load() != nil

    // Privacy
    @AppStorage("ag_lockApp") private var lockApp = false
    @AppStorage("ag_lockPrivateTabs") private var lockPrivateTabs = false
    @AppStorage("ag_disableAIInPrivateTabs") private var disableAIInPrivateTabs = true
    @AppStorage(NavigationPrivacy.httpsOnlyKey) private var httpsOnly = false
    @AppStorage(HistoryRetention.storageKey) private var historyRetentionDays = HistoryRetention.forever.rawValue

    // AI
    @AppStorage("ag_aiEnabled") private var aiEnabled = true
    @AppStorage("bridgeMode") private var bridgeMode = AgentDefaults.provider.rawValue
    @AppStorage("selectedAgentModel") private var selectedAgentModel = AgentDefaults.model
    @AppStorage("bridgeServerURL") private var macBridgeURL = AgentDefaults.macBridgeURL
    @AppStorage("cloudBridgeURL") private var cloudBridgeURL = AgentDefaults.cloudBridgeURL
    @AppStorage("ag_systemPrompt") private var systemPrompt = AgentDefaults.systemPrompt
    @AppStorage("ag_maxSteps") private var maxSteps = AgentDefaults.maxSteps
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
        initialTab: SettingsTab = .customization,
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
        self.agentConfig = agentConfig
        self.initialTab = initialTab
        _path = State(initialValue: initialTab == .customization ? [] : [initialTab])
    }

    var body: some View {
        NavigationStack(path: $path) {
            rootList
                .navigationTitle(Text("Settings"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
                .navigationDestination(for: SettingsTab.self) { tab in
                    destination(for: tab)
                }
                .onAppear(perform: applyInitialTabOnce)
                .task(id: initialTab) {
                    if initialTab != .customization && path.isEmpty {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        path = [initialTab]
                    }
                }
        }
        .onChange(of: appearance) { newValue in
            AppAppearance.apply(newValue)
        }
    }

    /// Native iOS Settings-style root: one row per section, each with a coloured icon tile.
    private var rootList: some View {
        List {
            Section {
                ForEach(SettingsTab.allCases) { tab in
                    NavigationLink(value: tab) {
                        HStack(spacing: 12) {
                            SettingsIconTile(systemName: tab.icon, color: tab.tint)
                            Text(tab.title)
                                .foregroundColor(.primary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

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
            } footer: {
                Text(versionFooter)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
            }
        }
        .listStyle(.insetGrouped)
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
            .fontWeight(.semibold)
        }
    }

    @ViewBuilder
    private func destination(for tab: SettingsTab) -> some View {
        switch tab {
        case .customization:
            Form { customizationSections }
                .navigationTitle(tab.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
        case .ai:
            Form { aiSections }
                .navigationTitle(tab.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
                // Re-runs when the provider or key presence changes (the parent passes an updated config).
                .task(id: "\(aiEnabled)|\(agentConfig.provider.rawValue)|\(agentConfig.apiKey.isEmpty)") {
                    guard aiEnabled else { return }
                    await agentController.refreshModels(config: agentConfig)
                    // The quota endpoint only exists on the Antigravity bridge.
                    if provider.isBridge {
                        await agentController.refreshUsage(bridgeBaseURL: agentConfig.bridgeBaseURL, bridgeToken: agentConfig.bridgeToken)
                    }
                }
                .confirmationDialog(
                    "Reset the system prompt to Sparkle's default?",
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
                .navigationTitle(tab.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbarItem }
                .confirmationDialog(
                    "Clear Browsing Data",
                    isPresented: $showClearConfirmation,
                    titleVisibility: .visible
                ) {
                    ForEach(BrowsingDataTimeRange.allCases) { range in
                        Button("Clear \(range.title)", role: .destructive) {
                            Task { await clearBrowsingData(range) }
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Last Hour and Today remove website data, cookies, caches and history from that period. All Time also removes Sparkle chat history, downloaded files and site settings. Bookmarks, userscripts and API keys are kept.")
                }
        case .extensions:
            ExtensionsSettingsView()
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
        }
    }

    /// Opens straight into the requested section the first time the sheet appears; `< Settings` still goes back.
    private func applyInitialTabOnce() {
        guard !didApplyInitialTab else { return }
        didApplyInitialTab = true
        guard initialTab != .customization else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path = [initialTab]
        }
    }

    // MARK: - Customization

    @ViewBuilder
    private var customizationSections: some View {
        Section {
            Picker(selection: $bottomBarEnabled) {
                Text("Top").tag(false)
                Text("Bottom (Recommended)").tag(true)
            } label: {
                settingLabel("Address Bar", icon: "dock.rectangle", tint: .blue)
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
        } header: {
            Text("Layout")
        } footer: {
            Text(bottomBarEnabled
                 ? "Safari-style Tab Bar: the address bar and toolbar sit together at the bottom of the screen."
                 : "Single Tab layout: the address bar is at the top and the toolbar at the bottom.")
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
        } header: {
            Text("Search")
        } footer: {
            Text("Used when you type a search into the address bar instead of a web address.")
        }

        Section {
            Picker(selection: $startupBehavior) {
                ForEach(StartupBehavior.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("On App Launch", icon: "arrow.up.forward.app", tint: .teal)
            }
            .pickerStyle(.menu)
        } header: {
            Text("Startup")
        } footer: {
            Text("Private tabs are never saved. If you close the app while in a Private tab, those tabs are discarded and you'll return to your normal tabs next time.")
        }

        Section {
            Picker(selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            } label: {
                settingLabel("Theme", icon: "circle.lefthalf.filled", tint: .indigo)
            }
            .pickerStyle(.menu)
        } header: {
            Text("Appearance")
        } footer: {
            Text("System follows your device's Light and Dark mode. Private tabs always use a dark interface.")
        }

        Section {
            Toggle(isOn: $contentBlocker.backgroundPlayback) {
                settingLabel(
                    "Background Audio Playback",
                    subtitle: "Videos and music keep playing when you switch tabs, leave Prisim or lock the screen.",
                    icon: "play.circle.fill",
                    tint: .pink
                )
            }
        } header: {
            Text("Media")
        } footer: {
            Text("Applies to pages loaded after the change. Pause playback from the Lock Screen or Control Center.")
        }

        Section {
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

            Toggle(isOn: $hideBarOnScroll) {
                settingLabel(
                    "Hide Toolbar on Scroll",
                    subtitle: "The bars shrink while you scroll down and come back when you scroll up or tap the address.",
                    icon: "rectangle.compress.vertical",
                    tint: .blue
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
        } header: {
            Text("Browsing")
        } footer: {
            Text("For a page without any bars, choose Fullscreen from the page menu. Swipe from the top or bottom edge, or tap Exit Fullscreen, to leave it.")
        }

        mayoThemeSection
    }

    @ViewBuilder
    private var mayoThemeSection: some View {
        Section {
            Picker(selection: $mayoThemePreset) {
                ForEach(MayoThemePreset.allCases) { preset in
                    Label(preset.title, systemImage: preset.systemImage).tag(preset.rawValue)
                }
            } label: {
                settingLabel("Sparkle Theme", icon: "sparkles", tint: .purple)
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

                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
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
                .onChange(of: selectedPhotoItem) { newItem in
                    guard let newItem else { return }
                    Task {
                        if let data = try? await newItem.loadTransferable(type: Data.self),
                           MayoDrawerBackgroundImageStore.save(imageData: data) {
                            await MainActor.run {
                                hasCustomBgImage = true
                                mayoCustomImageVersion &+= 1
                            }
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
                        selectedPhotoItem = nil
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
                    selectedPhotoItem = nil
                    mayoCustomImageVersion &+= 1
                }
            }
        } header: {
            Text("Sparkle AI Drawer")
        } footer: {
            Text(mayoThemePreset == MayoThemePreset.custom.rawValue
                 ? "Customize background color, text letters, accent rim, message bubbles, background image, and snowflakes."
                 : mayoThemePreset == MayoThemePreset.winter.rawValue
                 ? "Winter Snowflakes adds an icy frost tint and gently falling snowflakes inside the Sparkle drawer."
                 : "Choose a preset theme for the Sparkle AI drawer, or pick Advanced to customize colors and add a background image.")
        }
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
                settingLabel("Enable Sparkle AI", icon: "sparkles", tint: .purple)
            }

            NavigationLink {
                SparkleAIGuideView()
            } label: {
                settingLabel(
                    "Sparkle AI Guide",
                    subtitle: "Free options, API keys and the Antigravity Bridge.",
                    icon: "book.fill",
                    tint: .indigo
                )
            }
        } footer: {
            Text(aiEnabled
                 ? "Sparkle can chat with you and act on web pages using the provider configured below."
                 : "Sparkle AI is turned off. Its toolbar button and drawer are hidden.")
        }

        if aiEnabled {
            aiConfigSections
        }
    }

    @ViewBuilder
    private var aiConfigSections: some View {
        Section {
            Picker(selection: $bridgeMode) {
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
            Text("Sparkle Provider")
        } footer: {
            providerFooter
        }

        // Ollama's model is typed above; Apple has a single on-device model.
        if !provider.isLocal {
            modelSection
        }

        Section {
            Stepper(value: $maxSteps, in: AgentDefaults.maxStepsRange) {
                HStack {
                    settingLabel("Max Steps", icon: "figure.walk.motion", tint: .orange)
                    Spacer()
                    Text("\(maxSteps)")
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Agent")
        } footer: {
            Text("The most actions Sparkle may take (\(AgentDefaults.maxStepsRange.lowerBound)–\(AgentDefaults.maxStepsRange.upperBound)) before it stops and reports back.")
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
            Text("Keep the JSON action schema so Sparkle can act on pages. Applies to direct API providers; an empty prompt uses the default.")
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
                        // Keep the shared model selection (shown in the Sparkle drawer) in sync.
                        selectedAgentModel = AgentDefaults.currentOllamaModel
                    }
            }
            labeledField("API Key (Optional — OpenCode, Command Code, etc.)") {
                SecureField(provider.apiKeyPlaceholder, text: secrets.binding(.ollamaAPIKey))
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

    /// Clear Data: WebKit website data, browsing history, Sparkle chats, downloads and site settings.
    private func clearAllBrowsingData() async {
        let store = WKWebsiteDataStore.default()
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        historyManager.clearAll()
        agentController.eraseAllChatHistory()
        downloadManager.removeAllDownloads()
        siteSettingsManager.removeAllSites()
        SiteContentBlocking.shared.removeAll()
        clearedBanner = true
    }

    /// Clear Browsing Data for a time range; "All Time" keeps the full wipe above.
    private func clearBrowsingData(_ range: BrowsingDataTimeRange) async {
        lastClearedRange = range
        guard range != .allTime else {
            await clearAllBrowsingData()
            return
        }
        await BrowsingDataCleaner.clear(since: range.cutoff(), historyManager: historyManager)
        clearedBanner = true
    }

    // MARK: - Privacy

    @ViewBuilder
    private var privacySections: some View {
        Section {
            Toggle(isOn: $contentBlocker.ubolEnabled) {
                settingLabel(
                    "Ad & Tracker Blocker",
                    subtitle: "107,000+ rules from community ad & privacy filter lists (EasyList, EasyPrivacy, Peter Lowe).",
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
            }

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
                        subtitle: "Reports a common iPhone screen size instead of your device's real dimensions.",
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

            Toggle(isOn: $contentBlocker.autoconsentEnabled) {
                settingLabel(
                    "Auto-Reject Cookie Banners",
                    subtitle: "Detects cookie-consent pop-ups and declines all non-essential cookies for you.",
                    icon: "checkmark.shield.fill",
                    tint: .mint
                )
            }

            Toggle(isOn: $contentBlocker.blockPopups) {
                settingLabel(
                    "Block Popups & App Redirects",
                    subtitle: "Blocks pop-ups you didn't tap for and asks before a page opens another app.",
                    icon: "macwindow.badge.plus",
                    tint: .orange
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
        } header: {
            Text("Protection")
        } footer: {
            Text("Changes apply immediately to all open tabs. Reload a page to re-evaluate blocked resources.")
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

            Toggle(isOn: $disableAIInPrivateTabs) {
                settingLabel(
                    "Disable AI in Private Tabs",
                    subtitle: "Sparkle and AI translation never read or send Private Browsing pages.",
                    icon: "eye.slash.fill",
                    tint: .purple
                )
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

            NavigationLink {
                UserscriptsView(userscriptManager: userscriptManager, embedded: true)
            } label: {
                HStack {
                    settingLabel("Userscripts (Mods)", icon: "puzzlepiece.extension.fill", tint: .purple)
                    Spacer()
                    Text("\(userscriptManager.scripts.filter(\.isEnabled).count) active")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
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
                 ? "History is kept until you delete it. To forget a single site, use \"Forget in History\" in the page menu."
                 : "Visits older than \(HistoryRetention(rawValue: historyRetentionDays)?.title.lowercased() ?? "the chosen period") are deleted automatically. Single sites can also be forgotten from the page menu.")
        }

        Section {
            NavigationLink {
                CookieManagerView(embedded: true)
            } label: {
                settingLabel("Manage Cookies by Website", icon: "list.bullet.rectangle.portrait", tint: .brown)
            }

            Button(role: .destructive) {
                showClearConfirmation = true
            } label: {
                Label("Clear Browsing Data…", systemImage: "trash")
            }

            if clearedBanner {
                Text(lastClearedRange == .allTime
                     ? "Website data, history, Sparkle chats, downloads and site settings cleared."
                     : "Website data, cookies, caches and history from \(lastClearedRange == .lastHour ? "the last hour" : "today") cleared.")
                    .font(.caption)
                    .foregroundColor(.green)
            }
        } header: {
            Text("Cookies & Storage")
        }
    }

    // MARK: - Helpers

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
