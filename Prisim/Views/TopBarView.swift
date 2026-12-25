import SwiftUI
import UIKit

/// Which part of the Safari-style chrome to render.
enum SafariBarPart {
    case full          // address pill + toolbar (bottom layout)
    case addressOnly   // address pill only (top layout)
    case toolbarOnly   // toolbar only (top layout, bottom of screen)
    case duoTopBar     // iPhone Duo unfolded: top toolbar + horizontal tab strip
}

/// Safari-style browser chrome: rounded address pill (page menu, centered domain, Spark, reload) and, in the
/// bottom layout, Safari iOS 26's floating Back and Tabs circles; the top layout keeps the 5-button toolbar.
struct TopBarView: View {
    @ObservedObject var tab: BrowserTab
    /// For the Tabs button's long-press menu (spaces, Tab Groups, close / move / new tab).
    let tabManager: BrowserTabManager
    /// Non-observed: autocomplete reads them, and the menu subviews observe them themselves, so bookmark / history
    /// changes no longer re-render the whole bar.
    let bookmarksManager: BookmarksManager
    let historyManager: HistoryManager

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
    var onNewDisappearingTab: () -> Void = {}
    var onCloseTab: () -> Void = {}
    /// Opens the WebExtensions manager (Page Tools → Tools & Extensions menu).
    var onOpenExtensions: () -> Void = {}
    var onOpenTaskManager: () -> Void = {}
    /// Bottom glass bar only: Hide Toolbar on Scroll shrank it to Safari's compact domain pill.
    var isCollapsed: Bool = false
    /// Unfolded iPhone Duo: right-side status column safe area so trailing controls clear the clock/Wi-Fi.
    var trailingSafeInset: CGFloat = 0
    /// Bottom glass bar only: tap on the compact pill brings the full bar back.
    var onExpand: () -> Void = {}
    /// Bottom glass bar only: live horizontal drag on the address capsule (translation in points).
    var onTabSwipeChanged: (CGFloat) -> Void = { _ in }
    /// Bottom glass bar only: the drag ended (translation, predicted end translation).
    var onTabSwipeEnded: (CGFloat, CGFloat) -> Void = { _, _ in }
    /// Bottom glass bar only: the live tab-switch swipe the capsule follows (observed by the capsule's offset alone).
    var tabSwipeState: TabSwipeState? = nil
    /// Site & Security → Hide Distracting Items.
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
    @AppStorage(AIPrivacyGate.disableAIInPrivateTabsKey) private var disableAIInPrivateTabs = true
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

    /// Offers Paste in the pill's long-press menu without asking the pasteboard service on every redraw.
    @ObservedObject private var pasteboardStatus = PasteboardTextStatus.shared
    @State private var urlInput: String = ""
    /// "Forget This Site" (page menu) waiting for confirmation.
    @State private var showForgetSiteConfirmation = false
    /// Tabs menu → Close All N Tabs, waiting for confirmation.
    @State private var showCloseAllTabsConfirmation = false
    /// Tabs menu → Move to Tab Group → New Tab Group: asking for the name.
    @State private var showNewTabGroupAlert = false
    /// Axis of the current drag on the address capsule (decided on its first movement).
    @State private var capsuleDragIsHorizontal: Bool?
    /// True while a drag on the address capsule is in progress (resets itself if the system cancels the gesture).
    /// The capsule's inner buttons stop hit-testing while it's set, so a tab swipe never opens the keyboard,
    /// the page menu or Spark.
    /// Only set once the finger has really travelled (`capsuleDragSlop`), so a slightly sloppy tap on a capsule
    /// button is never eaten now that the drag itself starts at 6 pt.
    @GestureState private var isCapsuleDragging = false
    /// True for any capsule drag, however short; its reset (end *or* system cancel) cleans up lift / tab swipe.
    @GestureState private var isCapsuleGestureActive = false
    /// Taps that land right after a capsule drag (the finger lifting inside a button that slid under it) are ignored.
    @State private var suppressCapsuleTapsUntil = Date.distantPast
    /// Live pull-up feedback: the capsule rises with the finger until the tab overview opens.
    @State private var capsuleLift: CGFloat = 0
    /// Latched once the pull-up opened the tab overview, so it fires only once per drag.
    @State private var didOpenSwitcherThisDrag = false
    private static let capsuleDragSlop: CGFloat = 10
    private static let pullUpOpenDistance: CGFloat = 28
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
    /// Morphs the floating glass pieces (back / address / more ↔ compact pill ↔ editing field) on iOS 26.
    @Namespace private var glassNamespace

    /// The host (or, with Show Full URLs, the whole address), with safe Unicode domains decoded when enabled.
    private var displayHost: String {
        AddressDisplay.text(for: tab.urlString, fullURL: showFullURLs, unicode: showUnicodeDomains)
    }

    private var isSecure: Bool {
        tab.urlString.lowercased().hasPrefix("https://")
    }

    /// Bookmark / history matches for the text being typed. Cached in `@State` and recomputed only when the query or
    /// focus changes (`refreshSuggestions`): the body used to rescan every bookmark and history entry 3–4 times per
    /// render (layout checks, the list itself and the animation value), on every keystroke.
    @State private var autocompleteSuggestions: [AddressSuggestion] = []
    /// Live search suggestions for the current input (Search Suggestions switch); fetched debounced in `suggestionTask`.
    @State private var remoteSuggestions: [AddressSuggestion] = []
    @State private var suggestionTask: Task<Void, Never>?

    /// Local rows, then search suggestions, capped so the list never covers the whole page.
    private var displayedSuggestions: [AddressSuggestion] {
        guard !remoteSuggestions.isEmpty else { return Array(autocompleteSuggestions.prefix(8)) }
        let remoteAllowance = max(0, 8 - autocompleteSuggestions.count)
        return Array((autocompleteSuggestions + remoteSuggestions.prefix(remoteAllowance)).prefix(8))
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
            } else if part == .full && isBottomBar {
                glassBottomBar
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
        .confirmationDialog(
            closeAllTitle,
            isPresented: $showCloseAllTabsConfirmation,
            titleVisibility: .visible
        ) {
            Button(closeAllTitle, role: .destructive) {
                tabManager.closeAll(in: tab.space)
            }
            Button("Cancel", role: .cancel) {}
        }
        .newTabGroupAlert(isPresented: $showNewTabGroupAlert) { name in
            tabManager.createTabGroup(named: name, moving: tab.isPrivate ? [] : [tab])
        }
    }

    private var closeAllTitle: String {
        let n = tabManager.tabs(in: tab.space).count
        return n == 1 ? "Close 1 Tab" : "Close All \(n) Tabs"
    }

    /// Safari's long-press menu on the Tabs button (shared by both layouts).
    private var tabsMenuContent: some View {
        TabsButtonMenuContent(
            tabManager: tabManager,
            onRequestCloseAll: { showCloseAllTabsConfirmation = true },
            onRequestNewGroup: { _ in showNewTabGroupAlert = true },
            isSplitViewActive: isSplitViewActive,
            splitSideBySide: splitSideBySide,
            onToggleSplitView: onToggleSplitView
        )
    }

    /// Top-layout chrome (Settings → Address Bar: Top): address pill above the page, toolbar at the bottom.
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
        .animation(.easeInOut(duration: 0.2), value: isURLFocused)
        // Like Safari, Private Browsing tints the chrome dark regardless of the system appearance.
        .environment(\.colorScheme, tab.isPrivate ? .dark : effectiveColorScheme)
    }

    // MARK: - iOS 26 Safari floating glass bar (bottom layout)

    private static let glassHeight: CGFloat = 48
    private static let morph = Animation.spring(response: 0.42, dampingFraction: 0.82)

    /// Safari (iOS 26) "Compact" tab bar: a circular glass Back button, the floating glass address capsule
    /// (page menu · domain · Spark AI in place of dictation · reload) and a circular glass Tabs button.
    /// Scrolling down morphs it into the small centred domain pill; editing turns it into a search field riding
    /// the keyboard.
    private var glassBottomBar: some View {
        VStack(spacing: 10) {
            if isURLFocused && !displayedSuggestions.isEmpty {
                suggestionsList
                    .padding(.vertical, 6)
                    .liquidGlass(.rounded(24), interactive: false)
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            GlassContainer(spacing: 10) {
                if isURLFocused {
                    HStack(spacing: 10) {
                        editingCapsule
                            .liquidGlassID("address", in: glassNamespace)
                        glassCircleButton("xmark", label: "Cancel") {
                            urlInput = tab.urlString
                            isURLFocused = false
                        }
                        .liquidGlassID("trailing", in: glassNamespace)
                    }
                    .frame(maxWidth: .infinity)
                } else if isCollapsed {
                    HStack(spacing: 10) {
                        compactDomainPill
                            .liquidGlassID("address", in: glassNamespace)
                    }
                    .frame(maxWidth: .infinity)
                } else if hasCustomToolbar {
                    VStack(spacing: 8) {
                        addressCapsule
                            .liquidGlassID("address", in: glassNamespace)
                        glassToolbarRow
                            .liquidGlassID("toolbar", in: glassNamespace)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 10) {
                        backCircle
                            .liquidGlassID("leading", in: glassNamespace)
                        if tab.canGoForward {
                            forwardCircle
                                .liquidGlassID("forward", in: glassNamespace)
                                .transition(.scale.combined(with: .opacity))
                        }
                        addressCapsule
                            .liquidGlassID("address", in: glassNamespace)
                        tabsCircle
                            .liquidGlassID("trailing", in: glassNamespace)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 14)
        }
        .animation(Self.morph, value: isCollapsed)
        .animation(Self.morph, value: isURLFocused)
        .animation(Self.morph, value: hasCustomToolbar)
        .animation(Self.morph, value: tab.canGoForward)
        .animation(.easeInOut(duration: 0.2), value: displayedSuggestions)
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
        // Like Safari, Private Browsing darkens the glass regardless of the system appearance.
        .environment(\.colorScheme, tab.isPrivate ? .dark : effectiveColorScheme)
    }

    /// A 48pt circular glass control (Back, Cancel).
    private func glassCircleButton(_ icon: String, label: String, enabled: Bool = true,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(enabled ? .primary : .secondary.opacity(0.6))
                .frame(width: Self.glassHeight, height: Self.glassHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .liquidGlass(.circle)
        .accessibilityLabel(label)
    }

    /// `glassCircleButton` with a press-and-hold menu. A `Menu` with a primary action, not `.contextMenu`: on top of
    /// interactive glass, the glass takes the long press and the context menu never opens.
    private func glassCircleMenu<Items: View>(_ icon: String, label: String, enabled: Bool = true, hint: String,
                                              @ViewBuilder items: () -> Items,
                                              action: @escaping () -> Void) -> some View {
        Menu(content: items) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(enabled ? .primary : .secondary.opacity(0.6))
                .frame(width: Self.glassHeight, height: Self.glassHeight)
                .contentShape(Circle())
        } primaryAction: {
            action()
        }
        .compatFixedMenuOrder()
        .disabled(!enabled)
        .liquidGlass(.circle)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    private static let historyMenuHint = "Press and hold for tab history"

    private var backCircle: some View {
        glassCircleMenu("chevron.backward", label: "Back", enabled: tab.canGoBackOrToOpener,
                        hint: Self.historyMenuHint) {
            backHistoryMenu
        } action: {
            Haptics.light(); tab.goBack()
        }
    }

    private var forwardCircle: some View {
        glassCircleMenu("chevron.forward", label: "Forward", enabled: tab.canGoForward,
                        hint: Self.historyMenuHint) {
            forwardHistoryMenu
        } action: {
            Haptics.light(); tab.goForward()
        }
    }

    /// Long-press on Back: recent pages in this tab, like Safari. A tab opened from another one has nothing behind
    /// its first page, so it offers the tab it came from instead of an empty menu.
    @ViewBuilder
    private var backHistoryMenu: some View {
        if let list = tab.liveWebView?.backForwardList, !list.backList.isEmpty {
            ForEach(Array(list.backList.reversed().prefix(12).enumerated()), id: \.offset) { _, item in
                Button {
                    tab.liveWebView?.go(to: item)
                } label: {
                    Text(item.title?.isEmpty == false ? item.title! : (item.url.host ?? item.url.absoluteString))
                }
            }
        } else if tab.openerTab != nil {
            Button {
                tab.goBack()
            } label: {
                Label("Return to Previous Tab", systemImage: "arrow.uturn.backward")
            }
        }
    }

    /// Long-press on Forward: pages ahead in this tab.
    @ViewBuilder
    private var forwardHistoryMenu: some View {
        if let list = tab.liveWebView?.backForwardList {
            ForEach(Array(list.forwardList.prefix(12).enumerated()), id: \.offset) { _, item in
                Button {
                    tab.liveWebView?.go(to: item)
                } label: {
                    Text(item.title?.isEmpty == false ? item.title! : (item.url.host ?? item.url.absoluteString))
                }
            }
        }
    }

    /// Safari's floating address capsule: page menu, centred domain (tap to edit), Spark AI, reload / stop.
    private var addressCapsule: some View {
        HStack(spacing: 2) {
            pageMenu
                .padding(.leading, 6)
                .allowsHitTesting(!isCapsuleDragging)

            Button {
                capsuleTap {
                    urlInput = tab.urlString
                    isURLFocused = true
                }
            } label: {
                HStack(spacing: 5) {
                    if tab.isDisappearing {
                        HStack(spacing: 3) {
                            Image(systemName: "hourglass")
                                .font(.system(size: 10, weight: .bold))
                            Text("Temp")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange))
                    } else if tab.isPrivate {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 12, weight: .semibold))
                    } else if isSecure {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    Text(displayHost)
                        .font(.system(size: 16, weight: tab.urlString.isEmpty ? .regular : .medium))
                        .foregroundColor(tab.urlString.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .truncationMode(tab.urlString.isEmpty ? .tail : .middle)
                }
                .frame(maxWidth: .infinity)
                .frame(height: Self.glassHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { pillPasteMenu }
            .allowsHitTesting(!isCapsuleDragging)
            .accessibilityLabel(tab.urlString.isEmpty ? "Search or enter website name" : "Address, \(displayHost)")

            if part != .duoTopBar && !tab.urlString.isEmpty && !tab.showsFavoritesPage && !isAITranslationBlocked && (tab.translatedLanguage != nil || tab.detectedForeignLanguage != nil) {
                translateIndicatorButton
                    .allowsHitTesting(!isCapsuleDragging)
            }

            if aiEnabled && (part == .duoTopBar || !(hasCustomToolbar && toolbarActions.contains(.spark))) {
                sparkleButton
                    .allowsHitTesting(!isCapsuleDragging)
            }

            if !tab.urlString.isEmpty && (part == .duoTopBar || (!hasCustomToolbar && toolbarActions.contains(.reload))) {
                Button { capsuleTap { Haptics.light(); tab.reloadOrStop() } } label: {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 34, height: Self.glassHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!isCapsuleDragging)
                .accessibilityLabel(tab.isLoading ? "Stop" : "Reload")
            }
        }
        .padding(.trailing, 6)
        .frame(height: Self.glassHeight)
        // The capsule itself stays hit-testable while its buttons are switched off mid-drag, so the drag continues.
        .contentShape(Capsule())
        // Always present: the bar fades itself in and out (see `AddressProgressBar`). Laid along the capsule's
        // bottom edge and clipped to the capsule, so its ends follow the rounded corners.
        .overlay {
            AddressProgressBar(progressState: tab.progressState)
                .padding(.horizontal, 6)
                .padding(.bottom, 1)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .clipShape(Capsule())
        }
        .liquidGlass(.capsule)
        .overlay {
            if tab.isDisappearing {
                Capsule()
                    .strokeBorder(Color.orange.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .allowsHitTesting(false)
            }
        }
        // Safari gestures on the address bar: drag sideways to slide between tabs (live, rubber-banded at the ends),
        // swipe up for the tab overview. Global space, since the capsule itself moves with the finger.
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .updating($isCapsuleGestureActive) { _, active, _ in active = true }
                .updating($isCapsuleDragging) { value, dragging, _ in
                    dragging = dragging || max(abs(value.translation.width), abs(value.translation.height)) >= Self.capsuleDragSlop
                }
                .onChanged { value in
                    let dx = value.translation.width, dy = value.translation.height
                    // Decide the axis after a few points so a 6 pt wobble doesn't lock the wrong direction.
                    if capsuleDragIsHorizontal == nil, max(abs(dx), abs(dy)) >= 8 {
                        capsuleDragIsHorizontal = abs(dx) > abs(dy) * 1.2
                        // Axis is latched once per drag: warm the Taptic Engine so the commit haptic has no lag.
                        Haptics.prepareImpact()
                        if capsuleDragIsHorizontal == true, capsuleLift != 0 { capsuleLift = 0 }
                    }
                    if capsuleDragIsHorizontal == true {
                        onTabSwipeChanged(dx)
                        return
                    }
                    guard !didOpenSwitcherThisDrag else { return }
                    // Pull up: open the tab overview the moment the threshold is crossed, not on finger lift.
                    if dy < -Self.pullUpOpenDistance, abs(dy) > abs(dx) * 1.25 {
                        didOpenSwitcherThisDrag = true
                        // Fires once per drag (latched by `didOpenSwitcherThisDrag`), as the threshold is crossed.
                        Haptics.medium()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { capsuleLift = 0 }
                        onOpenTabSwitcher()
                        return
                    }
                    // Live lift: the capsule follows the finger up (half speed), never down.
                    let lift = (dy < 0 && abs(dy) > abs(dx)) ? max(dy * 0.5, -Self.pullUpOpenDistance * 0.5) : 0
                    if abs(lift - capsuleLift) >= 0.5 { capsuleLift = lift }
                }
                .onEnded { value in
                    let dx = value.translation.width, dy = value.translation.height
                    // Only a real drag holds off taps, and only briefly.
                    if max(abs(dx), abs(dy)) >= Self.capsuleDragSlop {
                        suppressCapsuleTapsUntil = Date().addingTimeInterval(0.15)
                    }
                    let horizontal = capsuleDragIsHorizontal
                    let alreadyOpened = didOpenSwitcherThisDrag
                    capsuleDragIsHorizontal = nil
                    didOpenSwitcherThisDrag = false
                    if capsuleLift != 0 {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { capsuleLift = 0 }
                    }
                    if horizontal == true {
                        onTabSwipeEnded(dx, value.predictedEndTranslation.width)
                    } else if !alreadyOpened {
                        // A quick flick can lift off before `onChanged` sees the threshold.
                        let pulled = dy < -Self.pullUpOpenDistance && abs(dy) > abs(dx) * 1.25
                        let flicked = value.predictedEndTranslation.height < -140 && dy < -12 && abs(dy) > abs(dx) * 1.25
                        if pulled || flicked {
                            Haptics.medium()
                            onOpenTabSwitcher()
                        }
                    }
                }
        )
        .onChange(of: isCapsuleDragging) { dragging in
            if dragging {
                // Lifting the finger can land a tap in whichever button slid under it.
                suppressCapsuleTapsUntil = .distantFuture
                return
            }
            suppressCapsuleTapsUntil = Date().addingTimeInterval(0.15)
        }
        .onChange(of: isCapsuleGestureActive) { active in
            guard !active else { return }
            // The system cancelled the drag (no `onEnded`): snap the capsule and page back.
            DispatchQueue.main.async {
                didOpenSwitcherThisDrag = false
                if capsuleLift != 0 {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { capsuleLift = 0 }
                }
                if capsuleDragIsHorizontal != nil {
                    let wasHorizontal = capsuleDragIsHorizontal == true
                    capsuleDragIsHorizontal = nil
                    if wasHorizontal { onTabSwipeEnded(0, 0) }
                }
            }
        }
        // Pull-up feedback: rises with the finger and swells a touch.
        .offset(y: capsuleLift)
        .scaleEffect(1 + min(abs(capsuleLift), 14) * 0.0025)
    }

    /// Runs a capsule button's action only for a clean tap, never at the end of a swipe across the capsule.
    private func capsuleTap(_ action: () -> Void) {
        guard !isCapsuleDragging, Date() >= suppressCapsuleTapsUntil else { return }
        action()
    }

    /// Spark AI in the spot Safari keeps for dictation.
    private var sparkleButton: some View {
        Button { capsuleTap(onToggleAgentDrawer) } label: {
            Image(systemName: "sparkles")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(
                    isAgentActive
                        ? AnyShapeStyle(Color.accentColor)
                        : AnyShapeStyle(LinearGradient(colors: [.cyan, .blue, .purple],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .symbolRenderingMode(.hierarchical)
                .frame(width: 34, height: Self.glassHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Spark AI")
        .accessibilityIdentifier("SparkleButton")
    }

    /// Translate actions obey "Allow AI in Private Tabs": hidden in Private tabs when AI is disabled there.
    private var isAITranslationBlocked: Bool {
        AIPrivacyGate.blocksAI(isPrivate: tab.isPrivate, aiDisabledInPrivateTabs: disableAIInPrivateTabs)
    }

    /// Subtle translate indicator shown in the address capsule whenever a webpage is loaded.
    private var translateIndicatorButton: some View {
        Button {
            capsuleTap {
                if tab.translatedLanguage != nil {
                    tab.toggleOriginalTranslation()
                } else {
                    tab.translateToPreferredLanguage()
                }
            }
        } label: {
            Image(systemName: "translate")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor((tab.translatedLanguage != nil || tab.detectedForeignLanguage != nil) ? .accentColor : .secondary)
                .frame(width: 28, height: Self.glassHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.translatedLanguage != nil ? "Toggle Original Translation" : "Translate Page")
    }

    /// Safari-style Top Bar + Horizontal Tab Strip for unfolded iPhone Duo.
    private var duoTopBarView: some View {
        VStack(spacing: 8) {
            if isCollapsed {
                HStack {
                    compactDomainPill
                        .liquidGlassID("address", in: glassNamespace)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
            } else {
                GlassContainer(spacing: 10) {
                    if isURLFocused {
                        HStack(spacing: 10) {
                            editingCapsule
                                .liquidGlassID("address", in: glassNamespace)
                            glassCircleButton("xmark", label: "Cancel") {
                                urlInput = tab.urlString
                                isURLFocused = false
                            }
                            .liquidGlassID("trailing", in: glassNamespace)
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        HStack(spacing: 10) {
                            backCircle
                            if tab.canGoForward {
                                forwardCircle
                                    .transition(.scale.combined(with: .opacity))
                            }
                            glassCircleMenu("book", label: "Bookmarks", hint: "Press and hold for library options") {
                                Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                                Button(action: onOpenReadingList) { Label("Reading List", systemImage: "eyeglasses") }
                                Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                                Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
                            } action: {
                                onOpenBookmarks()
                            }

                            addressCapsule
                                .liquidGlassID("address", in: glassNamespace)

                            HStack(spacing: 2) {
                                Menu {
                                    Button(action: onNewTab) { Label("New Tab", systemImage: "plus.square") }
                                    Button(action: onNewPrivateTab) { Label("New Private Tab", systemImage: "hand.raised") }
                                    Button(action: onNewDisappearingTab) { Label("New Disappearing Tab", systemImage: "hourglass") }
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 17, weight: .medium))
                                        .foregroundColor(.primary)
                                        .frame(width: 38, height: Self.glassHeight)
                                        .contentShape(Rectangle())
                                } primaryAction: {
                                    onNewTab()
                                }
                                .compatFixedMenuOrder()
                                .accessibilityLabel("New Tab")
                                .accessibilityHint("Press and hold for new tab options")

                                Divider().frame(height: 18).opacity(0.4)

                                Menu {
                                    tabsMenuContent
                                } label: {
                                    ZStack {
                                        Image(systemName: "square")
                                            .font(.system(size: 18, weight: .medium))
                                        if tabCount > 0 {
                                            Text("\(min(tabCount, 99))")
                                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                        }
                                    }
                                    .foregroundColor(.primary)
                                    .frame(width: 40, height: Self.glassHeight)
                                    .contentShape(Rectangle())
                                } primaryAction: {
                                    onOpenTabSwitcher()
                                }
                                .compatFixedMenuOrder()
                                .accessibilityLabel("Tabs")
                                .accessibilityHint("Press and hold for tab options")
                            }
                            .padding(.horizontal, 4)
                            .liquidGlass(.capsule)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, max(14, trailingSafeInset + 10))

                if !isURLFocused {
                    duoTabStrip
                        .padding(.horizontal, 14)
                }

                if isURLFocused && !displayedSuggestions.isEmpty {
                    suggestionsList
                        .padding(.vertical, 6)
                        .liquidGlass(.rounded(24), interactive: false)
                        .padding(.horizontal, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 6)
        .animation(Self.morph, value: isCollapsed)
        .animation(Self.morph, value: isURLFocused)
        .animation(.easeInOut(duration: 0.2), value: displayedSuggestions)
        .onAppear { urlInput = tab.urlString }
        .onChange(of: tab.urlString) { newValue in
            if !isURLFocused { urlInput = newValue }
        }
        .onChange(of: ShownTab(tab)) { shown in
            isURLFocused = false
            urlInput = shown.tab.urlString
        }
        .environment(\.colorScheme, tab.isPrivate ? .dark : effectiveColorScheme)
    }

    private var duoTabStrip: some View {
        let stripTabs = tabManager.tabs(in: tab.space)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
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
                                .accessibilityLabel("Close Tab")
                            }
                            SiteIconView(urlString: item.urlString, title: item.title, size: 14,
                                         isPrivate: item.isPrivate, isDisappearing: item.isDisappearing)
                            Text(duoTabTitle(for: item))
                                .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                                .foregroundColor(isActive ? .primary : .primary.opacity(0.75))
                                .lineLimit(1)
                                .frame(maxWidth: 160, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background {
                            if isActive {
                                Capsule().fill(Color.primary.opacity(0.14))
                            }
                        }
                        .contentShape(Capsule())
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
            .frame(height: 38)
            .onAppear { proxy.scrollTo(tab.id, anchor: .center) }
            .onChange(of: tab.id) { newID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
        .liquidGlass(.capsule, interactive: false)
    }

    private func duoTabTitle(for item: BrowserTab) -> String {
        if item.showsFavoritesPage || item.urlString.isEmpty { return "Start Page" }
        let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? (URL(string: item.urlString)?.host ?? "Tab") : t
    }

    /// The minimised bar: a small centred glass pill with the site's name. Tapping it expands the bar again.
    private var compactDomainPill: some View {
        Button(action: onExpand) {
            HStack(spacing: 5) {
                if tab.isDisappearing {
                    Image(systemName: "hourglass").foregroundColor(.orange)
                        .font(.system(size: 10, weight: .semibold))
                } else if tab.isPrivate {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else if isSecure {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                Text(displayHost)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .frame(height: 34)
            .frame(maxWidth: 220)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .overlay {
            AddressProgressBar(progressState: tab.progressState)
                .padding(.horizontal, 4)
                .padding(.bottom, 0.5)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .clipShape(Capsule())
        }
        .liquidGlass(.capsule)
        .overlay {
            if tab.isDisappearing {
                Capsule()
                    .strokeBorder(Color.orange.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("Show Toolbar, \(displayHost)")
    }

    /// Editing: a wide glass search capsule above the keyboard.
    private var editingCapsule: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.secondary)
            AddressTextField(
                text: $urlInput,
                isEditing: $isURLFocused,
                placeholder: "Search or enter website name",
                autocorrect: addressBarAutocorrect,
                onSubmit: { go(to: $0) }
            )
            if aiEnabled {
                Button {
                    isURLFocused = false
                    onToggleAgentDrawer()
                } label: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [.cyan, .blue, .purple],
                                                        startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 30, height: Self.glassHeight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Spark AI")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: Self.glassHeight)
        .liquidGlass(.capsule)
    }

    /// Safari's circular glass Tabs button: a tap opens the tab overview; press and hold for the Tabs menu
    /// (Private / N Tabs / Tab Groups, Close All, Close This Tab, Move to Tab Group, New Private Tab, New Tab).
    private var tabsCircle: some View {
        Menu {
            tabsMenuContent
        } label: {
            Image(systemName: "square.on.square")
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: Self.glassHeight, height: Self.glassHeight)
                .contentShape(Circle())
        } primaryAction: {
            onOpenTabSwitcher()
        }
        .compatFixedMenuOrder()
        .liquidGlass(.circle)
        .accessibilityLabel("Tabs, \(tabCount) \(tabCount == 1 ? "tab" : "tabs")")
        .accessibilityHint("Press and hold for tab options")
        .accessibilityIdentifier("TabsButton")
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
                                if tab.isDisappearing {
                                    Image(systemName: "hourglass").foregroundColor(.orange)
                                        .font(.system(size: 12, weight: .semibold))
                                } else if tab.isPrivate {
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
        if pasteboardStatus.hasStrings {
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

    // MARK: - Page Menu (ellipsis)

    /// The page menu holds every page, library and settings action: Share / Copy Link / Bookmark as a compact row,
    /// Page Tools (Reading & Display, Tools & Extensions), Site & Security, the library (Bookmarks, History,
    /// Downloads), Task Manager and Settings.
    private var pageMenu: some View {
        Menu {
            Section {
                ControlGroup {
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
                    .disabled(tab.urlString.isEmpty)
                    BookmarkToggleMenuItem(
                        tab: tab, bookmarksManager: bookmarksManager,
                        savedIcon: "bookmark.fill", unsavedIcon: "bookmark"
                    )
                    .disabled(tab.urlString.isEmpty)
                }
            }

            Section {
                pageToolsMenu
                siteSecurityMenu
            }

            Section {
                Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
            }

            Section {
                Button(action: onOpenTaskManager) { Label("Task Manager", systemImage: "cpu") }
                Button(action: onOpenSettings) { Label("Browser Settings", systemImage: "gearshape") }
            }
        } label: {
            Image(systemName: tab.isDesktopMode ? "desktopcomputer" : "ellipsis")
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(tab.isTranslatedPage || tab.isDesktopMode || tab.isHidingDistractions ? .accentColor : .primary)
                .frame(width: isBottomBar ? 36 : 32, height: 36)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) { BlockedCountBadge(count: tab.blockedCount) }
        }
        .compatFixedMenuOrder()
        .accessibilityLabel("Page Menu")
        .accessibilityIdentifier("PageMenuButton")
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
            Text(tab.isPrivate
                 ? "Removes this site's Private-tab cookies, website data and Private site settings. Regular tabs, history and saved settings are not changed. The tab goes to the start page."
                 : "Removes this site's cookies, website data, history and site settings, including its subdomains. The tab goes to the start page.")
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

    /// Page Tools sub-menu, organized into Reading & Display and Tools & Extensions.
    private var pageToolsMenu: some View {
        Menu {
            Section {
                Button(action: onOpenReaderMode) {
                    Label("Show Reader", systemImage: "doc.plaintext")
                }
                if !isAITranslationBlocked {
                    translateMenu
                }
                DarkModeSiteToggle(tab: tab)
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
                Button(action: { tab.toggleDesktopMode() }) {
                    Label(tab.isDesktopMode ? "Request Mobile Website" : "Request Desktop Website",
                          systemImage: tab.isDesktopMode ? "iphone" : "desktopcomputer")
                }
                Button {
                    BrowserChromeState.shared.enterFullscreen()
                } label: {
                    Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                splitViewButton
            } header: {
                Text("Reading & Display")
            }

            Section {
                Button(action: onOpenFindInPage) {
                    Label("Find on Page", systemImage: "doc.text.magnifyingglass")
                }
                // WebExtensions need iOS 18.4 (Userscripts stay available everywhere).
                if #available(iOS 18.4, *) {
                    Button(action: onOpenExtensions) {
                        Label("Extensions", systemImage: "puzzlepiece.extension.fill")
                    }
                }
                Button(action: onOpenUserscripts) {
                    Label("Userscripts (Mods)", systemImage: "puzzlepiece.extension")
                }
                ReadingListMenuItem(tab: tab, showsUpdateLabel: true)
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
                    TimeMachine.open(for: tab)
                } label: {
                    Label("Time Machine", systemImage: "clock.arrow.circlepath")
                }
                .disabled(TimeMachine.archiveURL(for: URL(string: tab.urlString)) == nil || tab.showsFavoritesPage)
            } header: {
                Text("Tools & Extensions")
            }
        } label: {
            Label("Page Tools", systemImage: "wrench.and.screwdriver")
        }
    }

    /// Site & Security sub-menu: Website Settings, Hide Distracting Items, Anti-Anti-Adblock, Forget in History,
    /// and ad & tracker blocking.
    private var siteSecurityMenu: some View {
        Menu {
            Section {
                Button(action: onOpenSiteSettings) {
                    Label("Website Settings", systemImage: "gearshape.2")
                }
                Button(action: onHideDistractingItems) {
                    Label("Hide Distracting Items", systemImage: "eye.slash")
                }
                .disabled(tab.urlString.isEmpty || tab.showsFavoritesPage)
                // Per site (this host only); reloads the tab so the script runs before the site's own code.
                if tab.currentPageHost != nil, tab.siteSettingsManager != nil {
                    Toggle(isOn: Binding(
                        get: { tab.isAntiAdblockEnabledForCurrentSite },
                        set: { tab.setAntiAdblockForCurrentSite($0) }
                    )) {
                        Label("Anti-Anti-Adblock (Experimental)", systemImage: "shield.slash")
                    }
                }
                ForgottenSiteToggle(tab: tab, historyManager: historyManager)
            }

            PageShieldMenuSection(tab: tab, onForgetSite: { showForgetSiteConfirmation = true })
        } label: {
            Label(
                tab.blockedCount > 0 ? "Site & Security (\(tab.blockedCount) blocked)" : "Site & Security",
                systemImage: "hand.raised"
            )
        }
    }

    // MARK: - Toolbar

    /// True when the user customized toolbar buttons in Settings → Customization → Customize Toolbar.
    private var hasCustomToolbar: Bool {
        ToolbarConfiguration.decode(toolbarActionsRaw) != ToolbarConfiguration.defaultActions
    }

    /// The toolbar's buttons in the order chosen in Settings → Customize Toolbar (Spark is skipped while AI is off).
    private var toolbarActions: [ToolbarAction] {
        ToolbarConfiguration.decode(toolbarActionsRaw).filter { $0 != .spark || aiEnabled }
    }

    /// Liquid Glass capsule toolbar shown beneath the bottom address bar when customized.
    private var glassToolbarRow: some View {
        HStack(spacing: 0) {
            ForEach(toolbarActions) { action in
                glassToolbarItem(action)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .frame(height: Self.glassHeight)
        .liquidGlass(.capsule)
    }

    @ViewBuilder
    private func glassToolbarItem(_ action: ToolbarAction) -> some View {
        switch action {
        case .back:
            glassToolbarMenu("chevron.backward", enabled: tab.canGoBackOrToOpener, label: "Back",
                             hint: Self.historyMenuHint) {
                backHistoryMenu
            } action: {
                Haptics.light(); tab.goBack()
            }
        case .forward:
            if tab.canGoForward {
                glassToolbarMenu("chevron.forward", enabled: true, label: "Forward", hint: Self.historyMenuHint) {
                    forwardHistoryMenu
                } action: {
                    Haptics.light(); tab.goForward()
                }
            }
        case .spark:
            Button(action: onToggleAgentDrawer) {
                Image(systemName: "sparkles")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(
                        isAgentActive
                            ? AnyShapeStyle(Color.accentColor)
                            : AnyShapeStyle(LinearGradient(colors: [.cyan, .blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                    )
                    .frame(maxWidth: .infinity, minHeight: Self.glassHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Spark AI")
        case .bookmarks:
            glassToolbarMenu("book", enabled: true, label: "Bookmarks", hint: "Press and hold for library options") {
                BookmarkToggleMenuItem(
                    tab: tab, bookmarksManager: bookmarksManager,
                    savedIcon: "bookmark.slash", unsavedIcon: "bookmark"
                )
                ReadingListMenuItem(tab: tab, onlyWhenAvailable: true)
                Button(action: onOpenBookmarks) { Label("Bookmarks", systemImage: "book") }
                Button(action: onOpenReadingList) { Label("Reading List", systemImage: "eyeglasses") }
                Button(action: onOpenHistory) { Label("History", systemImage: "clock") }
                Button(action: onOpenDownloads) { Label("Downloads", systemImage: "arrow.down.circle") }
            } action: {
                onOpenBookmarks()
            }
        case .tabs:
            Menu {
                tabsMenuContent
            } label: {
                Image(systemName: "square.on.square")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, minHeight: Self.glassHeight)
                    .contentShape(Rectangle())
            } primaryAction: {
                onOpenTabSwitcher()
            }
            .compatFixedMenuOrder()
            .accessibilityLabel("Tabs (\(tabCount))")
        case .share:
            glassToolbarButton("square.and.arrow.up", enabled: !tab.urlString.isEmpty, label: "Share", action: onSharePage)
        case .newTab:
            glassToolbarButton("plus.square", enabled: true, label: "New Tab", action: onNewTab)
        case .reload:
            glassToolbarButton(tab.isLoading ? "xmark" : "arrow.clockwise", enabled: !tab.urlString.isEmpty,
                               label: tab.isLoading ? "Stop" : "Reload") { Haptics.light(); tab.reloadOrStop() }
        case .downloads:
            glassToolbarButton("arrow.down.circle", enabled: true, label: "Downloads", action: onOpenDownloads)
        case .history:
            glassToolbarButton("clock", enabled: true, label: "History", action: onOpenHistory)
        case .readingList:
            glassToolbarButton("eyeglasses", enabled: true, label: "Reading List", action: onOpenReadingList)
        case .findInPage:
            glassToolbarButton("doc.text.magnifyingglass", enabled: !tab.urlString.isEmpty, label: "Find on Page",
                               action: onOpenFindInPage)
        }
    }

    private func glassToolbarButton(_ icon: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(enabled ? .primary : .secondary.opacity(0.6))
                .frame(maxWidth: .infinity, minHeight: Self.glassHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    /// `glassToolbarButton` with a press-and-hold menu (see `glassCircleMenu` for why it isn't a `.contextMenu`).
    private func glassToolbarMenu<Items: View>(_ icon: String, enabled: Bool, label: String, hint: String,
                                               @ViewBuilder items: () -> Items,
                                               action: @escaping () -> Void) -> some View {
        Menu(content: items) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(enabled ? .primary : .secondary.opacity(0.6))
                .frame(maxWidth: .infinity, minHeight: Self.glassHeight)
                .contentShape(Rectangle())
        } primaryAction: {
            action()
        }
        .compatFixedMenuOrder()
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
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
            toolbarHistoryMenu("chevron.left", enabled: tab.canGoBackOrToOpener, label: "Back") {
                backHistoryMenu
            } action: {
                Haptics.light(); tab.goBack()
            }
        case .forward:
            if tab.canGoForward {
                toolbarHistoryMenu("chevron.right", enabled: true, label: "Forward") {
                    forwardHistoryMenu
                } action: {
                    Haptics.light(); tab.goForward()
                }
            }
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
                BookmarkToggleMenuItem(
                    tab: tab, bookmarksManager: bookmarksManager,
                    savedIcon: "bookmark.slash", unsavedIcon: "bookmark"
                )
                ReadingListMenuItem(tab: tab, onlyWhenAvailable: true)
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
            .contextMenu { tabsMenuContent }
            .accessibilityLabel("Tabs (\(tabCount))")
        case .share:
            toolbarButton("square.and.arrow.up", enabled: !tab.urlString.isEmpty, label: "Share", action: onSharePage)
        case .newTab:
            toolbarButton("plus.square", enabled: true, label: "New Tab", action: onNewTab)
        case .reload:
            toolbarButton(tab.isLoading ? "xmark" : "arrow.clockwise", enabled: !tab.urlString.isEmpty,
                          label: tab.isLoading ? "Stop" : "Reload") { Haptics.light(); tab.reloadOrStop() }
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

    /// Back / Forward in the classic toolbar: a tap navigates, press and hold lists the tab's history.
    private func toolbarHistoryMenu<Items: View>(_ icon: String, enabled: Bool, label: String,
                                                 @ViewBuilder items: () -> Items,
                                                 action: @escaping () -> Void) -> some View {
        Menu(content: items) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: toolbarMinHeight)
                .contentShape(Rectangle())
        } primaryAction: {
            action()
        }
        .compatFixedMenuOrder()
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityHint(Self.historyMenuHint)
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

// MARK: - Menu items (observe their managers themselves)

/// "Add / Remove Bookmark" menu item. It observes `bookmarksManager` itself, so bookmark changes re-render this
/// menu item only and not the whole browser bar.
private struct BookmarkToggleMenuItem: View {
    let tab: BrowserTab
    @ObservedObject var bookmarksManager: BookmarksManager
    let savedIcon: String
    let unsavedIcon: String

    var body: some View {
        Button {
            bookmarksManager.toggleBookmark(title: tab.title, urlString: tab.urlString)
        } label: {
            let saved = bookmarksManager.isBookmarked(tab.urlString)
            Label(saved ? "Remove Bookmark" : "Add Bookmark", systemImage: saved ? savedIcon : unsavedIcon)
        }
    }
}

/// "Add / Update in Reading List" menu item. Observes the Reading List itself.
private struct ReadingListMenuItem: View {
    let tab: BrowserTab
    var showsUpdateLabel: Bool = false
    var onlyWhenAvailable: Bool = false
    @ObservedObject private var readingList = ReadingListManager.shared

    var body: some View {
        if !onlyWhenAvailable || ReadingListManager.canAdd(tab) {
            Button {
                readingList.add(from: tab)
            } label: {
                Label(showsUpdateLabel && readingList.contains(tab.urlString) ? "Update in Reading List" : "Add to Reading List",
                      systemImage: "eyeglasses")
            }
            .disabled(!ReadingListManager.canAdd(tab))
        }
    }
}

/// Per-site Website Dark Mode toggle. Observes `WebsiteDarkMode` itself, so toggling it doesn't re-render the bar.
private struct DarkModeSiteToggle: View {
    let tab: BrowserTab
    @ObservedObject private var darkModeStore = WebsiteDarkMode.shared

    var body: some View {
        if WebsiteDarkMode.isAvailable, let darkHost = URL(string: tab.urlString)?.host, !darkHost.isEmpty {
            Toggle(isOn: Binding(
                get: { darkModeStore.applies(toHost: darkHost, isPrivate: tab.isPrivate) },
                set: { darkModeStore.setEnabled($0, forHost: darkHost, isPrivate: tab.isPrivate) }
            )) {
                Label("Force Dark Mode for This Site", systemImage: "moon")
            }
        }
    }
}

/// "Forget <site> in History" toggle. Observes `HistoryManager` itself.
private struct ForgottenSiteToggle: View {
    let tab: BrowserTab
    @ObservedObject var historyManager: HistoryManager

    var body: some View {
        if !tab.isPrivate, let host = URL(string: tab.urlString)?.host, let site = HistoryManager.site(of: host) {
            Toggle(isOn: Binding(
                get: { historyManager.isForgotten(host: host) },
                set: { historyManager.setForgotten($0, host: host) }
            )) {
                Label("Forget \(site) in History", systemImage: "clock.badge.xmark")
            }
        }
    }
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
