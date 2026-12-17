import SwiftUI
import UIKit

/// Which part of the Safari-style chrome to render.
enum SafariBarPart {
    case full          // address pill + toolbar (bottom layout)
    case addressOnly   // address pill only (top layout)
    case toolbarOnly   // toolbar only (top layout, bottom of screen)
    case duoTopBar     // iPhone Duo unfolded: top toolbar + horizontal tab strip
}

/// Safari-style browser chrome: rounded address pill (gear page menu, centered domain, reload) and 5-button toolbar (AI in center).
struct TopBarView: View {
    @ObservedObject var tab: BrowserTab
    let tabManager: BrowserTabManager
    @ObservedObject var bookmarksManager: BookmarksManager
    @ObservedObject var historyManager: HistoryManager

    let tabCount: Int
    let isAgentActive: Bool
    let isBottomBar: Bool
    var part: SafariBarPart = .full
    var isCollapsed: Bool = false
    var trailingSafeInset: CGFloat = 0
    var onExpand: () -> Void = {}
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
    /// Opens the WebExtensions manager (Site & Privacy menu).
    var onOpenExtensions: () -> Void = {}
    var onOpenTaskManager: () -> Void = {}
    /// Page Tools → Hide Distracting Items.
    var onHideDistractingItems: () -> Void = {}
    /// Toolbar / Bookmarks menu → Reading List.
    var onOpenReadingList: () -> Void = {}
    /// Tabs menu → Reopen Closed Tab (nil when nothing can be reopened).
    var onReopenClosedTab: (() -> Void)? = nil
    /// Open tabs for the "Switch to Tab" autocomplete rows (id, title, address).
    var openTabsProvider: () -> [(id: UUID, title: String, url: String)] = { [] }
    var onSwitchToTab: (UUID) -> Void = { _ in }
    /// Split View (Duo): whether it's open, whether its panes sit side by side (icon), and the open / exit action.
    var isSplitViewActive: Bool = false
    var splitSideBySide: Bool = false
    var onToggleSplitView: (() -> Void)? = nil

    @AppStorage("ag_aiEnabled") private var aiEnabled = true
    @AppStorage(BrowsingPrefs.showFullURLsKey) private var showFullURLs = false
    @AppStorage(BrowsingPrefs.splitViewEnabledKey) private var splitViewEnabled = BrowsingPrefs.defaultSplitViewEnabled
    @AppStorage(BrowsingPrefs.showUnicodeDomainsKey) private var showUnicodeDomains = false
    @AppStorage(BrowsingPrefs.addressBarAutocorrectKey) private var addressBarAutocorrect = false
    @AppStorage(ToolbarConfiguration.storageKey) private var toolbarActionsRaw = ToolbarConfiguration.defaultRawValue
    @AppStorage(AutocompletePrefs.topHitsKey) private var autocompleteTopHits = AutocompletePrefs.topHitsDefault
    @AppStorage(AutocompletePrefs.searchSuggestionsKey) private var autocompleteSearchSuggestions = AutocompletePrefs.searchSuggestionsDefault
    @AppStorage(AutocompletePrefs.bookmarksHistoryKey) private var autocompleteBookmarksHistory = AutocompletePrefs.bookmarksHistoryDefault
    @AppStorage(AutocompletePrefs.openTabsKey) private var autocompleteOpenTabs = AutocompletePrefs.openTabsDefault
    @AppStorage(PageTranslationBridge.autoTranslateKey) private var autoTranslatePages = PageTranslationBridge.autoTranslateDefault
    @AppStorage(PageTranslationBridge.targetLanguageKey) private var translateTargetLanguage = PageTranslationBridge.defaultTargetLanguageCode
    @ObservedObject private var readingList = ReadingListManager.shared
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
    @AppStorage(AppDefaults.appearanceKey) private var appAppearanceRaw = AppDefaults.appearance.rawValue

    private var effectiveColorScheme: ColorScheme {
        switch AppAppearance(rawValue: appAppearanceRaw) ?? AppDefaults.appearance {
        case .dark: return .dark
        case .light: return .light
        case .system: return systemColorScheme
        }
    }

    /// The host (or, with Show Full URLs, the whole address), with safe Unicode domains decoded when enabled.
    private var displayHost: String {
        AddressDisplay.text(for: tab.urlString, fullURL: showFullURLs, unicode: showUnicodeDomains)
    }

    private var isSecure: Bool {
        tab.urlString.lowercased().hasPrefix("https://")
    }

    /// Bookmark / history matches for the text being typed. Cached in `@State` and recomputed only when the query or
    /// focus changes (`refreshSuggestions`): the body used to rescan every bookmark and history entry several times
    /// per render (layout checks and the list itself), on every keystroke. One pass, capped at 5 results.
    @State private var autocompleteSuggestions: [AddressSuggestion] = []
    /// Live search suggestions for the current input (Search Suggestions switch); fetched debounced in `suggestionTask`.
    @State private var remoteSuggestions: [AddressSuggestion] = []
    @State private var suggestionTask: Task<Void, Never>?

    /// Local rows, then search suggestions (capped so the list never covers the whole page).
    private var displayedSuggestions: [AddressSuggestion] {
        guard !remoteSuggestions.isEmpty else { return autocompleteSuggestions }
        return autocompleteSuggestions + remoteSuggestions.prefix(max(3, 8 - autocompleteSuggestions.count))
    }

    private func refreshSuggestions() {
        let q = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        scheduleRemoteSuggestions(for: q)
        guard isURLFocused, !q.isEmpty, q != tab.urlString else {
            if !autocompleteSuggestions.isEmpty { autocompleteSuggestions = [] }
            return
        }
        func matches(_ text: String) -> Bool {
            text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        var results: [AddressSuggestion] = []
        var seen = Set<String>()
        if autocompleteBookmarksHistory {
            for bm in bookmarksManager.bookmarks where matches(bm.title) || matches(bm.urlString) {
                if seen.insert(bm.urlString).inserted {
                    results.append(AddressSuggestion(title: bm.title, url: bm.urlString, kind: .bookmark))
                }
                if results.count >= 5 { break }
            }
            if results.count < 5 {
                for entry in historyManager.entries where matches(entry.title) || matches(entry.urlString) {
                    if seen.insert(entry.urlString).inserted {
                        results.append(AddressSuggestion(title: entry.title, url: entry.urlString, kind: .history))
                    }
                    if results.count >= 5 { break }
                }
            }
            // Top Hit: the first match whose site name starts with what's typed (`git` → github.com) goes first.
            if autocompleteTopHits, let index = results.firstIndex(where: { Self.isTopHit($0.url, query: q) }) {
                var hit = results.remove(at: index)
                hit.kind = .topHit
                results.insert(hit, at: 0)
            }
        }
        if autocompleteOpenTabs {
            var tabRows: [AddressSuggestion] = []
            for open in openTabsProvider() where open.id != tab.id && !open.url.isEmpty
                && (matches(open.title) || matches(open.url)) {
                tabRows.append(AddressSuggestion(title: open.title, url: open.url, kind: .openTab(open.id)))
                if tabRows.count >= 2 { break }
            }
            results.insert(contentsOf: tabRows, at: results.first?.kind == .topHit ? 1 : 0)
        }
        if results != autocompleteSuggestions { autocompleteSuggestions = results }
    }

    private static func isTopHit(_ urlString: String, query: String) -> Bool {
        guard query.count >= 2, !query.contains(" "), var host = URL(string: urlString)?.host?.lowercased() else { return false }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.hasPrefix(query.lowercased())
    }

    /// Search Suggestions: fetched 180 ms after typing stops; every keystroke cancels the request in flight.
    private func scheduleRemoteSuggestions(for query: String) {
        suggestionTask?.cancel()
        suggestionTask = nil
        guard autocompleteSearchSuggestions, isURLFocused, !query.isEmpty, query != tab.urlString,
              !query.hasPrefix("!"), !Self.looksLikeAddress(query) else {
            if !remoteSuggestions.isEmpty { remoteSuggestions = [] }
            return
        }
        let engine = SearchEngine.current(isPrivate: tab.isPrivate)
        suggestionTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: SearchSuggestionService.debounceNanoseconds)
                let phrases = try await SearchSuggestionService.fetch(query, engine: engine)
                guard !Task.isCancelled, isURLFocused else { return }
                let rows = phrases.map { AddressSuggestion(title: $0, url: $0, kind: .searchSuggestion) }
                if rows != remoteSuggestions { remoteSuggestions = rows }
            } catch {
                // Cancelled by a newer keystroke, or offline: keep whatever is showing.
            }
        }
    }

    private static func looksLikeAddress(_ text: String) -> Bool {
        if text.contains("://") { return true }
        return text.contains(".") && !text.contains(" ")
    }

    var body: some View {
        Group {
            if part == .duoTopBar {
                duoTopBarView
            } else {
                classicBar
            }
        }
        // Instant lookups: warm the search engine's DNS / TLS connection as soon as the user starts typing.
        .onChange(of: isURLFocused) { focused in
            if focused { SearchPrewarmer.warm(for: tab) }
            refreshSuggestions()
        }
        .onChange(of: urlInput) { _ in refreshSuggestions() }
        .onDisappear { suggestionTask?.cancel() }
        .animation(.easeInOut(duration: 0.2), value: isURLFocused)
        // Like Safari, Private Browsing tints the chrome dark regardless of the system appearance.
        .environment(\.colorScheme, tab.isPrivate ? .dark : effectiveColorScheme)
    }

    private var classicBar: some View {
        VStack(spacing: 0) {
            if part != .toolbarOnly {
                if isBottomBar && !displayedSuggestions.isEmpty {
                    suggestionsList
                }
                addressRow
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, part == .full ? 0 : 8)
                if !isBottomBar && !displayedSuggestions.isEmpty {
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
        // The action gets the tab now shown: one reading `tab` could still see the previous tab, leaving its address
        // in the field (Show Keyboard on New Tab then opened the new tab's field with the old page's URL).
        .onChange(of: ShownTab(tab)) { shown in
            isURLFocused = false
            urlInput = shown.tab.urlString
        }
    }

    private var translateIndicatorButton: some View {
        Button {
            if tab.translatedLanguage != nil {
                tab.toggleOriginalTranslation()
            } else {
                tab.translateToPreferredLanguage()
            }
        } label: {
            Image(systemName: "translate")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor((tab.translatedLanguage != nil || tab.detectedForeignLanguage != nil) ? .accentColor : .secondary)
                .frame(width: 28, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.translatedLanguage != nil ? "Toggle Original Translation" : "Translate Page")
    }

    /// Classic Top Bar + Horizontal Tab Strip for unfolded iPhone Duo.
    private var duoTopBarView: some View {
        VStack(spacing: 6) {
            if isCollapsed {
                Button(action: onExpand) {
                    Text(displayHost)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color(.secondarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 8) {
                    if isURLFocused {
                        addressRow
                    } else {
                        Button { tab.goBack() } label: {
                            Image(systemName: "chevron.backward")
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 36, height: 36)
                                .background(Color(.tertiarySystemFill), in: Circle())
                        }
                        .disabled(!tab.canGoBack)

                        Button(action: onOpenBookmarks) {
                            Image(systemName: "book")
                                .font(.system(size: 16, weight: .medium))
                                .frame(width: 36, height: 36)
                                .background(Color(.tertiarySystemFill), in: Circle())
                        }
                        .contextMenu {
                            Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                            Button(action: onOpenReadingList) { Label("Reading List", systemImage: "eyeglasses") }
                            Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                            Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
                        }

                        addressRow

                        HStack(spacing: 2) {
                            Button(action: onNewTab) {
                                Image(systemName: "plus")
                                    .font(.system(size: 16, weight: .medium))
                                    .frame(width: 34, height: 36)
                            }
                            .contextMenu {
                                Button(action: onNewTab) { Label("New Tab", systemImage: "plus.square") }
                                Button(action: onNewPrivateTab) { Label("New Private Tab", systemImage: "hand.raised") }
                            }
                            Divider().frame(height: 16)
                            Button(action: onOpenTabSwitcher) {
                                ZStack {
                                    Image(systemName: "square")
                                        .font(.system(size: 17, weight: .medium))
                                    if tabCount > 0 {
                                        Text("\(min(tabCount, 99))")
                                            .font(.system(size: 10, weight: .bold, design: .rounded))
                                    }
                                }
                                .frame(width: 36, height: 36)
                            }
                        }
                        .padding(.horizontal, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, max(12, trailingSafeInset + 10))

                if !isURLFocused {
                    duoTabStrip
                        .padding(.horizontal, 12)
                }

                if isURLFocused && !displayedSuggestions.isEmpty {
                    suggestionsList
                }
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .onAppear { urlInput = tab.urlString }
        .onChange(of: tab.urlString) { newValue in
            if !isURLFocused { urlInput = newValue }
        }
        .onChange(of: ShownTab(tab)) { shown in
            isURLFocused = false
            urlInput = shown.tab.urlString
        }
    }

    private var duoTabStrip: some View {
        let stripTabs = tabManager.tabs.filter { $0.isPrivate == tab.isPrivate }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(stripTabs.enumerated()), id: \.element.id) { index, item in
                        let isActive = item.id == tab.id
                        HStack(spacing: 6) {
                            if isActive && stripTabs.count > 1 {
                                Button {
                                    tabManager.closeTab(item)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.secondary)
                                        .frame(width: 18, height: 18)
                                        .background(Color.primary.opacity(0.08), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            Image(systemName: (item.showsFavoritesPage || item.urlString.isEmpty) ? "square.grid.2x2" : (item.isPrivate ? "hand.raised.fill" : "globe"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.secondary)
                            Text(duoTabTitle(for: item))
                                .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                                .foregroundColor(isActive ? .primary : .primary.opacity(0.75))
                                .lineLimit(1)
                                .frame(maxWidth: 160, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background {
                            if isActive {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.14))
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !isActive { tabManager.selectTab(item) }
                        }
                        .id(item.id)

                        if !isActive && index + 1 < stripTabs.count && stripTabs[index + 1].id != tab.id {
                            Divider().frame(height: 14).opacity(0.45)
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
            }
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onAppear { proxy.scrollTo(tab.id, anchor: .center) }
            .onChange(of: tab.id) { newID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    private func duoTabTitle(for item: BrowserTab) -> String {
        if item.showsFavoritesPage || item.urlString.isEmpty { return "Start Page" }
        let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? (URL(string: item.urlString)?.host ?? "Tab") : t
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
                            autocorrect: addressBarAutocorrect,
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
                                    .font(.system(size: showFullURLs ? 15 : 17))
                                    .foregroundColor(tab.urlString.isEmpty ? .secondary : .primary)
                                    .lineLimit(1)
                                    .truncationMode(showFullURLs ? .middle : .tail)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { pillPasteMenu }

                        if part != .duoTopBar && !tab.urlString.isEmpty && !tab.showsFavoritesPage && (tab.translatedLanguage != nil || tab.detectedForeignLanguage != nil) {
                            translateIndicatorButton
                        }

                        Color.clear.frame(width: 30, height: 36)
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
                splitViewButton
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

    /// Open Split View / Exit Split View (Open only while Settings → Customization → Split View is on).
    @ViewBuilder
    private var splitViewButton: some View {
        if let onToggleSplitView, splitViewEnabled || isSplitViewActive {
            Button(action: onToggleSplitView) {
                Label(isSplitViewActive ? "Exit Split View" : "Open Split View",
                      systemImage: splitSideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2")
            }
        }
    }

    /// Translate sub-menu powered by `PageTranslator`, plus Show Original / With AI options.
    private var translateMenu: some View {
        Menu {
            if tab.isTranslatedPage {
                Button(action: { tab.toggleOriginalTranslation() }) {
                    Label(tab.isShowingOriginalTranslation ? "Show Translation" : "Show Original",
                          systemImage: "arrow.uturn.backward")
                }
                Button(action: { tab.showOriginalPage() }) {
                    Label("Close Translation", systemImage: "xmark")
                }
                Divider()
            }
            Button(action: { tab.translateToPreferredLanguage() }) {
                Label("Translate Page", systemImage: "translate")
            }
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
                Label("Target Language", systemImage: "globe")
            }
            Menu {
                ForEach(Self.translateLanguages, id: \.code) { lang in
                    Button(lang.name) { onTranslate(lang.name) }
                }
            } label: {
                Label("With AI", systemImage: "sparkles")
            }
            Divider()
            Button {
                autoTranslatePages.toggle()
            } label: {
                Label(
                    autoTranslatePages ? "Auto-Translate Pages: On" : "Auto-Translate Pages: Off",
                    systemImage: autoTranslatePages ? "checkmark.circle.fill" : "circle"
                )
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
            Button {
                readingList.add(from: tab)
            } label: {
                Label(readingList.contains(tab.urlString) ? "Update in Reading List" : "Add to Reading List",
                      systemImage: "eyeglasses")
            }
            .disabled(!ReadingListManager.canAdd(tab))
            Menu {
                Button {
                    PageCapture.capture(.pdf, from: tab)
                } label: {
                    Label("Full Page as PDF", systemImage: "doc.richtext")
                }
                Button {
                    PageCapture.capture(.png, from: tab)
                } label: {
                    Label("Full Page as Image (PNG)", systemImage: "photo")
                }
            } label: {
                Label("Capture Page", systemImage: "camera.viewfinder")
            }
            .disabled(!PageCapture.canCapture(tab))
            Button {
                TimeMachine.open(for: tab)
            } label: {
                Label("Time Machine", systemImage: "clock.arrow.circlepath")
            }
            .disabled(TimeMachine.archiveURL(for: URL(string: tab.urlString)) == nil || tab.showsFavoritesPage)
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

    /// The toolbar's buttons in the order chosen in Settings → Customize Toolbar (Spark is skipped while AI is off).
    private var toolbarActions: [ToolbarAction] {
        ToolbarConfiguration.decode(toolbarActionsRaw).filter { $0 != .spark || aiEnabled }
    }

    private var toolbarRow: some View {
        HStack(spacing: 0) {
            ForEach(toolbarActions) { action in
                toolbarItem(action)
            }
        }
        .foregroundColor(.accentColor)
        .padding(.horizontal, 8)
    }

    private var toolbarMinHeight: CGFloat { part == .full ? 38 : 44 }

    @ViewBuilder
    private func toolbarItem(_ action: ToolbarAction) -> some View {
        switch action {
        case .back:
            toolbarButton("chevron.left", enabled: tab.canGoBack, label: "Back") { tab.goBack() }
        case .forward:
            toolbarButton("chevron.right", enabled: tab.canGoForward, label: "Forward") { tab.goForward() }
        case .spark:
            Button(action: onToggleAgentDrawer) {
                Image(systemName: "sparkles")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(
                        isAgentActive
                            ? AnyShapeStyle(Color.accentColor)
                            : AnyShapeStyle(LinearGradient(colors: [.cyan, .blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                    )
                    .frame(maxWidth: .infinity, minHeight: toolbarMinHeight)
            }
            .accessibilityLabel("Spark AI")
        case .bookmarks:
            Button(action: onOpenBookmarks) {
                Image(systemName: "book")
                    .font(.system(size: 21, weight: .regular))
                    .frame(maxWidth: .infinity, minHeight: toolbarMinHeight)
            }
            .contextMenu {
                Button {
                    bookmarksManager.toggleBookmark(title: tab.title, urlString: tab.urlString)
                } label: {
                    let saved = bookmarksManager.isBookmarked(tab.urlString)
                    Label(saved ? "Remove Bookmark" : "Add Bookmark", systemImage: saved ? "bookmark.slash" : "bookmark")
                }
                if ReadingListManager.canAdd(tab) {
                    Button {
                        readingList.add(from: tab)
                    } label: {
                        Label("Add to Reading List", systemImage: "eyeglasses")
                    }
                }
                Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                Button(action: onOpenReadingList) { Label("Reading List", systemImage: "eyeglasses") }
                Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
            }
            .accessibilityLabel("Bookmarks")
        case .tabs:
            Button(action: onOpenTabSwitcher) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 21, weight: .regular))
                    .frame(maxWidth: .infinity, minHeight: toolbarMinHeight)
            }
            .contextMenu {
                Button(action: onNewTab) { Label("New Tab", systemImage: "plus.square.on.square") }
                Button(action: onNewPrivateTab) { Label("New Private Tab", systemImage: "hand.raised") }
                if let onReopenClosedTab {
                    Button(action: onReopenClosedTab) { Label("Reopen Closed Tab", systemImage: "arrow.uturn.backward") }
                }
                splitViewButton
                Divider()
                Button(role: .destructive, action: onCloseTab) { Label("Close This Tab", systemImage: "xmark") }
            }
            .accessibilityLabel("Tabs (\(tabCount))")
        case .share:
            toolbarButton("square.and.arrow.up", enabled: !tab.urlString.isEmpty, label: "Share", action: onSharePage)
        case .newTab:
            toolbarButton("plus.square", enabled: true, label: "New Tab", action: onNewTab)
        case .reload:
            toolbarButton(tab.isLoading ? "xmark" : "arrow.clockwise", enabled: !tab.urlString.isEmpty,
                          label: tab.isLoading ? "Stop" : "Reload") { tab.reloadOrStop() }
        case .downloads:
            toolbarButton("arrow.down.circle", enabled: true, label: "Downloads", action: onOpenDownloads)
        case .history:
            toolbarButton("clock", enabled: true, label: "History", action: onOpenHistory)
        case .readingList:
            toolbarButton("eyeglasses", enabled: true, label: "Reading List", action: onOpenReadingList)
        case .findInPage:
            toolbarButton("doc.text.magnifyingglass", enabled: !tab.urlString.isEmpty, label: "Find on Page",
                          action: onOpenFindInPage)
        }
    }

    private func toolbarButton(_ icon: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: toolbarMinHeight)
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - Autocomplete

    private var suggestionsList: some View {
        VStack(spacing: 0) {
            ForEach(displayedSuggestions) { item in
                Button {
                    selectSuggestion(item)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: icon(for: item))
                            .font(.system(size: 15))
                            .foregroundColor(item.kind == .topHit ? .accentColor : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.system(size: 16, weight: item.kind == .topHit ? .semibold : .regular))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            if let subtitle = subtitle(for: item) {
                                Text(subtitle)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if item.kind == .searchSuggestion {
                            // Puts the suggestion into the field to keep typing, like the system keyboard's arrow.
                            Button {
                                urlInput = item.title + " "
                            } label: {
                                Image(systemName: "arrow.up.left")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.secondary)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Edit \(item.title)")
                        }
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

    private func selectSuggestion(_ item: AddressSuggestion) {
        switch item.kind {
        case .openTab(let id):
            isURLFocused = false
            urlInput = tab.urlString
            onSwitchToTab(id)
        case .searchSuggestion:
            go(to: item.title)
        default:
            urlInput = item.url
            tab.navigate(to: item.url)
            isURLFocused = false
        }
    }

    private func icon(for item: AddressSuggestion) -> String {
        switch item.kind {
        case .topHit: return "arrow.up.right.circle.fill"
        case .bookmark: return "book.fill"
        case .history: return "clock"
        case .openTab: return "square.on.square"
        case .searchSuggestion: return "magnifyingglass"
        }
    }

    private func subtitle(for item: AddressSuggestion) -> String? {
        switch item.kind {
        case .topHit: return "Top Hit — \(item.url)"
        case .openTab: return "Switch to Tab — \(AddressDisplay.text(for: item.url))"
        case .searchSuggestion: return nil
        default: return item.url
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

/// One address-bar autocomplete row.
struct AddressSuggestion: Equatable, Identifiable {
    enum Kind: Equatable {
        case topHit, bookmark, history, openTab(UUID), searchSuggestion
    }

    let title: String
    let url: String
    var kind: Kind = .history

    var id: String {
        switch kind {
        case .openTab(let tabID): return "tab:" + tabID.uuidString
        case .searchSuggestion: return "search:" + title
        default: return "url:" + url
        }
    }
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
    /// Settings → Browsing & Performance → Address Bar Autocorrect (off by default: addresses aren't words).
    var autocorrect: Bool = false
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
        tf.autocorrectionType = autocorrect ? .yes : .no
        tf.spellCheckingType = autocorrect ? .yes : .no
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
        let correction: UITextAutocorrectionType = autocorrect ? .yes : .no
        if tf.autocorrectionType != correction {
            tf.autocorrectionType = correction
            tf.spellCheckingType = autocorrect ? .yes : .no
        }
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

/// Identifies the tab an address bar shows, carrying the tab itself so `onChange` actions can read the new one.
private struct ShownTab: Equatable {
    let tab: BrowserTab
    init(_ tab: BrowserTab) { self.tab = tab }
    static func == (lhs: ShownTab, rhs: ShownTab) -> Bool { lhs.tab.id == rhs.tab.id }
}
