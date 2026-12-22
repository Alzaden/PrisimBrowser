import SwiftUI
import UIKit

/// Shared Spark branding.
enum MayoStyle {
    static let gradient = LinearGradient(
        colors: [Color(red: 0.58, green: 0.38, blue: 0.98), Color(red: 0.24, green: 0.52, blue: 1.0)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let tint = Color(red: 0.42, green: 0.42, blue: 0.98)

    /// Siri / Apple Intelligence–style iridescent palette (loops back to the first color for a seamless ring).
    static let siriColors: [Color] = [
        Color(red: 1.00, green: 0.62, blue: 0.26),
        Color(red: 1.00, green: 0.36, blue: 0.62),
        Color(red: 0.70, green: 0.38, blue: 1.00),
        Color(red: 0.30, green: 0.55, blue: 1.00),
        Color(red: 0.28, green: 0.85, blue: 0.95),
        Color(red: 1.00, green: 0.62, blue: 0.26)
    ]
    static let siriRing = AngularGradient(colors: siriColors, center: .center)
}

/// Gradient "Spark" badge used in the AI center header and status pill.
struct MayoBadge: View {
    var size: CGFloat = 34
    var gradient: LinearGradient = MayoStyle.gradient
    var tint: Color = MayoStyle.tint

    var body: some View {
        Image(systemName: "sparkles")
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(gradient, in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous))
            .shadow(color: tint.opacity(0.35), radius: 6, x: 0, y: 3)
            .accessibilityHidden(true)
    }
}

/// Spark AI center: translucent Siri-style glass panel with provider/model menu, page context,
/// step/answer view and a voice-enabled composer whose `+` menu holds Browser Use and saved prompts.
struct AgentDrawerView: View {
    @Binding var promptText: String
    @Binding var bridgeMode: String
    @Binding var selectedModelID: String
    @Binding var browserUseEnabled: Bool
    let config: AgentRunConfig
    let pageTitle: String
    let pageURL: String
    /// The drawer is acting on a Private tab: copies are local-only/expiring and AI may be disabled.
    var isPrivate: Bool = false

    @ObservedObject var speechManager: SpeechRecognizerManager
    @ObservedObject var controller: AgentTakeoverController
    @ObservedObject var macroManager: PromptMacroManager

    let onSubmit: () -> Void
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(MayoThemeKeys.preset) private var themePresetRaw = MayoThemeKeys.defaultPreset.rawValue
    @AppStorage(MayoThemeKeys.bgHex) private var customBgHex = MayoThemeKeys.defaultBgHex
    @AppStorage(MayoThemeKeys.bgOpacity) private var customBgOpacity = MayoThemeKeys.defaultBgOpacity
    @AppStorage(MayoThemeKeys.textHex) private var customTextHex = MayoThemeKeys.defaultTextHex
    @AppStorage(MayoThemeKeys.accentHex) private var customAccentHex = MayoThemeKeys.defaultAccentHex
    @AppStorage(MayoThemeKeys.bubbleHex) private var customBubbleHex = MayoThemeKeys.defaultBubbleHex
    @AppStorage(MayoThemeKeys.snowflakes) private var customSnowflakes = false
    @AppStorage(MayoThemeKeys.imageDimming) private var customImageDimming = MayoThemeKeys.defaultImageDimming
    @AppStorage(MayoThemeKeys.imageVersion) private var customImageVersion = 0
    @AppStorage("ag_disableAIInPrivateTabs") private var disableAIInPrivateTabs = true
    @State private var showUsage: Bool = false
    @State private var showSidebar: Bool = false
    @State private var showAddMacroAlert: Bool = false
    @State private var newMacroLabel: String = ""
    @State private var newMacroPrompt: String = ""
    @State private var copiedMessageID: UUID?
    @State private var expandedStepsID: UUID?
    @State private var isContextExpanded = false
    @State private var threadHeight: CGFloat = 0
    @State private var micPressStartTime: Date?
    /// Prompt text before the latest edit, used to tell a Return key press from pasted multi-line text.
    @State private var previousPromptText: String = ""
    @FocusState private var isPromptFocused: Bool
    /// Parsed reply Markdown by message ID (a reference type, so filling it never triggers a re-render).
    @State private var markdownCache = SparkleMarkdownCache()
    @State private var customBackgroundImage: UIImage?

    var body: some View {
        // Resolved once per render and passed down, instead of re-resolving in every subview.
        let theme = self.theme
        ZStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 10) {
                header(theme)

                if controller.isDisappearingChat {
                    disappearingBanner(theme)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                contextRow(theme)

                if !controller.chatMessages.isEmpty {
                    chatThread(theme)
                        .transition(.opacity)
                }

                if showsQuickActions {
                    quickActionsRow(theme)
                        .transition(.opacity)
                }
                composer(theme)
                speechStatus

                if showUsage && config.provider.isBridge {
                    usagePanel
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .accessibilityHidden(showSidebar)

            if showSidebar {
                Color.black.opacity(colorScheme == .dark ? 0.36 : 0.18)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            showSidebar = false
                        }
                    }
                    .transition(.opacity)
                    .accessibilityLabel("Dismiss Chats Sidebar")
                    .accessibilityAddTraits(.isButton)

                HStack(spacing: 0) {
                    chatsSidebar(theme)
                        .frame(maxWidth: 272)
                    Spacer(minLength: 40)
                }
                .transition(.move(edge: .leading))
                .zIndex(2)
            }
        }
        .frame(minHeight: showSidebar ? 380 : nil, alignment: .top)
        .clipShape(Self.panelShape)
        .background { glassBackground(theme) }
        .overlay {
            if theme.showSnowflakes {
                // Frozen while typing so the keyboard / text layout don't compete with the animation.
                MayoSnowflakeOverlay(isPaused: isPromptFocused)
                    .clipShape(Self.panelShape)
            }
        }
        .overlay { glassBorder(theme) }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08), radius: 18, x: 0, y: 6)
        .padding(.horizontal, 12)
        // Re-runs when the provider, credential or base URL changes; an unchanged config reuses the model cache.
        .task(id: AgentTakeoverController.modelsCacheFingerprint(for: config)) {
            await controller.refreshModels(config: config)
        }
        .task(id: "\(themePresetRaw)|\(customImageVersion)") {
            customBackgroundImage = nil
            guard themePresetRaw == MayoThemePreset.custom.rawValue else { return }
            let image = await MayoDrawerBackgroundImageStore.cachedImage(version: customImageVersion)
            guard !Task.isCancelled else { return }
            customBackgroundImage = image
        }
        .onAppear {
            copiedMessageID = nil
            previousPromptText = promptText
            // `-AGSparkleShowHistory YES` (or the older `-AGMayoShowHistory YES`) opens the Chats Sidebar for screenshots.
            if UserDefaults.standard.bool(forKey: "AGSparkleShowHistory")
                || UserDefaults.standard.bool(forKey: "AGMayoShowHistory") {
                showSidebar = true
            }
        }
        .compatTextFieldAlert(
            "New AI Prompt Macro",
            isPresented: $showAddMacroAlert,
            message: "Saved prompts appear in the + menu of the Spark text bar.",
            fields: [
                CompatAlertTextField(placeholder: "Short Label (e.g. TL;DR)", text: $newMacroLabel),
                CompatAlertTextField(placeholder: "Full Prompt", text: $newMacroPrompt),
            ],
            confirmTitle: "Save",
            onConfirm: { macroManager.addMacro(label: newMacroLabel, prompt: newMacroPrompt) }
        )
    }

    // MARK: - Glass

    private static let panelShape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    private var theme: MayoThemeResolved {
        MayoThemeResolved.resolve(
            presetRaw: themePresetRaw,
            colorScheme: colorScheme,
            bgHex: customBgHex,
            bgOpacity: customBgOpacity,
            textHex: customTextHex,
            accentHex: customAccentHex,
            bubbleHex: customBubbleHex,
            customSnowflakes: customSnowflakes,
            imageDimming: customImageDimming,
            backgroundImage: customBackgroundImage
        )
    }

    /// See-through glass: a faded ultra-thin material, optional custom image, and theme tint.
    private func glassBackground(_ theme: MayoThemeResolved) -> some View {
        Self.panelShape
            .fill(Color.clear)
            .liquidGlass(.rounded(26), interactive: false, tint: theme.tint.opacity(0.08))
            .overlay {
                if let bgImage = theme.backgroundImage {
                    Image(uiImage: bgImage)
                        .resizable()
                        .scaledToFill()
                        .opacity(1 - theme.imageDimming)
                        .clipShape(Self.panelShape)
                }
            }
    }

    private func glassBorder(_ theme: MayoThemeResolved) -> some View {
        Self.panelShape
            .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.28), lineWidth: 0.75)
            .allowsHitTesting(false)
    }

    // MARK: - Header

    private func header(_ theme: MayoThemeResolved) -> some View {
        HStack(spacing: 8) {
            headerButton("sidebar.left", isActive: showSidebar, label: "Chats Sidebar", theme: theme) {
                speechManager.stopRecording()
                isPromptFocused = false
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    showSidebar.toggle()
                }
            }

            MayoBadge(size: 26, gradient: theme.badgeGradient, tint: theme.tint)

            Text("Spark")
                .font(.headline.weight(.semibold))
                .foregroundColor(theme.textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityAddTraits(.isHeader)

            modelMenu(theme)

            Spacer(minLength: 2)

            headerButton("xmark", isActive: false, label: "Close Spark", theme: theme) {
                showSidebar = false
                speechManager.stopRecording()
                onDismiss()
            }
        }
    }

    private func disappearingBanner(_ theme: MayoThemeResolved) -> some View {
        let badgeColor = Color.red
        return HStack(spacing: 6) {
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(badgeColor)
            Text("Disappearing Chat")
                .font(.caption.weight(.semibold))
                .foregroundColor(badgeColor)
            Spacer(minLength: 4)
            Text("Not saved")
                .font(.caption2.weight(.semibold))
                .foregroundColor(badgeColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(badgeColor.opacity(colorScheme == .dark ? 0.26 : 0.14), in: Capsule())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(badgeColor.opacity(colorScheme == .dark ? 0.18 : 0.10), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Disappearing Chat, not saved to history")
    }

    private func headerButton(_ icon: String, isActive: Bool, label: String, theme: MayoThemeResolved, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(isActive ? theme.tint : theme.secondaryTextColor)
                .frame(width: 30, height: 30)
                .liquidGlass(.circle, interactive: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Chats Sidebar

    private var sortedDisappearingSessions: [MayoChatSession] {
        controller.disappearingSessions.sorted { $0.updatedAt > $1.updatedAt }
    }

    private var sortedSavedSessions: [MayoChatSession] {
        let pinned = controller.chatSessions.filter(\.isPinned).sorted { $0.updatedAt > $1.updatedAt }
        let unpinned = controller.chatSessions.filter { !$0.isPinned }.sorted { $0.updatedAt > $1.updatedAt }
        return pinned + unpinned
    }

    private func closeSidebar() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            showSidebar = false
        }
    }

    private func chatsSidebar(_ theme: MayoThemeResolved) -> some View {
        let disappearing = sortedDisappearingSessions
        let saved = sortedSavedSessions
        return VStack(alignment: .leading, spacing: 0) {
            // Top bar
            HStack(spacing: 8) {
                Text("Chats")
                    .font(.headline.weight(.semibold))
                    .foregroundColor(theme.textColor)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    closeSidebar()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(theme.secondaryTextColor)
                        .frame(width: 28, height: 28)
                        .background(Color(.tertiarySystemFill).opacity(0.85), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Chats Sidebar")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Primary actions: New Chat & New Disappearing Chat
            VStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { controller.startNewChat() }
                    resetThreadUI()
                    closeSidebar()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 26, height: 26)
                            .background(theme.badgeGradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text("New Chat")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(theme.textColor)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color(.tertiarySystemFill).opacity(colorScheme == .dark ? 0.55 : 0.72),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Chat")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { controller.startDisappearingChat() }
                    resetThreadUI()
                    closeSidebar()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("New Disappearing Chat")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(theme.textColor)
                                .lineLimit(1)
                            Text("Not saved")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.red)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(colorScheme == .dark ? 0.16 : 0.09),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Disappearing Chat, not saved to disk")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()
                .opacity(0.6)

            // Open & Saved chats list
            if disappearing.isEmpty && saved.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(theme.badgeGradient)
                    Text("No chats yet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(theme.textColor)
                    Text("Start a chat or a disappearing chat above.")
                        .font(.caption)
                        .foregroundColor(theme.secondaryTextColor)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
            } else {
                List {
                    if !disappearing.isEmpty {
                        Section {
                            ForEach(disappearing) { session in
                                sidebarSessionRow(session, isDisappearing: true, theme: theme)
                            }
                        } header: {
                            Text("Disappearing")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.red)
                                .textCase(nil)
                                .padding(.horizontal, 4)
                        }
                    }

                    if !saved.isEmpty {
                        Section {
                            ForEach(saved) { session in
                                sidebarSessionRow(session, isDisappearing: false, theme: theme)
                            }
                        } header: {
                            Text("Saved Chats")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(theme.secondaryTextColor)
                                .textCase(nil)
                                .padding(.horizontal, 4)
                        }
                    }
                }
                .listStyle(.plain)
                .compatHideScrollContentBackground()
            }

            Divider()
                .opacity(0.6)

            // Bottom footer: optional Usage Quota + Settings gear button
            VStack(spacing: 4) {
                if config.provider.isBridge {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { showUsage.toggle() }
                        if showUsage {
                            Task { await controller.refreshUsage(bridgeBaseURL: config.bridgeBaseURL, bridgeToken: config.bridgeToken) }
                        }
                        closeSidebar()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "chart.bar")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(theme.secondaryTextColor)
                                .frame(width: 24)
                            Text(showUsage ? "Hide Usage" : "Usage Quota")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(theme.textColor)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showUsage ? "Hide Usage" : "Usage Quota")
                }

                Button {
                    closeSidebar()
                    onOpenSettings()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(theme.secondaryTextColor)
                            .frame(width: 24)
                        Text("Settings")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(theme.textColor)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Spark AI Settings")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                Rectangle().fill(.regularMaterial)
                Color(.systemBackground).opacity(colorScheme == .dark ? 0.72 : 0.82)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color(.separator).opacity(0.45))
                .frame(width: 0.75)
        }
    }

    private func sidebarSessionRow(_ session: MayoChatSession, isDisappearing: Bool, theme: MayoThemeResolved) -> some View {
        let isActive = session.id == controller.activeSessionID
        let accent: Color = isDisappearing ? .red : theme.tint
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                controller.openSession(session.id)
            }
            resetThreadUI()
            closeSidebar()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: isDisappearing ? "eye.slash.fill" : (session.isPinned ? "pin.fill" : "bubble.left"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isActive ? accent : (isDisappearing ? .red : theme.secondaryTextColor))
                    .frame(width: 24, height: 24)
                    .background(
                        (isActive ? accent.opacity(colorScheme == .dark ? 0.28 : 0.15) : Color(.tertiarySystemFill).opacity(0.65)),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                        .foregroundColor(theme.textColor)
                        .lineLimit(1)
                    if isDisappearing {
                        Text("Disappearing · Not saved")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.red)
                            .lineLimit(1)
                    } else if !session.preview.isEmpty {
                        Text(session.preview)
                            .font(.caption2)
                            .foregroundColor(theme.secondaryTextColor)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                isActive ? accent.opacity(colorScheme == .dark ? 0.2 : 0.1) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                withAnimation { controller.deleteSession(session.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            if !isDisappearing {
                Button {
                    withAnimation { controller.togglePin(session.id) }
                } label: {
                    Label(session.isPinned ? "Unpin" : "Pin", systemImage: session.isPinned ? "pin.slash" : "pin")
                }
            }
            Button(role: .destructive) {
                withAnimation { controller.deleteSession(session.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.title)\(isDisappearing ? ", disappearing, not saved" : (session.isPinned ? ", pinned" : ""))")
        .accessibilityHint(isActive ? "Current chat" : "Opens this chat")
    }

    // MARK: - Provider / model + page context

    private func contextRow(_ theme: MayoThemeResolved) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { isContextExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 10, weight: .semibold))
                Text(isContextExpanded ? pageContextLabel : "Current page")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(isContextExpanded ? 180 : 0))
            }
            .foregroundColor(theme.secondaryTextColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.tertiarySystemFill).opacity(0.72), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Current tab: \(pageContextLabel)")
    }

    private func modelMenu(_ theme: MayoThemeResolved) -> some View {
        Menu {
            Toggle(isOn: $browserUseEnabled) {
                Label("Browser Use", systemImage: "globe")
            }

            Divider()

            Picker("Provider", selection: $bridgeMode) {
                ForEach(AIProvider.allCases) { provider in
                    Label(provider.displayName, systemImage: provider.systemImage).tag(provider.rawValue)
                }
            }
            .pickerStyle(.inline)

            Picker("Model", selection: $selectedModelID) {
                ForEach(modelOptions) { model in
                    Text(model.name).tag(model.id)
                }
            }
            .pickerStyle(.inline)

            Button {
                onOpenSettings()
            } label: {
                Label("API Keys & AI Settings…", systemImage: "key")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: config.provider.systemImage)
                    .font(.system(size: 10, weight: .bold))
                Text(selectedModelDisplayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundColor(theme.tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(theme.tint.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
        }
        .accessibilityLabel("Spark AI model:\(config.provider.displayName), \(selectedModelDisplayName)")
    }

    // MARK: - Chat thread

    private func chatThread(_ theme: MayoThemeResolved) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                // Lazy: long threads only build the rows near the visible area. The bottom marker stays the
                // last child, so `scrollTo(threadBottomID)` still lands on the latest reply.
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(controller.chatMessages) { message in
                        Group {
                            if message.role == .user {
                                userBubble(message, theme: theme)
                            } else {
                                assistantReply(message, theme: theme)
                            }
                        }
                        .id(message.id)
                        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .bottom)), removal: .opacity))
                    }
                    Color.clear.frame(height: 1).id(Self.threadBottomID)
                }
                .padding(.vertical, 4)
                .animation(.spring(response: 0.3, dampingFraction: 0.9), value: controller.chatMessages)
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear { threadHeight = geo.size.height }
                        .onChange(of: geo.size.height) { threadHeight = $0 }
                })
            }
            // Up to its content height (max 340), but it gives way first when the space above the keyboard is
            // short, so the header and composer always stay visible.
            .frame(minHeight: 44, maxHeight: min(max(threadHeight, 44), 340))
            .onAppear { proxy.scrollTo(Self.threadBottomID, anchor: .bottom) }
            .onChange(of: controller.chatMessages) { _ in
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(Self.threadBottomID, anchor: .bottom)
                }
            }
            .onChange(of: isPromptFocused) { focused in
                guard focused else { return }
                // The thread shrinks as the keyboard comes up; keep the latest reply in view.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(Self.threadBottomID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private static let threadBottomID = "sparkle-thread-bottom"

    private func userBubble(_ message: MayoChatMessage, theme: MayoThemeResolved) -> some View {
        HStack {
            Spacer(minLength: 48)
            Text(message.text)
                .font(.subheadline)
                .foregroundColor(theme.textColor)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    theme.userBubbleColor,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You: \(message.text)")
    }

    private func assistantReply(_ message: MayoChatMessage, theme: MayoThemeResolved) -> some View {
        HStack(alignment: .top, spacing: 10) {
            MayoBadge(size: 22, gradient: theme.badgeGradient, tint: theme.tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 6) {
                if !message.steps.isEmpty {
                    stepsLine(message)
                }

                if message.isPending {
                    thinkingIndicator(theme)
                } else if message.isError {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.orange)
                        Text(message.text)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(replyText(message))
                        .font(.subheadline)
                        .foregroundColor(theme.textColor)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    copyButton(message)
                }

                if !message.isPending, let summary = controller.runSummaries[message.id] {
                    Text(summary)
                        .font(.caption2)
                        .foregroundColor(theme.secondaryTextColor.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel("Run summary: \(summary)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .padding(.trailing, 4)
    }

    /// Live progress: animated sparkle dots plus the controller's current status, with a Stop control.
    private func thinkingIndicator(_ theme: MayoThemeResolved) -> some View {
        HStack(spacing: 8) {
            ThinkingDots(gradient: theme.badgeGradient)
            Text(controller.statusText.isEmpty ? "Thinking..." : controller.statusText)
                .font(.footnote)
                .foregroundColor(theme.secondaryTextColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button {
                Haptics.medium()
                controller.stopTakeover()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.primary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color(.tertiarySystemFill)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop Spark Agent")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color(.tertiarySystemFill).opacity(0.62), in: Capsule())
    }

    /// Compact, collapsible "Used the browser · N steps" line for Browser Use replies.
    private func stepsLine(_ message: MayoChatMessage) -> some View {
        let expanded = expandedStepsID == message.id
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandedStepsID = expanded ? nil : message.id
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "globe")
                        .font(.system(size: 9, weight: .bold))
                    Text("Used the browser · \(message.steps.count) step\(message.steps.count == 1 ? "" : "s")")
                        .font(.caption.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color(.tertiarySystemFill).opacity(0.65), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Hide browser steps" : "Show browser steps")

            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(message.steps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(step)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .transition(.opacity)
            }
        }
    }

    private func copyButton(_ message: MayoChatMessage) -> some View {
        let copied = copiedMessageID == message.id
        return Button {
            // Private-tab replies stay on this device (no Universal Clipboard) and expire after 2 minutes.
            SecurePasteboard.copyText(message.text, isPrivate: isPrivate)
            copiedMessageID = message.id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                Text(copied ? "Copied" : "Copy")
                    .font(.caption2.weight(.medium))
            }
            .foregroundColor(.secondary)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied reply" : "Copy reply")
    }

    /// Renders light inline Markdown (bold, italics, code, links) while keeping line breaks.
    /// Parsed once per message and re-parsed only when its text changes (streaming updates).
    private func replyText(_ message: MayoChatMessage) -> AttributedString {
        markdownCache.attributed(for: message.id, text: message.text)
    }

    // MARK: - Quick actions

    /// Built-in starter chips, shown ahead of the user's saved prompts.
    private static let starterChips: [(label: String, prompt: String)] = [
        ("Summarize", "Summarize this page"),
        ("Fill form", "Fill out the form on this page"),
        ("Explain", "Explain this page in simple terms")
    ]

    private static let continuePrompt = "Continue from where you left off."

    /// Idle only: Continue (after a step limit / handoff) and, while the prompt is empty, the macro chips.
    private var showsQuickActions: Bool {
        !controller.isRunning && (controller.canContinue || trimmedPrompt.isEmpty)
    }

    /// Starter chips plus saved prompts, skipping saved ones that repeat a starter prompt.
    private var quickChips: [(id: String, label: String, prompt: String)] {
        let starters = Self.starterChips.map { (id: "starter-\($0.label)", label: $0.label, prompt: $0.prompt) }
        let starterPrompts = Set(Self.starterChips.map { $0.prompt.lowercased() })
        let saved = macroManager.macros
            .filter { !starterPrompts.contains($0.prompt.lowercased()) }
            .map { (id: $0.id.uuidString, label: $0.label, prompt: $0.prompt) }
        return starters + saved
    }

    /// Compact (30 pt) horizontally scrolling row above the composer.
    private func quickActionsRow(_ theme: MayoThemeResolved) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                if controller.canContinue {
                    Button {
                        // `triggerSubmit` gives the light haptic and sends with the current tab/settings.
                        promptText = Self.continuePrompt
                        triggerSubmit()
                    } label: {
                        Label("Continue", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(theme.badgeGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Continue Spark from where it left off")
                }
                if trimmedPrompt.isEmpty {
                    ForEach(quickChips, id: \.id) { chip in
                        Button {
                            // Same as a saved-prompt tap in the + menu: fill the composer for review.
                            Haptics.light()
                            promptText = chip.prompt
                            isPromptFocused = true
                        } label: {
                            Text(chip.label)
                                .font(.caption.weight(.medium))
                                .foregroundColor(theme.textColor)
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .frame(height: 28)
                                .background(Color(.tertiarySystemFill).opacity(0.65), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.3), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Prompt: \(chip.label)")
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 30)
    }

    // MARK: - Composer

    /// Grows to 4 lines on iOS 16+; a single-line field on iOS 15 (where Return submits via `.onSubmit`).
    @ViewBuilder
    private var promptField: some View {
        if #available(iOS 16.0, *) {
            TextField("Ask Spark or tell it what to do...", text: $promptText, axis: .vertical)
                .lineLimit(1...4)
        } else {
            TextField("Ask Spark or tell it what to do...", text: $promptText)
        }
    }

    private func composer(_ theme: MayoThemeResolved) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            plusMenu(theme)

            promptField
                .font(.body)
                .foregroundColor(theme.textColor)
                .focused($isPromptFocused)
                .submitLabel(.go)
                // A vertical-axis TextField never fires `.onSubmit` on iOS: Return inserts "\n" instead.
                .onSubmit { triggerSubmit() }
                .onChange(of: promptText) { newValue in
                    handlePromptChange(newValue)
                }
                .padding(.vertical, 8)

            micButton

            Button {
                if controller.isRunning {
                    Haptics.medium()
                    controller.stopTakeover()
                } else {
                    triggerSubmit()
                }
            } label: {
                Image(systemName: controller.isRunning ? "stop.fill" : "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(controller.isRunning || !trimmedPrompt.isEmpty ? .white : Color(.tertiaryLabel))
                    .frame(width: 36, height: 36)
                    .background(controller.isRunning || !trimmedPrompt.isEmpty ? AnyShapeStyle(theme.badgeGradient) : AnyShapeStyle(Color(.quaternarySystemFill)), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!controller.isRunning && trimmedPrompt.isEmpty)
            .accessibilityLabel(controller.isRunning ? "Stop Spark Agent" : "Run Spark Agent")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground).opacity(colorScheme == .dark ? 0.62 : 0.78),
                    in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(isPromptFocused ? AnyShapeStyle(theme.tint.opacity(0.75)) : AnyShapeStyle(Color(.separator).opacity(0.35)),
                              lineWidth: isPromptFocused ? 1.25 : 0.75)
        )
        .animation(.easeInOut(duration: 0.15), value: isPromptFocused)
        // Once per run, as it finishes: success or error. A user Stop leaves both messages nil (its own tap
        // already gave a medium haptic), so it stays silent here.
        .onChange(of: controller.isRunning) { running in
            guard !running else { return }
            if controller.errorMessage != nil {
                Haptics.error()
            } else if controller.completionMessage != nil {
                Haptics.success()
            }
        }
    }

    /// `+` inside the text bar: Browser Use toggle, saved prompts, and Add Prompt.
    private func plusMenu(_ theme: MayoThemeResolved) -> some View {
        Menu {
            Toggle(isOn: $browserUseEnabled) {
                Label("Browser Use", systemImage: "globe")
            }

            Section("Saved Prompts") {
                if macroManager.macros.isEmpty {
                    Text("No saved prompts yet")
                }
                ForEach(macroManager.macros) { macro in
                    Button {
                        promptText = macro.prompt
                        isPromptFocused = true
                    } label: {
                        Label(macro.label, systemImage: "text.bubble")
                    }
                }
                if !macroManager.macros.isEmpty {
                    Menu {
                        ForEach(macroManager.macros) { macro in
                            Button(role: .destructive) {
                                macroManager.delete(macro)
                            } label: {
                                Label(macro.label, systemImage: "trash")
                            }
                        }
                    } label: {
                        Label("Delete Prompt", systemImage: "trash")
                    }
                }
            }

            Section {
                Button {
                    newMacroLabel = ""
                    newMacroPrompt = promptText
                    showAddMacroAlert = true
                } label: {
                    Label("Add Prompt", systemImage: "plus.circle")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(browserUseEnabled ? .white : .primary)
                .frame(width: 36, height: 36)
                .background {
                    if browserUseEnabled {
                        Circle().fill(theme.badgeGradient)
                    } else {
                        Circle().fill(Color(.tertiarySystemFill))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if browserUseEnabled {
                        Image(systemName: "globe")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(theme.tint)
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(Color(.systemBackground)))
                            .offset(x: 3, y: -3)
                    }
                }
        }
        .compatFixedMenuOrder()
        .accessibilityLabel("Prompts and Browser Use")
        .accessibilityValue(browserUseEnabled ? "Browser Use on" : "Browser Use off")
    }

    private var micButton: some View {
        Image(systemName: speechManager.isRecording ? "mic.fill" : "mic")
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(speechManager.isRecording ? .white : .primary)
            .frame(width: 36, height: 36)
            .background(speechManager.isRecording ? Color.red : Color(.tertiarySystemFill), in: Circle())
            .scaleEffect(speechManager.isRecording ? 1.08 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: speechManager.isRecording)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if micPressStartTime == nil {
                            micPressStartTime = Date()
                            if !speechManager.isRecording {
                                Task {
                                    await speechManager.startRecording { transcribed in
                                        promptText = transcribed
                                    }
                                }
                            } else {
                                speechManager.stopRecording()
                                micPressStartTime = .distantFuture
                            }
                        }
                    }
                    .onEnded { _ in
                        let start = micPressStartTime
                        micPressStartTime = nil
                        if let start, start != .distantFuture {
                            // If held >= 0.35s, treat as push-to-talk and stop on release
                            if Date().timeIntervalSince(start) >= 0.35 {
                                speechManager.stopRecording()
                            }
                        }
                    }
            )
            .accessibilityLabel(speechManager.isRecording ? "Stop Recording" : "Tap or Hold to Speak")
            .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var speechStatus: some View {
        if let speechError = speechManager.errorMessage {
            Text(speechError)
                .font(.caption)
                .foregroundColor(.red)
        } else if speechManager.isRecording {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                Text("Listening... Speak your command")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Usage (bridge only)

    private var usagePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Antigravity Quota")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer()
                if controller.isLoadingUsage {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Refresh") {
                        Task { await controller.refreshUsage(bridgeBaseURL: config.bridgeBaseURL, bridgeToken: config.bridgeToken) }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(MayoStyle.tint)
                }
            }

            if let err = controller.usageError {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.orange)
            } else if controller.quotaEntries.isEmpty && !controller.isLoadingUsage {
                Text("No quota data available.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                ForEach(controller.quotaEntries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("\(entry.group) • \(entry.window.replacingOccurrences(of: " Remaining", with: ""))")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(entry.remaining)%")
                                .font(.caption2.weight(.bold))
                                .foregroundColor(entry.remaining > 25 ? .green : .orange)
                        }
                        ProgressView(value: Double(entry.remaining), total: 100.0)
                            .tint(entry.group.contains("Claude") ? .purple : MayoStyle.tint)
                        Text("Resets: \(entry.resets_at)")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Helpers

    /// Provider models, plus the current selection if it's a custom ID not in the list.
    private var modelOptions: [AgentModelOption] {
        var models = controller.availableModels
        if !selectedModelID.isEmpty, !models.contains(where: { $0.id == selectedModelID }) {
            models.insert(AgentModelOption(id: selectedModelID, name: selectedModelID), at: 0)
        }
        return models
    }

    private var selectedModelDisplayName: String {
        if let model = controller.availableModels.first(where: { $0.id == selectedModelID }) {
            return model.name
        }
        return selectedModelID.isEmpty ? config.provider.displayName : selectedModelID
    }

    /// Tab title only; host (or "Current Tab") is just the fallback for untitled pages.
    private var pageContextLabel: String {
        let title = pageTitle.trimmed
        if !title.isEmpty { return title }
        let host = URL(string: pageURL)?.host ?? ""
        return host.isEmpty ? "Current Tab" : host
    }

    private func resetThreadUI() {
        copiedMessageID = nil
        expandedStepsID = nil
    }

    private var trimmedPrompt: String {
        promptText.trimmed
    }

    /// Turns the Return / Go key into Send. A single typed line break (exactly one character added, and it's
    /// a newline) is a key press: it's removed again and the prompt is sent, or just dropped when the prompt
    /// is empty. Pasted or dictated multi-line text keeps its line breaks.
    private func handlePromptChange(_ newValue: String) {
        let previous = previousPromptText
        previousPromptText = newValue
        guard newValue.count == previous.count + 1,
              newValue.filter(\.isNewline).count == previous.filter(\.isNewline).count + 1 else { return }
        previousPromptText = previous
        promptText = previous
        triggerSubmit()
    }

    private func triggerSubmit() {
        guard !trimmedPrompt.isEmpty else { return }
        // Defense in depth: the browser also swaps the drawer for a notice in this case.
        guard !(isPrivate && disableAIInPrivateTabs) else { return }
        Haptics.light()
        speechManager.stopRecording()
        isPromptFocused = false
        onSubmit()
    }
}

/// Caches inline-Markdown `AttributedString`s for Spark replies, keyed by message ID plus a hash of the text so
/// a reply that is still streaming is re-parsed whenever its content changes.
private final class SparkleMarkdownCache {
    private struct Entry {
        let textHash: Int
        let textLength: Int
        let value: AttributedString
    }

    private var entries: [UUID: Entry] = [:]
    private static let maxEntries = 200

    func attributed(for id: UUID, text: String) -> AttributedString {
        let hash = text.hashValue
        let length = text.utf8.count
        if let entry = entries[id], entry.textHash == hash, entry.textLength == length {
            return entry.value
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let value = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        if entries.count >= Self.maxEntries { entries.removeAll(keepingCapacity: true) }
        entries[id] = Entry(textHash: hash, textLength: length, value: value)
        return value
    }
}

/// Three softly pulsing gradient dots shown while Spark is working.
private struct ThinkingDots: View {
    var gradient: LinearGradient = MayoStyle.gradient
    @State private var animating = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(gradient)
                    .frame(width: 6, height: 6)
                    .scaleEffect(animating ? 1.0 : 0.55)
                    .opacity(animating ? 1.0 : 0.4)
                    .animation(
                        .easeInOut(duration: 0.55).repeatForever(autoreverses: true).delay(Double(index) * 0.18),
                        value: animating
                    )
            }
        }
        .onAppear { animating = true }
        .accessibilityLabel("Spark is thinking")
    }
}
