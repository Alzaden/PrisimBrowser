import SwiftUI
import UIKit

/// Which part of the Safari-style chrome to render.
enum SafariBarPart {
    case full          // address pill + toolbar (bottom layout)
    case addressOnly   // address pill only (top layout)
    case toolbarOnly   // toolbar only (top layout, bottom of screen)
}

/// Safari-style browser chrome: rounded address pill (gear page menu, centered domain, reload) and 5-button toolbar (AI in center).
struct TopBarView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var bookmarksManager: BookmarksManager
    @ObservedObject var historyManager: HistoryManager

    let tabCount: Int
    let isAgentActive: Bool
    let isBottomBar: Bool
    var part: SafariBarPart = .full
    let onToggleAgentDrawer: () -> Void
    let onOpenTabSwitcher: () -> Void
    let onOpenBookmarks: () -> Void
    let onOpenHistory: () -> Void
    let onOpenDownloads: () -> Void
    let onOpenFindInPage: () -> Void
    let onOpenReaderMode: () -> Void
    let onSharePage: () -> Void
    let onOpenSiteSettings: () -> Void
    let onOpenUserscripts: () -> Void
    let onOpenSettings: () -> Void
    let onTranslate: (String) -> Void
    var onNewTab: () -> Void = {}
    var onNewPrivateTab: () -> Void = {}
    var onCloseTab: () -> Void = {}
    /// On-device (Apple Translation, iOS 18+) translation: (BCP-47 code, display name).
    var onTranslateOnDevice: (String, String) -> Void = { _, _ in }
    /// Opens the WebExtensions manager (Site & Privacy menu).
    var onOpenExtensions: () -> Void = {}
    var onOpenTaskManager: () -> Void = {}
    /// Page Tools → Hide Distracting Items.
    var onHideDistractingItems: () -> Void = {}

    @AppStorage("ag_aiEnabled") private var aiEnabled = true
    /// Website Dark Mode per-site toggle in the page menu (re-renders the menu when a site's choice changes).
    @ObservedObject private var darkModeStore = WebsiteDarkMode.shared

    @State private var urlInput: String = ""
    /// "Forget This Site" (page menu) waiting for confirmation.
    @State private var showForgetSiteConfirmation = false
    /// Drives both the editing UI and the text field's first-responder state. (Previously a `@FocusState`
    /// gated the field's own existence, so setting it from the pill never focused anything.)
    /// Owned by `BrowserView`, whose bottom layout decides from it whether the bar rides the keyboard.
    @Binding var isURLFocused: Bool
    @Environment(\.colorScheme) private var systemColorScheme

    private var displayHost: String {
        guard let host = URL(string: tab.urlString)?.host, !host.isEmpty else {
            return tab.urlString.isEmpty ? "Search or enter website name" : tab.urlString
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var isSecure: Bool {
        tab.urlString.lowercased().hasPrefix("https://")
    }

    /// Bookmark / history matches for the text being typed. Cached in `@State` and recomputed only when the query or
    /// focus changes (`refreshSuggestions`): the body used to rescan every bookmark and history entry several times
    /// per render (layout checks and the list itself), on every keystroke. One pass, capped at 5 results.
    @State private var autocompleteSuggestions: [AddressSuggestion] = []

    private func refreshSuggestions() {
        let q = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isURLFocused, !q.isEmpty else {
            if !autocompleteSuggestions.isEmpty { autocompleteSuggestions = [] }
            return
        }
        func matches(_ text: String) -> Bool {
            text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var results: [AddressSuggestion] = []
        var seen = Set<String>()
        for bm in bookmarksManager.bookmarks where matches(bm.title) || matches(bm.urlString) {
            if seen.insert(bm.urlString).inserted { results.append(AddressSuggestion(title: bm.title, url: bm.urlString)) }
            if results.count >= 5 { break }
        }
        if results.count < 5 {
            for entry in historyManager.entries where matches(entry.title) || matches(entry.urlString) {
                if seen.insert(entry.urlString).inserted {
                    results.append(AddressSuggestion(title: entry.title, url: entry.urlString))
                }
                if results.count >= 5 { break }
            }
        }
        if results != autocompleteSuggestions { autocompleteSuggestions = results }
    }

    var body: some View {
        VStack(spacing: 0) {
            if part != .toolbarOnly {
                if isBottomBar && !autocompleteSuggestions.isEmpty {
                    suggestionsList
                }
                addressRow
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, part == .full ? 0 : 8)
                if !isBottomBar && !autocompleteSuggestions.isEmpty {
                    suggestionsList
                }
            }

            if part != .addressOnly && !isURLFocused {
                toolbarRow
            }
        }
        .background(.bar)
        .overlay(alignment: part == .addressOnly ? .bottom : .top) {
            Divider().opacity(0.6)
        }
        .onAppear { urlInput = tab.urlString }
        .onChange(of: tab.urlString) { newValue in
            if !isURLFocused { urlInput = newValue }
        }
        .onChange(of: tab.id) { _ in
            isURLFocused = false
            urlInput = tab.urlString
        }
        // Instant lookups: warm the search engine's DNS / TLS connection as soon as the user starts typing.
        .onChange(of: isURLFocused) { focused in
            if focused { SearchPrewarmer.warm(for: tab) }
            refreshSuggestions()
        }
        .onChange(of: urlInput) { _ in refreshSuggestions() }
        .animation(.easeInOut(duration: 0.2), value: isURLFocused)
        // Like Safari, Private Browsing tints the chrome dark regardless of the system appearance.
        .environment(\.colorScheme, tab.isPrivate ? .dark : systemColorScheme)
    }

    // MARK: - Address Pill

    private var addressRow: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottom) {
                HStack(spacing: 6) {
                    if isURLFocused {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.secondary)
                        AddressTextField(
                            text: $urlInput,
                            isEditing: $isURLFocused,
                            placeholder: "Search or enter website name",
                            onSubmit: { go(to: $0) }
                        )
                    } else {
                        pageMenu

                        Button {
                            urlInput = tab.urlString
                            isURLFocused = true
                        } label: {
                            HStack(spacing: 5) {
                                if tab.isPrivate {
                                    Image(systemName: "hand.raised.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                } else if isSecure {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(.secondary)
                                }
                                Text(displayHost)
                                    .font(.system(size: 17))
                                    .foregroundColor(tab.urlString.isEmpty ? .secondary : .primary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { pillPasteMenu }

                        Button { tab.reloadOrStop() } label: {
                            Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: 30, height: 36)
                        }
                        .accessibilityLabel(tab.isLoading ? "Stop" : "Reload")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 46)
                // Observes only the tab's progress, so progress ticks don't re-render the whole bar; it fades itself
                // in and out with the load. An overlay, so it never changes the field's height.
                .overlay(alignment: .bottom) {
                    if !isURLFocused {
                        AddressProgressBar(progressState: tab.progressState)
                            .padding(.horizontal, 14)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            if isURLFocused {
                Button("Cancel") {
                    urlInput = tab.urlString
                    isURLFocused = false
                }
                .font(.system(size: 17))
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    private func go(to input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        urlInput = trimmed
        tab.navigate(to: trimmed)
        isURLFocused = false
    }

    /// Safari-style long-press menu on the address pill.
    @ViewBuilder
    private var pillPasteMenu: some View {
        if UIPasteboard.general.hasStrings {
            Button {
                if let s = UIPasteboard.general.string { go(to: s) }
            } label: {
                Label("Paste and Go", systemImage: "arrow.right.circle")
            }
            Button {
                urlInput = UIPasteboard.general.string ?? urlInput
                isURLFocused = true
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
            }
        }
        if !tab.urlString.isEmpty {
            Button {
                SecurePasteboard.copyLink(tab.urlString)
            } label: {
                Label("Copy Link", systemImage: "link")
            }
        }
    }

    // MARK: - Page Menu (gear)

    /// Kept short (9 rows) so it opens fully on screen from the bottom bar instead of scrolling: quick page
    /// actions, then two sub-menus (Page Tools, Site & Privacy), then Share / Copy Link / Downloads / Settings.
    private var pageMenu: some View {
        Menu {
            Section {
                Button(action: onOpenFindInPage) {
                    Label("Find on Page", systemImage: "doc.text.magnifyingglass")
                }
                Button(action: onOpenReaderMode) {
                    Label("Show Reader", systemImage: "doc.plaintext")
                }
                translateMenu
            }

            Section {
                pageToolsMenu
                sitePrivacyMenu
            }

            Section {
                Button(action: onSharePage) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(tab.urlString.isEmpty)
                Button {
                    // Local-only (no Universal Clipboard) and expires after 2 minutes.
                    SecurePasteboard.copyLink(tab.urlString)
                } label: {
                    Label("Copy Link", systemImage: "link")
                }
                Button(action: onOpenDownloads) {
                    Label("Downloads", systemImage: "arrow.down.circle")
                }
                Button(action: onOpenSettings) {
                    Label("Browser Settings", systemImage: "gearshape")
                }
            }
        } label: {
            Image(systemName: tab.isDesktopMode ? "desktopcomputer" : "gearshape")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(tab.isTranslatedPage || tab.isDesktopMode || tab.isHidingDistractions ? .accentColor : .primary)
                .frame(width: 32, height: 36)
                .overlay(alignment: .topTrailing) { BlockedCountBadge(count: tab.blockedCount) }
        }
        .accessibilityLabel("Page Menu")
        .confirmationDialog(
            "Forget \(tab.currentPageHost.flatMap { SiteContentBlocking.site(of: $0) } ?? "This Site")?",
            isPresented: $showForgetSiteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Forget This Site", role: .destructive) {
                let currentTab = tab
                let history = historyManager
                Task { @MainActor in
                    await SiteDataForgetter.forgetCurrentSite(of: currentTab, historyManager: history)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this site's cookies, website data, history and site settings, including its subdomains. The tab goes to the start page.")
        }
    }

    /// Translate sub-menu (on-device or AI, plus View Original after a translation).
    private var translateMenu: some View {
        Menu {
            if tab.isTranslatedPage {
                Button(action: { tab.showOriginalPage() }) {
                    Label("View Original", systemImage: "arrow.uturn.backward")
                }
                Divider()
            }
            if #available(iOS 18.0, *) {
                Menu {
                    ForEach(Self.translateLanguages, id: \.code) { lang in
                        Button(lang.name) { onTranslateOnDevice(lang.onDeviceCode, lang.name) }
                    }
                } label: {
                    Label("On-Device (Private)", systemImage: "lock.iphone")
                }
                Menu {
                    ForEach(Self.translateLanguages, id: \.code) { lang in
                        Button(lang.name) { onTranslate(lang.name) }
                    }
                } label: {
                    Label("With AI", systemImage: "sparkles")
                }
            } else {
                ForEach(Self.translateLanguages, id: \.code) { lang in
                    Button(lang.name) { onTranslate(lang.name) }
                }
            }
        } label: {
            Label("Translate", systemImage: "translate")
        }
    }

    /// Page Tools sub-menu: Hide Distracting Items, desktop/mobile site, zoom, fullscreen, Task Manager and the
    /// per-site Anti-Anti-Adblock switch.
    private var pageToolsMenu: some View {
        Menu {
            Button(action: onHideDistractingItems) {
                Label("Hide Distracting Items", systemImage: "eye.slash")
            }
            .disabled(tab.urlString.isEmpty || tab.showsFavoritesPage)
            Button(action: { tab.toggleDesktopMode() }) {
                Label(tab.isDesktopMode ? "Request Mobile Website" : "Request Desktop Website",
                      systemImage: tab.isDesktopMode ? "iphone" : "desktopcomputer")
            }
            Menu {
                ForEach(PageZoomScript.levels, id: \.self) { level in
                    Button {
                        tab.setPageZoom(level)
                    } label: {
                        if abs(level - tab.pageZoom) < 0.001 {
                            Label(PageZoomScript.percentLabel(level), systemImage: "checkmark")
                        } else {
                            Text(PageZoomScript.percentLabel(level))
                        }
                    }
                }
            } label: {
                Label("Page Zoom (\(PageZoomScript.percentLabel(tab.pageZoom)))", systemImage: "textformat.size")
            }
            Button {
                BrowserChromeState.shared.enterFullscreen()
            } label: {
                Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button(action: onOpenTaskManager) {
                Label("Task Manager", systemImage: "cpu")
            }
            // Offline copies into Downloads (Private tabs: the temporary Private folder), then the Share Sheet.
            Button {
                OfflinePageSaver.save(.webArchive, from: tab)
            } label: {
                Label("Save Page (.webarchive)", systemImage: "archivebox")
            }
            .disabled(!OfflinePageSaver.canSave(tab))
            Button {
                OfflinePageSaver.save(.pdf, from: tab)
            } label: {
                Label("Save as PDF", systemImage: "doc.richtext")
            }
            .disabled(!OfflinePageSaver.canSave(tab))
            // Per site (this host only); reloads the tab so the script runs before the site's own code.
            if tab.currentPageHost != nil, tab.siteSettingsManager != nil {
                Toggle(isOn: Binding(
                    get: { tab.isAntiAdblockEnabledForCurrentSite },
                    set: { tab.setAntiAdblockForCurrentSite($0) }
                )) {
                    Label("Anti-Anti-Adblock (Experimental)", systemImage: "shield.slash")
                }
            }
        } label: {
            Label("Page Tools", systemImage: "wrench.and.screwdriver")
        }
    }

    /// Site & Privacy sub-menu: per-site dark mode, ad & tracker blocking, history, site settings and userscripts.
    private var sitePrivacyMenu: some View {
        Menu {
            Section {
                if WebsiteDarkMode.isAvailable, let darkHost = URL(string: tab.urlString)?.host, !darkHost.isEmpty {
                    Toggle(isOn: Binding(
                        get: { darkModeStore.applies(toHost: darkHost) },
                        set: { darkModeStore.setEnabled($0, forHost: darkHost) }
                    )) {
                        Label("Dark Mode for This Site", systemImage: "moon")
                    }
                }
                if !tab.isPrivate, let host = URL(string: tab.urlString)?.host, let site = HistoryManager.site(of: host) {
                    Toggle(isOn: Binding(
                        get: { historyManager.isForgotten(host: host) },
                        set: { historyManager.setForgotten($0, host: host) }
                    )) {
                        Label("Forget \(site) in History", systemImage: "clock.badge.xmark")
                    }
                }
                Button(action: onOpenSiteSettings) {
                    Label("Website Settings", systemImage: "gearshape.2")
                }
                Button(action: onOpenUserscripts) {
                    Label("Userscripts (Mods)", systemImage: "puzzlepiece.extension")
                }
                // WebExtensions need iOS 18.4 (Userscripts stay available everywhere).
                if #available(iOS 18.4, *) {
                    Button(action: onOpenExtensions) {
                        Label("Extensions", systemImage: "puzzlepiece.extension.fill")
                    }
                }
            }

            PageShieldMenuSection(tab: tab, onForgetSite: { showForgetSiteConfirmation = true })
        } label: {
            Label(
                tab.blockedCount > 0 ? "Site & Privacy (\(tab.blockedCount) blocked)" : "Site & Privacy",
                systemImage: "hand.raised"
            )
        }
    }

    // MARK: - Toolbar

    private var toolbarRow: some View {
        HStack(spacing: 0) {
            toolbarButton("chevron.left", enabled: tab.canGoBack, label: "Back") { tab.goBack() }
            toolbarButton("chevron.right", enabled: tab.canGoForward, label: "Forward") { tab.goForward() }

            if aiEnabled {
                Button(action: onToggleAgentDrawer) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(
                            isAgentActive
                                ? AnyShapeStyle(Color.accentColor)
                                : AnyShapeStyle(LinearGradient(colors: [.cyan, .blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        )
                        .frame(maxWidth: .infinity, minHeight: part == .full ? 38 : 44)
                }
                .accessibilityLabel("Spark AI")
            }

            Button(action: onOpenBookmarks) {
                Image(systemName: "book")
                    .font(.system(size: 21, weight: .regular))
                    .frame(maxWidth: .infinity, minHeight: part == .full ? 38 : 44)
            }
            .contextMenu {
                Button {
                    bookmarksManager.toggleBookmark(title: tab.title, urlString: tab.urlString)
                } label: {
                    let saved = bookmarksManager.isBookmarked(tab.urlString)
                    Label(saved ? "Remove Bookmark" : "Add Bookmark", systemImage: saved ? "bookmark.slash" : "bookmark")
                }
                Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
            }
            .accessibilityLabel("Bookmarks")

            Button(action: onOpenTabSwitcher) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 21, weight: .regular))
                    .frame(maxWidth: .infinity, minHeight: part == .full ? 38 : 44)
            }
            .contextMenu {
                Button(action: onNewTab) { Label("New Tab", systemImage: "plus.square.on.square") }
                Button(action: onNewPrivateTab) { Label("New Private Tab", systemImage: "hand.raised") }
                Divider()
                Button(role: .destructive, action: onCloseTab) { Label("Close This Tab", systemImage: "xmark") }
            }
            .accessibilityLabel("Tabs (\(tabCount))")
        }
        .foregroundColor(.accentColor)
        .padding(.horizontal, 8)
    }

    private func toolbarButton(_ icon: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: part == .full ? 38 : 44)
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - Autocomplete

    private var suggestionsList: some View {
        VStack(spacing: 0) {
            ForEach(autocompleteSuggestions, id: \.url) { item in
                Button {
                    urlInput = item.url
                    tab.navigate(to: item.url)
                    isURLFocused = false
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: bookmarksManager.isBookmarked(item.url) ? "book.fill" : "clock")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.system(size: 16))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(item.url)
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 50)
            }
        }
    }

    /// `onDeviceCode` is the identifier Apple's Translation framework expects (script subtag for Chinese).
    private static let translateLanguages: [(name: String, code: String, onDeviceCode: String)] = [
        ("English", "en", "en"), ("Spanish", "es", "es"), ("French", "fr", "fr"), ("German", "de", "de"),
        ("Arabic", "ar", "ar"), ("Chinese (Simplified)", "zh-CN", "zh-Hans"), ("Japanese", "ja", "ja"),
        ("Korean", "ko", "ko"), ("Portuguese", "pt", "pt"), ("Italian", "it", "it"), ("Russian", "ru", "ru"),
        ("Hindi", "hi", "hi")
    ]
}

/// One address-bar autocomplete row (a bookmark or history match).
struct AddressSuggestion: Equatable {
    let title: String
    let url: String
}

// MARK: - Loading progress bar

/// Safari's loading bar under the address pill. It alone observes `TabProgressState`, so progress updates
/// re-render just this view rather than the whole `TopBarView`. It stays in the hierarchy at all times and
/// manages its own visibility: the fill eases out towards each new progress value, and when the load ends
/// (progress reaches 1, `didFinish`, stop or failure) it runs to 100% and then fades out, instead of lingering
/// or vanishing mid-stride.
private struct AddressProgressBar: View {
    @ObservedObject var progressState: TabProgressState
    /// The fill fraction on screen (animated towards `progressState.progress`).
    @State private var shown: Double = 0
    @State private var opacity: Double = 0
    /// Bumped on every load start / finish so a pending fade-out from an earlier load can't hide a newer one.
    @State private var generation = 0

    private static let height: CGFloat = 2.5

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: max(Self.height, geo.size.width * shown), height: Self.height)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: Self.height)
        .clipShape(Capsule())
        .opacity(opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if progressState.isLoading && progressState.progress < 1 { begin(at: progressState.progress) }
        }
        .onChange(of: progressState.isLoading) { loading in
            if loading { begin(at: progressState.progress) } else { finish() }
        }
        .onChange(of: progressState.progress) { progress in
            if progress >= 1 {
                finish()
            } else if progressState.isLoading {
                if opacity == 0 || progress < shown - 0.2 {
                    begin(at: progress) // a new load restarted the progress
                } else if progress > shown {
                    withAnimation(.easeOut(duration: 0.35)) { shown = progress }
                }
            }
        }
    }

    /// A load started: show the bar from the left edge (no animation back from a previous 100%).
    private func begin(at progress: Double) {
        generation += 1
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            shown = 0
            opacity = 1
        }
        withAnimation(.easeOut(duration: 0.35)) { shown = max(0.08, min(progress, 0.95)) }
    }

    /// The load finished (or stopped): run to 100%, then fade out and reset.
    private func finish() {
        guard opacity > 0 else { return }
        generation += 1
        let finishing = generation
        withAnimation(.easeOut(duration: 0.22)) { shown = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            guard generation == finishing else { return }
            withAnimation(.easeOut(duration: 0.3)) { opacity = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                guard generation == finishing else { return }
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) { shown = 0 }
            }
        }
    }
}

// MARK: - Address text field

/// UIKit-backed address field. Becomes first responder whenever `isEditing` is true, selects the whole
/// URL on focus (so Paste/Cmd+V replaces it, like Safari), and adds "Paste and Go" to the edit menu.
struct AddressTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isEditing: Bool
    var placeholder: String
    var onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.delegate = context.coordinator
        tf.placeholder = placeholder
        tf.font = .systemFont(ofSize: 17)
        tf.textColor = .label
        tf.keyboardType = .webSearch
        tf.returnKeyType = .go
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartQuotesType = .no
        tf.smartDashesType = .no
        tf.clearButtonMode = .whileEditing
        tf.accessibilityIdentifier = "AddressField"
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        tf.text = text
        return tf
    }

    func updateUIView(_ tf: UITextField, context: Context) {
        context.coordinator.parent = self
        if tf.text != text { tf.text = text }
        if isEditing, !tf.isFirstResponder {
            // The field may not be in a window yet on the first pass; try again on the next run loop.
            DispatchQueue.main.async {
                if self.isEditing, !tf.isFirstResponder { tf.becomeFirstResponder() }
            }
        } else if !isEditing, tf.isFirstResponder {
            tf.resignFirstResponder()
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AddressTextField
        init(_ parent: AddressTextField) { self.parent = parent }

        @objc func textChanged(_ tf: UITextField) {
            parent.text = tf.text ?? ""
        }

        func textFieldDidBeginEditing(_ tf: UITextField) {
            DispatchQueue.main.async { if tf.isFirstResponder, !(tf.text ?? "").isEmpty { tf.selectAll(nil) } }
        }

        func textFieldDidEndEditing(_ tf: UITextField) {
            // Focus moved elsewhere (e.g. the user tapped into the page): leave editing mode.
            if parent.isEditing { parent.isEditing = false }
        }

        func textFieldShouldReturn(_ tf: UITextField) -> Bool {
            parent.onSubmit(tf.text ?? "")
            return false
        }

        func textField(_ tf: UITextField, editMenuForCharactersIn range: NSRange,
                       suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard UIPasteboard.general.hasStrings else { return UIMenu(children: suggestedActions) }
            let pasteAndGo = UIAction(title: "Paste and Go") { [weak self] _ in
                guard let self, let s = UIPasteboard.general.string else { return }
                self.parent.text = s
                self.parent.onSubmit(s)
            }
            return UIMenu(children: [pasteAndGo] + suggestedActions)
        }
    }
}
