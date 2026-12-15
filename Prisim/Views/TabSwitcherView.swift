import SwiftUI
import UniformTypeIdentifiers

/// iOS 26 Safari tab overview. Top: circular glass Search and Organize buttons and the ••• menu (Manage Tab Groups,
/// Select Tabs, Arrange Tabs By, Copy N Links, Add Bookmarks for N Tabs). Middle: rounded preview cards with an X in
/// the corner and the site icon + title underneath. Bottom: a circular glass +, the Liquid Glass Private | N Tabs
/// (or Tab Group) pill and the blue ✓ (Done). Search floats a glass Search Tabs bar above the keyboard.
struct TabSwitcherView: View {
    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var bookmarksManager: BookmarksManager
    /// When true (Face ID lock enabled and not yet unlocked), private tab previews and titles are hidden.
    var hidePrivateContent: Bool = false
    /// Triggers Face ID / passcode authentication for Private Browsing.
    var onUnlockPrivate: (() -> Void)? = nil
    /// "Close All Tabs & Clear Data" (confirmed first); hidden when nil.
    var onCloseAllAndClearData: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemColorScheme

    /// The space being shown: Private, the ungrouped tabs, or a Tab Group.
    @State private var space: TabSpace
    /// The non-private space the pill's second segment returns to.
    @State private var lastNonPrivateSpace: TabSpace
    /// The sliding selection inside the Private / N Tabs pill.
    @Namespace private var groupSelection
    @State private var showCloseAllConfirmation = false
    @State private var showCloseAllAndClearConfirmation = false
    /// The tab card being dragged to a new position.
    @State private var draggingTabID: UUID?
    /// Where the dragged card currently sits while hovering other cards. Shown immediately but only committed to
    /// `BrowserTabManager` once, on drop (instead of reordering — and re-saving — the real tabs on every hover).
    @State private var pendingReorder: PendingTabReorder?
    /// Stacked (full-width list), 2 Columns (default) or 4 Columns; shared with Settings → Customization.
    @AppStorage(TabLayout.storageKey) private var tabLayoutRaw = TabLayout.defaultLayout.rawValue
    /// Organize Tabs: Never, or Automatically Create Topics (one section per website).
    @AppStorage(TabOrganizeMode.storageKey) private var organizeRaw = TabOrganizeMode.never.rawValue
    /// Settings → Tabs & Gestures → Tabs Start from Bottom: the grid sits against the toolbar (newest tabs within
    /// thumb reach) and opens scrolled to the bottom.
    @AppStorage(BrowsingPrefs.tabsStartFromBottomKey) private var tabsStartFromBottom = false
    @AppStorage(BrowsingPrefs.splitViewEnabledKey) private var splitViewEnabled = BrowsingPrefs.defaultSplitViewEnabled

    // Search Tabs
    @State private var isSearching = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    // Select Tabs
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []

    // Tab Groups
    @State private var showManageGroups = false
    @State private var showNewGroup = false
    /// The New Tab Group alert moves the selected tabs into the new group (Select Tabs → Move).
    @State private var newGroupMovesSelection = false
    /// Short confirmation ("Copied 3 Links") after a ••• menu action.
    @State private var toast: String?

    private var tabLayout: TabLayout { TabLayout(rawValue: tabLayoutRaw) ?? .defaultLayout }
    private var organizeMode: TabOrganizeMode { TabOrganizeMode(rawValue: organizeRaw) ?? .never }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: tabLayout.spacing), count: tabLayout.columnCount)
    }

    init(
        tabManager: BrowserTabManager,
        bookmarksManager: BookmarksManager,
        hidePrivateContent: Bool = false,
        onUnlockPrivate: (() -> Void)? = nil,
        onCloseAllAndClearData: (() async -> Void)? = nil
    ) {
        self.tabManager = tabManager
        self.bookmarksManager = bookmarksManager
        self.hidePrivateContent = hidePrivateContent
        self.onUnlockPrivate = onUnlockPrivate
        self.onCloseAllAndClearData = onCloseAllAndClearData
        let current = tabManager.activeTab.space
        _space = State(initialValue: current)
        _lastNonPrivateSpace = State(initialValue: current == .privateTabs ? .regular : current)
    }

    private var isPrivateSpace: Bool { space == .privateTabs }

    private var visibleTabs: [BrowserTab] {
        tabManager.tabs(in: space)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Search Tabs: matches the title or address (locked Private tabs never match).
    private func matchesSearch(_ tab: BrowserTab) -> Bool {
        let q = trimmedQuery
        guard isSearching, !q.isEmpty else { return true }
        if tab.isPrivate && hidePrivateContent { return false }
        return tab.title.localizedCaseInsensitiveContains(q) || tab.urlString.localizedCaseInsensitiveContains(q)
    }

    /// Pinned regular tabs, shown in the Essentials bar instead of the grid.
    private var essentialTabs: [BrowserTab] {
        space == .regular && !isSearching ? visibleTabs.filter(\.isEssential) : []
    }

    /// Grid cards in committed order (no pending drag preview applied).
    private var committedGridTabs: [BrowserTab] {
        let base = space == .regular && !isSearching ? visibleTabs.filter { !$0.isEssential } : visibleTabs
        return base.filter(matchesSearch)
    }

    /// Grid cards as shown: the committed order, or the drag-preview order while a reorder is pending.
    private var gridTabs: [BrowserTab] {
        let base = committedGridTabs
        guard let order = pendingReorder?.order else { return base }
        var rank: [UUID: Int] = [:]
        for (index, id) in order.enumerated() { rank[id] = index }
        // Tabs missing from the preview (opened mid-drag) keep their relative order after the previewed ones.
        let indexed = base.enumerated().map { (offset: $0.offset, tab: $0.element) }
        return indexed.sorted { a, b in
            let ra = rank[a.tab.id] ?? (order.count + a.offset)
            let rb = rank[b.tab.id] ?? (order.count + b.offset)
            return ra < rb
        }.map(\.tab)
    }

    /// Automatically Create Topics: the grid split into one section per website, in first-seen order.
    private var topicSections: [(title: String, tabs: [BrowserTab])] {
        var order: [String] = []
        var groups: [String: [BrowserTab]] = [:]
        for tab in gridTabs {
            let key: String
            if tab.isPrivate && hidePrivateContent {
                key = "Private"
            } else {
                key = FaviconStore.key(for: tab.urlString).flatMap { HistoryManager.site(of: $0) }
                    ?? (tab.showsFavoritesPage ? "Start Page" : "Other")
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(tab)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// Applies a pending drag-to-reorder to `BrowserTabManager` in a single move.
    private func commitPendingReorder() {
        guard let pending = pendingReorder else { return }
        pendingReorder = nil
        let order = pending.order
        guard let index = order.firstIndex(of: pending.draggedID) else { return }
        let beforeID: UUID?
        if index + 1 < order.count {
            beforeID = order[index + 1]
        } else if index > 0 {
            // Last card in the grid: place it right after the card now before it.
            let previous = order[index - 1]
            let others = tabManager.tabs.map(\.id).filter { $0 != pending.draggedID }
            if let p = others.firstIndex(of: previous), p + 1 < others.count {
                beforeID = others[p + 1]
            } else {
                beforeID = nil
            }
        } else {
            return
        }
        tabManager.moveTab(id: pending.draggedID, before: beforeID)
    }

    /// Ends a drag: commits the previewed position and clears the drag state.
    private func finishDrag() {
        commitPendingReorder()
        draggingTabID = nil
    }

    /// Pin / unpin action for a card; Private tabs can't be pinned (they're never saved).
    private func essentialToggle(for tab: BrowserTab) -> (() -> Void)? {
        guard !tab.isPrivate else { return nil }
        return {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                tabManager.setEssential(tab, !tab.isEssential)
            }
        }
    }

    private func switchSpace(_ newSpace: TabSpace) {
        guard newSpace != space else { return }
        finishDrag()
        selectedIDs = []
        if newSpace != .privateTabs { lastNonPrivateSpace = newSpace }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { space = newSpace }
        if newSpace == .privateTabs && hidePrivateContent {
            onUnlockPrivate?()
        }
    }

    /// ✓ (Done): back to the browser, on the shown space (a new tab when it's empty), like Safari.
    private func done() {
        if tabManager.activeTab.space != space {
            tabManager.switchToSpace(space)
        }
        dismiss()
    }

    private func showToast(_ message: String) {
        withAnimation(.easeOut(duration: 0.2)) { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toast == message { withAnimation(.easeIn(duration: 0.2)) { toast = nil } }
        }
    }

    /// "Pair in Split View": the tab joins the visible tab (same browsing mode) in Split View, and the overview
    /// closes. Nil for the visible tab itself, for tabs already on screen in Split View, and while Settings →
    /// Customization → Split View is off.
    private func splitPairing(for tab: BrowserTab) -> (() -> Void)? {
        guard splitViewEnabled, tab.id != tabManager.activeTabID, !tabManager.isInSplitPair(tab.id),
              tab.space == tabManager.activeTab.space else { return nil }
        return {
            if tabManager.openSplitView(with: tab.id) { dismiss() }
        }
    }

    // MARK: - Essentials Bar

    private var essentialsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Essentials")
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(essentialTabs) { tab in
                        EssentialChipView(
                            tab: tab,
                            isActive: tab.id == tabManager.activeTabID,
                            onSelect: {
                                tabManager.selectTab(tab)
                                dismiss()
                            },
                            onUnpin: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                    tabManager.setEssential(tab, false)
                                }
                            },
                            onClose: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                    tabManager.closeTab(tab)
                                }
                            }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Body

    /// Search is open with nothing typed yet: the grid blurs behind the floating Search Tabs bar (IMG_3670).
    private var isSearchDimmed: Bool { isSearching && trimmedQuery.isEmpty }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            if visibleTabs.isEmpty {
                emptyState
            } else if isSearching && !trimmedQuery.isEmpty && gridTabs.isEmpty {
                noResults
            } else {
                grid
                    .blur(radius: isSearchDimmed ? 22 : 0)
                    .allowsHitTesting(!isSearchDimmed)
            }

            if isSearchDimmed {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { endSearch() }
                    .transition(.opacity)
            }

            if space == .privateTabs && hidePrivateContent && !visibleTabs.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Private Browsing Locked")
                        .font(.headline)
                    Button {
                        onUnlockPrivate?()
                    } label: {
                        Text("Unlock Private Tabs")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }

            if space == .privateTabs && hidePrivateContent && !visibleTabs.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Private Browsing Locked")
                        .font(.headline)
                    Button {
                        onUnlockPrivate?()
                    } label: {
                        Text("Unlock Private Tabs")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .onAppear {
            if space == .privateTabs && hidePrivateContent {
                onUnlockPrivate?()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !isSearching {
                topBar.transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Floating glass controls: the grid scrolls underneath them (no toolbar band). The Search Tabs bar rides
        // the keyboard, since a bottom safe-area inset follows it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if isSearching {
                    searchBar
                } else if isSelecting {
                    selectionToolbar
                } else {
                    bottomToolbar
                }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlass(.capsule, interactive: false)
                    .padding(.top, 70)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isSearching)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isSelecting)
        .confirmationDialog(
            isPrivateSpace ? "Close all \(visibleTabs.count) Private tabs?" : "Close all \(visibleTabs.count) tabs?",
            isPresented: $showCloseAllConfirmation,
            titleVisibility: .visible
        ) {
            Button(isPrivateSpace ? "Close All Private Tabs" : "Close All \(visibleTabs.count) Tabs", role: .destructive) {
                withAnimation { tabManager.closeAll(in: space) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showManageGroups) {
            ManageTabGroupsView(tabManager: tabManager, space: Binding(
                get: { space },
                set: { switchSpace($0) }
            ))
        }
        .newTabGroupAlert(isPresented: $showNewGroup) { name in
            let moving = newGroupMovesSelection
                ? tabManager.tabs.filter { selectedIDs.contains($0.id) && !$0.isPrivate }
                : []
            let group = tabManager.createTabGroup(named: name, moving: moving)
            newGroupMovesSelection = false
            endSelecting()
            switchSpace(.group(group.id))
        }
        .onChange(of: tabManager.tabGroups) { groups in
            // A deleted group falls back to the ungrouped tabs.
            if let id = space.groupID, !groups.contains(where: { $0.id == id }) { switchSpace(.regular) }
            if let id = lastNonPrivateSpace.groupID, !groups.contains(where: { $0.id == id }) { lastNonPrivateSpace = .regular }
        }
        .alert(CloseAllTabsAndClearData.title, isPresented: $showCloseAllAndClearConfirmation) {
            Button(CloseAllTabsAndClearData.confirmTitle, role: .destructive) {
                Task {
                    await onCloseAllAndClearData?()
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(CloseAllTabsAndClearData.message)
        }
        .environment(\.colorScheme, isPrivateSpace ? .dark : systemColorScheme)
        #if DEBUG
        // Screenshot verification: `-AGTabSwitcherSearch YES` / `-AGTabSwitcherSelect YES`.
        .onAppear {
            if UserDefaults.standard.bool(forKey: "AGTabSwitcherSearch") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { startSearch() }
            } else if UserDefaults.standard.bool(forKey: "AGTabSwitcherSelect") {
                isSelecting = true
                selectedIDs = Set(gridTabs.prefix(1).map(\.id))
            }
        }
        #endif
    }

    /// Safari's soft, blurred-looking backdrop: warm grey in Dark Mode, light grey in Light Mode, deep violet-grey
    /// in Private.
    private var background: some View {
        let colors: [Color]
        if isPrivateSpace {
            colors = [Color(red: 0.20, green: 0.17, blue: 0.27), Color(red: 0.09, green: 0.09, blue: 0.12)]
        } else if systemColorScheme == .dark {
            colors = [Color(red: 0.25, green: 0.22, blue: 0.20), Color(red: 0.14, green: 0.14, blue: 0.16)]
        } else {
            colors = [Color(red: 0.93, green: 0.92, blue: 0.91), Color(red: 0.86, green: 0.86, blue: 0.88)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

    private var grid: some View {
        GeometryReader { viewport in
        ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 0) {
                if tabsStartFromBottom { Spacer(minLength: 0) }
                if !essentialTabs.isEmpty && !isSelecting {
                    essentialsBar
                        .padding(.top, 4)
                }
                Group {
                    if organizeMode == .topics && !isSearching {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(topicSections, id: \.title) { section in
                                Text(section.title)
                                    .font(.system(size: 20, weight: .bold))
                                    .padding(.leading, 4)
                                cardGrid(section.tabs, reorderable: false)
                            }
                        }
                    } else {
                        cardGrid(gridTabs, reorderable: !isSearching && !isSelecting)
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: tabLayoutRaw)
                .padding(.horizontal, tabLayout == .grid4 ? 10 : 18)
                .padding(.top, essentialTabs.isEmpty ? 8 : 8)
                .padding(.bottom, 24)
                }
                .frame(minHeight: tabsStartFromBottom ? viewport.size.height : 0, alignment: .bottom)
            }
            .hidesTopScrollEdgeEffect()
            // Dropping between cards still ends the drag.
            .onDrop(of: [UTType.text], isTargeted: nil) { _ in
                finishDrag()
                return false
            }
            .onAppear {
                scroller.scrollTo(tabManager.activeTabID, anchor: tabsStartFromBottom ? .bottom : .center)
            }
            .onDisappear { finishDrag() }
        }
        }
    }

    private func cardGrid(_ tabs: [BrowserTab], reorderable: Bool) -> some View {
        // Once per grid, not once per card: `committedGridTabs` re-filters every tab, so building it inside the
        // ForEach made each render O(n²) in the number of open tabs.
        let committedOrder = committedGridTabs.map(\.id)
        return LazyVGrid(columns: columns, spacing: tabLayout.rowSpacing) {
            ForEach(tabs, id: \.id) { tab in
                TabCardView(
                    tab: tab,
                    layout: tabLayout,
                    isActive: tab.id == tabManager.activeTabID,
                    hideContent: tab.isPrivate && hidePrivateContent,
                    selection: isSelecting ? selectedIDs.contains(tab.id) : nil,
                    onSelect: {
                        if isSelecting {
                            if selectedIDs.contains(tab.id) { selectedIDs.remove(tab.id) } else { selectedIDs.insert(tab.id) }
                        } else {
                            tabManager.selectTab(tab)
                            dismiss()
                        }
                    },
                    onClose: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            selectedIDs.remove(tab.id)
                            tabManager.closeTab(tab)
                        }
                    },
                    onToggleEssential: essentialToggle(for: tab),
                    isPairedInSplit: tabManager.isInSplitPair(tab.id),
                    onPairInSplit: isSelecting ? nil : splitPairing(for: tab),
                    onDragStart: reorderable ? {
                        // A previous drag that ended outside the grid still has its preview: keep it.
                        commitPendingReorder()
                        draggingTabID = tab.id
                        return NSItemProvider(object: tab.id.uuidString as NSString)
                    } : nil,
                    moveMenu: tab.isPrivate ? nil : AnyView(moveMenuItems(for: [tab]))
                )
                .id(tab.id)
                .onDrop(
                    of: [UTType.text],
                    delegate: TabReorderDropDelegate(
                        targetID: tab.id,
                        committedOrder: committedOrder,
                        draggingTabID: $draggingTabID,
                        pendingReorder: $pendingReorder,
                        onDrop: finishDrag
                    )
                )
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
    }

    // MARK: - Empty states

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: isPrivateSpace ? "hand.raised.fill" : "square.on.square")
                .font(.system(size: 44, weight: .regular))
                .foregroundColor(.secondary)
            Text(isPrivateSpace ? "Private Browsing" : (space.groupID != nil ? tabManager.title(of: space) : "No Open Tabs"))
                .font(.title3.weight(.semibold))
            Text(isPrivateSpace
                 ? "Prisim won't remember the pages you visit, your search history, or AutoFill information after you close a Private tab."
                 : "Tap + to open a new tab.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noResults: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text("No Results")
                .font(.title3.weight(.semibold))
            Text("No tabs match “\(trimmedQuery)”.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Top bar

    private static let circleSize: CGFloat = 46

    private func glassCircleLabel(_ icon: String, size: CGFloat = 19, weight: Font.Weight = .medium) -> some View {
        Image(systemName: icon)
            .font(.system(size: size, weight: weight))
            .foregroundColor(.primary)
            .frame(width: Self.circleSize, height: Self.circleSize)
            .contentShape(Circle())
    }

    @ViewBuilder
    private var topBar: some View {
        if isSelecting {
            HStack {
                let allIDs = Set(gridTabs.map(\.id))
                Button {
                    selectedIDs = selectedIDs.isSuperset(of: allIDs) ? [] : allIDs
                } label: {
                    Text(selectedIDs.isSuperset(of: allIDs) && !allIDs.isEmpty ? "Deselect All" : "Select All")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 18)
                        .frame(height: Self.circleSize)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlass(.capsule)
                Spacer()
                Text(selectedIDs.count == 1 ? "1 Tab Selected" : "\(selectedIDs.count) Tabs Selected")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 100, height: 1)
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 10)
        } else {
            GlassContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button(action: startSearch) {
                        glassCircleLabel("magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.circle)
                    .accessibilityLabel("Search Tabs")
                    .accessibilityIdentifier("SearchTabsButton")

                    organizeMenu

                    Spacer(minLength: 0)

                    moreMenu
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
    }

    /// Organize Tabs (Automatically Create Topics / Never) and the card layout.
    private var organizeMenu: some View {
        Menu {
            Section("Organize Tabs") {
                Picker("Organize Tabs", selection: $organizeRaw) {
                    VStack {
                        Text("Automatically Create Topics")
                        Text("Groups related tabs by website.")
                    }
                    .tag(TabOrganizeMode.topics.rawValue)
                    Text("Never").tag(TabOrganizeMode.never.rawValue)
                }
                .pickerStyle(.inline)
            }
            Section("Layout") {
                Picker("Tab Layout", selection: $tabLayoutRaw) {
                    ForEach(TabLayout.allCases) { layout in
                        Label(layout.title, systemImage: layout.systemImage).tag(layout.rawValue)
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            glassCircleLabel("line.3.horizontal.decrease")
        }
        .compatFixedMenuOrder()
        .liquidGlass(.circle)
        .accessibilityLabel("Organize Tabs")
        .accessibilityIdentifier("OrganizeTabsButton")
    }

    /// ••• : Manage Tab Groups, Select Tabs, Arrange Tabs By, Copy N Links, Add Bookmarks for N Tabs.
    private var moreMenu: some View {
        let count = visibleTabs.count
        let linkable = visibleTabs.filter { !$0.urlString.isEmpty }
        return Menu {
            Section {
                Button { showManageGroups = true } label: {
                    Label("Manage Tab Groups", systemImage: "list.bullet")
                }
                Button {
                    selectedIDs = []
                    isSelecting = true
                } label: {
                    Label("Select Tabs", systemImage: "checkmark.circle")
                }
                .disabled(count == 0)
            }
            Section {
                Menu {
                    Button { withAnimation { tabManager.arrangeTabs(in: space, by: .title) } } label: {
                        Label("Title", systemImage: "textformat")
                    }
                    Button { withAnimation { tabManager.arrangeTabs(in: space, by: .website) } } label: {
                        Label("Website", systemImage: "globe")
                    }
                } label: {
                    Label("Arrange Tabs By", systemImage: "arrow.up.arrow.down")
                }
                .disabled(count < 2)
                Button {
                    copyLinks(of: linkable)
                } label: {
                    Label(linkable.count == 1 ? "Copy 1 Link" : "Copy \(linkable.count) Links", systemImage: "link")
                }
                .disabled(linkable.isEmpty || (isPrivateSpace && hidePrivateContent))
                if !isPrivateSpace {
                    Button {
                        addBookmarks(for: linkable)
                    } label: {
                        Label(linkable.count == 1 ? "Add Bookmark for 1 Tab" : "Add Bookmarks for \(linkable.count) Tabs",
                              systemImage: "book")
                    }
                    .disabled(linkable.isEmpty)
                }
            }
            if count > 0 || onCloseAllAndClearData != nil {
                Section {
                    if count > 0 {
                        Button(role: .destructive) { showCloseAllConfirmation = true } label: {
                            Label(isPrivateSpace ? "Close All Private Tabs" : "Close All \(count) Tabs", systemImage: "xmark")
                        }
                    }
                    if onCloseAllAndClearData != nil {
                        Button(role: .destructive) {
                            showCloseAllAndClearConfirmation = true
                        } label: {
                            Label("Close All Tabs & Clear Data", systemImage: "xmark.bin")
                        }
                    }
                }
            }
        } label: {
            glassCircleLabel("ellipsis", size: 19, weight: .bold)
        }
        .compatFixedMenuOrder()
        .liquidGlass(.circle)
        .accessibilityLabel("More")
        .accessibilityIdentifier("TabOverviewMoreButton")
    }

    private func copyLinks(of tabs: [BrowserTab]) {
        let links = tabs.map(\.urlString).joined(separator: "\n")
        guard !links.isEmpty else { return }
        // Local-only (no Universal Clipboard) and expiring, like Copy Link.
        SecurePasteboard.copyLink(links)
        showToast(tabs.count == 1 ? "Copied 1 Link" : "Copied \(tabs.count) Links")
    }

    private func addBookmarks(for tabs: [BrowserTab]) {
        let entries = tabs.filter { !$0.isPrivate }.map {
            (title: $0.title, url: $0.urlString, added: nil as Date?)
        }
        let added = bookmarksManager.importBookmarks(entries, prepend: true)
        showToast(added == 0 ? "Already Bookmarked" : (added == 1 ? "Added 1 Bookmark" : "Added \(added) Bookmarks"))
    }

    // MARK: - Search Tabs

    private func startSearch() {
        finishDrag()
        searchText = ""
        isSearching = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searchFocused = true }
    }

    private func endSearch() {
        searchFocused = false
        searchText = ""
        isSearching = false
    }

    /// The floating glass Search Tabs field with a circular X, above the keyboard (IMG_3670).
    private var searchBar: some View {
        GlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(.secondary)
                    TextField("Search Tabs", text: $searchText)
                        .font(.system(size: 17))
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                        .onSubmit { searchFocused = false }
                        .accessibilityIdentifier("SearchTabsField")
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 48)
                .liquidGlass(.capsule, interactive: false)

                Button(action: endSearch) {
                    glassCircleLabel("xmark", size: 18, weight: .semibold)
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .liquidGlass(.circle)
                .accessibilityLabel("Cancel Search")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    // MARK: - Bottom toolbar

    private var bottomToolbar: some View {
        GlassContainer(spacing: 14) {
            HStack(spacing: 14) {
                Button {
                    tabManager.addTabFromUser(isPrivate: isPrivateSpace, groupID: space.groupID)
                    dismiss()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlass(.circle)
                .accessibilityLabel(isPrivateSpace ? "New Private Tab" : "New Tab")
                .accessibilityIdentifier("NewTabButton")

                Spacer(minLength: 0)

                groupSwitcher

                Spacer(minLength: 0)

                doneButton
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    /// Safari's centred Private | N Tabs pill with a sliding glass selection. The second segment shows the current
    /// Tab Group's name when one is open. A tap on either segment switches straight to it; press and hold anywhere
    /// on the pill for the space menu (Private, N Tabs, every Tab Group, New Tab Group, Manage Tab Groups) and tab
    /// actions (New Tab, New Private Tab, Select Tabs, Close All).
    private var groupSwitcher: some View {
        HStack(spacing: 0) {
            Menu {
                spaceMenuContent
            } label: {
                segmentLabel(selected: isPrivateSpace) {
                    Text("Private")
                }
            } primaryAction: {
                switchSpace(.privateTabs)
            }
            .compatFixedMenuOrder()
            .accessibilityLabel("Private")
            .accessibilityAddTraits(isPrivateSpace ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint("Press and hold for Tab Groups and tab actions")
            .accessibilityIdentifier("PrivateSegment")

            Menu {
                spaceMenuContent
            } label: {
                segmentLabel(selected: !isPrivateSpace) {
                    Text(tabManager.title(of: lastNonPrivateSpace))
                }
            } primaryAction: {
                switchSpace(lastNonPrivateSpace)
            }
            .compatFixedMenuOrder()
            .accessibilityLabel(tabManager.title(of: lastNonPrivateSpace))
            .accessibilityAddTraits(!isPrivateSpace ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint("Press and hold for Tab Groups and tab actions")
            .accessibilityIdentifier("TabsSegment")
        }
        .padding(4)
        .liquidGlass(.capsule)
        .accessibilityIdentifier("TabGroupSwitcher")
    }

    /// The pill's hold menu: spaces first (checkmarked), then Tab Group management, then tab actions for the space
    /// on screen.
    @ViewBuilder
    private var spaceMenuContent: some View {
        Section {
            groupMenuToggle(.privateTabs, icon: "hand.raised")
            groupMenuToggle(.regular, icon: "square.on.square")
            ForEach(tabManager.tabGroups) { group in
                groupMenuToggle(.group(group.id), icon: "square.on.square.dashed")
            }
        }
        Section {
            Button {
                newGroupMovesSelection = false
                showNewGroup = true
            } label: {
                Label("New Empty Tab Group", systemImage: "plus.square.on.square")
            }
            if !tabManager.tabGroups.isEmpty {
                Button { showManageGroups = true } label: {
                    Label("Manage Tab Groups", systemImage: "list.bullet")
                }
            }
        }
        Section {
            Button {
                tabManager.addTabFromUser(isPrivate: false, groupID: isPrivateSpace ? nil : space.groupID)
                dismiss()
            } label: {
                Label("New Tab", systemImage: "plus.square")
            }
            Button {
                tabManager.addTabFromUser(isPrivate: true, groupID: nil)
                dismiss()
            } label: {
                Label("New Private Tab", systemImage: "plus.square.fill.on.square.fill")
            }
            if !visibleTabs.isEmpty {
                Button {
                    selectedIDs = []
                    isSelecting = true
                } label: {
                    Label("Select Tabs", systemImage: "checkmark.circle")
                }
            }
        }
        if !visibleTabs.isEmpty {
            Section {
                Button(role: .destructive) { showCloseAllConfirmation = true } label: {
                    Label(isPrivateSpace ? "Close All Private Tabs" : "Close All \(visibleTabs.count) Tabs",
                          systemImage: "xmark")
                }
            }
        }
    }

    private func groupMenuToggle(_ target: TabSpace, icon: String) -> some View {
        Toggle(isOn: Binding(get: { space == target }, set: { _ in switchSpace(target) })) {
            Label(tabManager.title(of: target), systemImage: icon)
        }
    }

    private func segmentLabel<L: View>(selected: Bool, @ViewBuilder label: () -> L) -> some View {
        label()
            .font(.system(size: 17, weight: .semibold))
            .lineLimit(1)
            .frame(maxWidth: 150)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundColor(selected ? .primary : .secondary)
            .padding(.horizontal, 20)
            .frame(height: 42)
            .background {
                if selected {
                    Capsule()
                        .fill(segmentFill)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                        .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 1)
                        .matchedGeometryEffect(id: "selection", in: groupSelection)
                }
            }
            .contentShape(Capsule())
    }

    private var segmentFill: Color {
        isPrivateSpace || systemColorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.95)
    }

    /// Blue circular ✓ (Done).
    private var doneButton: some View {
        Button(action: done) {
            Image(systemName: "checkmark")
                .font(.system(size: 21, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 50, height: 50)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .liquidGlass(.circle, tint: .accentColor)
        .accessibilityLabel("Done")
        .accessibilityIdentifier("DoneButton")
    }

    // MARK: - Select Tabs

    private func endSelecting() {
        selectedIDs = []
        isSelecting = false
    }

    private var selectedTabs: [BrowserTab] {
        tabManager.tabs.filter { selectedIDs.contains($0.id) }
    }

    /// Move to Tab Group items for `tabs` (a card's context menu, or Select Tabs → Move).
    @ViewBuilder
    private func moveMenuItems(for tabs: [BrowserTab]) -> some View {
        Button {
            selectedIDs = Set(tabs.map(\.id))
            newGroupMovesSelection = true
            showNewGroup = true
        } label: {
            Label("New Tab Group", systemImage: "plus.square.dashed")
        }
        if space != .regular {
            Button {
                withAnimation { tabManager.moveTabs(tabs, toGroup: nil) }
                endSelecting()
            } label: {
                Label(tabManager.title(of: .regular), systemImage: "iphone")
            }
        }
        ForEach(tabManager.tabGroups.filter { .group($0.id) != space }) { group in
            Button {
                withAnimation { tabManager.moveTabs(tabs, toGroup: group.id) }
                endSelecting()
            } label: {
                Label(group.name, systemImage: "square.on.square")
            }
        }
    }

    private var selectionToolbar: some View {
        GlassContainer(spacing: 14) {
            HStack(spacing: 14) {
                Button(role: .destructive) {
                    let closing = selectedTabs
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        closing.forEach { tabManager.closeTab($0) }
                    }
                    endSelecting()
                } label: {
                    Text(selectedIDs.isEmpty ? "Close" : "Close \(selectedIDs.count)")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(selectedIDs.isEmpty ? .secondary : .red)
                        .padding(.horizontal, 20)
                        .frame(height: 50)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(selectedIDs.isEmpty)
                .liquidGlass(.capsule)

                Spacer(minLength: 0)

                if !isPrivateSpace {
                    Menu {
                        moveMenuItems(for: selectedTabs)
                    } label: {
                        Label("Move", systemImage: "arrow.up.forward.square")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(selectedIDs.isEmpty ? .secondary : .primary)
                            .padding(.horizontal, 20)
                            .frame(height: 50)
                            .contentShape(Capsule())
                    }
                    .disabled(selectedIDs.isEmpty)
                    .liquidGlass(.capsule)
                }

                Spacer(minLength: 0)

                Button(action: endSelecting) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlass(.circle, tint: .accentColor)
                .accessibilityLabel("Done Selecting")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

/// A Safari iOS 26 tab card: a rounded page preview with a dark glass X in its top-right corner, and the site icon
/// and title underneath.
private struct TabCardView: View {
    @ObservedObject var tab: BrowserTab
    @State private var diskImage: UIImage?
    var layout: TabLayout = .defaultLayout
    let isActive: Bool
    let hideContent: Bool
    /// nil outside Select Tabs; otherwise whether this card is selected.
    var selection: Bool? = nil
    let onSelect: () -> Void
    let onClose: () -> Void
    /// Pin / unpin to Essentials; nil for Private tabs (they're never pinned or saved).
    var onToggleEssential: (() -> Void)? = nil
    /// Shown on screen in Split View right now (Split badge).
    var isPairedInSplit: Bool = false
    /// Pair in Split View with the visible tab; nil when not offered.
    var onPairInSplit: (() -> Void)? = nil
    /// Long-press drag-to-reorder. Attached to the card underneath the X, so it never competes for the X's touch.
    var onDragStart: (() -> NSItemProvider)? = nil
    /// Move to Tab Group items for the context menu (nil for Private tabs).
    var moveMenu: AnyView? = nil

    /// Live horizontal swipe; resets with a spring when the finger lifts or the gesture is cancelled
    /// (e.g. when a long-press drag-to-reorder takes over the touch).
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.35, dampingFraction: 0.8)))
    private var swipe = SwipeState()
    /// Where the card flies to once a swipe (or the X) commits to closing it.
    @State private var dismissOffset: CGFloat = 0
    @State private var isClosing = false

    private struct SwipeState {
        var isHorizontal: Bool?
        var dx: CGFloat = 0
    }

    /// iOS 26 Safari's soft, large card corners.
    private var cornerRadius: CGFloat {
        switch layout {
        case .grid4: return 14
        case .grid2: return 24
        case .stacked: return 28
        }
    }
    private var closeSize: CGFloat { layout == .grid4 ? 20 : 30 }
    private var closeHitSize: CGFloat { layout == .grid4 ? 32 : 46 }

    private var hostLabel: String {
        guard let host = URL(string: tab.urlString)?.host, !host.isEmpty else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var displayTitle: String {
        if hideContent { return "Private Tab" }
        if tab.urlString.isEmpty && tab.showsFavoritesPage { return "Start Page" }
        return tab.title
    }

    private var totalOffset: CGFloat { swipe.dx + dismissOffset }

    var body: some View {
        VStack(spacing: layout == .grid4 ? 5 : 9) {
            card
            titleRow
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            if let onToggleEssential {
                Button(action: onToggleEssential) {
                    if tab.isEssential {
                        Label("Unpin from Essentials", systemImage: "pin.slash")
                    } else {
                        Label("Pin to Essentials", systemImage: "pin")
                    }
                }
            }
            if let onPairInSplit {
                Button(action: onPairInSplit) {
                    Label("Pair in Split View", systemImage: "rectangle.split.1x2")
                }
            }
            if let moveMenu {
                Menu {
                    moveMenu
                } label: {
                    Label("Move to Tab Group", systemImage: "arrow.up.forward.square")
                }
            }
            if !hideContent, !tab.urlString.isEmpty {
                Button {
                    SecurePasteboard.copyLink(tab.urlString)
                } label: {
                    Label("Copy Link", systemImage: "link")
                }
            }
            Button(role: .destructive, action: onClose) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(displayTitle)
        .accessibilityAddTraits(isActive || selection == true ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Close Tab", onClose)
        .modifier(EssentialAccessibilityAction(isEssential: tab.isEssential, action: onToggleEssential))
        // Long-press reordering and the swipe-to-close drag belong to the card body only. Attached to the whole
        // view (X included) they raced the X for its touch, so a tap on it could be eaten as a drag start.
        .modifier(OptionalDragSource(provider: selection == nil ? onDragStart : nil))
        // Simultaneous so vertical scrolling, tap-to-select and long-press reordering keep working.
        .simultaneousGesture(swipeGesture, including: selection == nil ? .all : .subviews)
        // The X sits on top of the preview, outside all of the card's gestures, so one tap always closes.
        .overlay(alignment: .topTrailing) {
            if selection == nil { closeButton }
        }
        .offset(x: totalOffset)
        .opacity(isClosing ? 0 : 1 - min(abs(totalOffset) / 320, 0.75))
        .allowsHitTesting(!isClosing)
    }

    private var card: some View {
        preview
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // The shadow is drawn from the plain card shape (cheap, cacheable) instead of from the rendered preview.
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                    .shadow(color: Color.black.opacity(0.22), radius: 12, x: 0, y: 5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.08),
                                  lineWidth: isActive ? (layout == .grid4 ? 2 : 2.5) : 0.5)
            )
            .overlay(alignment: .topLeading) {
                if isPairedInSplit { duoBadge }
            }
            .overlay(alignment: .bottomTrailing) {
                if let selected = selection {
                    ZStack {
                        Circle()
                            .fill(selected ? Color.accentColor : Color.black.opacity(0.35))
                        Circle()
                            .strokeBorder(Color.white, lineWidth: 2)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .padding(10)
                    .accessibilityHidden(true)
                }
            }
    }

    private var titleRow: some View {
        HStack(spacing: layout == .grid4 ? 4 : 7) {
            if hideContent || tab.urlString.isEmpty {
                Image(systemName: tab.isPrivate ? "hand.raised.fill" : "safari")
                    .font(.system(size: layout == .grid4 ? 10 : 15, weight: .semibold))
                    .foregroundColor(.secondary)
            } else {
                SiteIconView(urlString: tab.urlString, title: tab.title, size: layout == .grid4 ? 12 : 20,
                             cornerRadius: layout == .grid4 ? 3 : 5, isPrivate: tab.isPrivate)
                    .overlay(alignment: .bottomTrailing) {
                        if tab.isSleeping {
                            Image(systemName: "moon.zzz.fill")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundColor(.secondary)
                                .offset(x: 3, y: 3)
                        }
                    }
            }
            Text(displayTitle)
                .font(.system(size: layout == .grid4 ? 11 : 16, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }

    /// A tap target rather than a `Button`: a high-priority tap fires on touch-up even inside the scroll view and
    /// next to the card's drag / long-press recognizers, with no highlight delay.
    private var closeButton: some View {
        Image(systemName: "xmark")
            .font(.system(size: layout == .grid4 ? 9 : 14, weight: .bold))
            .foregroundColor(.white)
            .frame(width: closeSize, height: closeSize)
            .background(Circle().fill(Color.black.opacity(0.55)))
            .background(Circle().fill(.ultraThinMaterial))
            .accessibilityIdentifier("CloseTabButton")
            // Generous hit area: the whole top-right corner of the preview.
            .frame(width: closeHitSize, height: closeHitSize, alignment: .center)
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded(closeFromButton))
            .padding(layout == .grid4 ? 0 : 2)
            .accessibilityElement()
            .accessibilityLabel("Close \(displayTitle)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { closeFromButton() }
    }

    private func closeFromButton() {
        guard !isClosing else { return }
        onClose()
    }

    /// Horizontal swipe-to-close. Mostly-vertical drags (scrolling) are ignored.
    private var swipeGesture: some Gesture {
        // Global space: the card moves with the finger, so local translations would feed back and jitter.
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .updating($swipe) { value, state, _ in
                if state.isHorizontal == nil {
                    let w = abs(value.translation.width), h = abs(value.translation.height)
                    state.isHorizontal = w > h * 1.4
                }
                state.dx = state.isHorizontal == true ? value.translation.width : 0
            }
            .onEnded { value in
                let w = value.translation.width, h = value.translation.height
                guard !isClosing, abs(w) > abs(h) * 1.4 else { return }
                let predicted = value.predictedEndTranslation.width
                let commits = abs(w) > 100 || (abs(predicted) > 220 && predicted.sign == w.sign)
                guard commits else { return } // the gesture state springs back on its own
                swipeClose(direction: w < 0 ? -1 : 1)
            }
    }

    private func swipeClose(direction: CGFloat) {
        isClosing = true
        // The live swipe offset resets to 0 as the finger lifts, so the card animates
        // from where it was released straight off-screen.
        withAnimation(.easeOut(duration: 0.2)) {
            dismissOffset = direction * 700
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            onClose()
            // If the card is still on screen (e.g. the tab manager kept it), bring it back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) {
                    dismissOffset = 0
                    isClosing = false
                }
            }
        }
    }

    /// Marks the tabs currently paired in Split View: a small accent capsule on the preview's top-left corner
    /// (the X owns the top-right). Solid fill + hairline rim, not a per-card glass effect, so a long grid of cards
    /// never adds offscreen passes while scrolling.
    private var duoBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "rectangle.split.1x2.fill")
                .font(.system(size: layout == .grid4 ? 7 : 9, weight: .bold))
            Text("Split")
                .font(.system(size: layout == .grid4 ? 8 : 11, weight: .bold))
        }
        .foregroundColor(.white)
        .padding(.horizontal, layout == .grid4 ? 5 : 8)
        .padding(.vertical, layout == .grid4 ? 2 : 4)
        .background(Capsule().fill(Color.accentColor))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.18), radius: 3, x: 0, y: 1)
        .fixedSize()
        .padding(layout == .grid4 ? 5 : 9)
        .accessibilityLabel("In Split View")
    }

    private var preview: some View {
        Color(.systemBackground)
            .aspectRatio(layout.previewAspectRatio, contentMode: .fit)
            .overlay { previewContent }
            .task(id: "\(tab.id)-\(tab.snapshotVersion)-\(tab.snapshot == nil)") {
                diskImage = nil
                let image = await tab.diskPreview()
                if !Task.isCancelled { diskImage = image }
            }
            .onDisappear { diskImage = nil }
            .clipped()
    }

    @ViewBuilder
    private var previewContent: some View {
        if hideContent {
            Image(systemName: "lock.fill")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
        } else if tab.showsFavoritesPage && tab.urlString.isEmpty {
            // A Start Page tab: its backdrop and a few tiles, like Safari's blank-tab preview.
            ZStack {
                StartPageBackground(isPrivate: tab.isPrivate)
                Image(systemName: tab.isPrivate ? "hand.raised.fill" : "star.fill")
                    .font(.system(size: layout == .grid4 ? 16 : 28, weight: .semibold))
                    .foregroundColor(.secondary.opacity(0.7))
            }
        } else if let snapshot = tab.snapshot ?? diskImage {
            // Pinned to the page's top-leading corner, like Safari: `Color.clear` takes the card's exact size and the
            // fill overflows below (tall pages) or to the right (a wide Split View pane). A flexible
            // `.frame(alignment: .top)` grows to the fill's size and ends up centred, cutting off the page's header on
            // cards narrower than the screen (iPhone Duo's cover display) and the left edge of Split View panes.
            Color.clear.overlay(alignment: .topLeading) {
                Image(uiImage: snapshot)
                    .resizable()
                    .scaledToFill()
            }
        } else {
            VStack(spacing: layout == .grid4 ? 4 : 8) {
                SiteIconView(urlString: tab.urlString, title: tab.title, size: layout == .grid4 ? 28 : 56,
                             isPrivate: tab.isPrivate)
                if !hostLabel.isEmpty && layout != .grid4 {
                    Text(hostLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                }
            }
        }
    }
}

/// Tab switcher layout, persisted as `ag_tabLayout` (picked in Settings → Customization or the switcher's toolbar).
enum TabLayout: String, CaseIterable, Identifiable {
    case stacked, grid2, grid4

    static let storageKey = "ag_tabLayout"
    static let defaultLayout: TabLayout = .grid2

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stacked: return "Stacked"
        case .grid2: return "2 Columns"
        case .grid4: return "4 Columns"
        }
    }

    var systemImage: String {
        switch self {
        case .stacked: return "rectangle.grid.1x2"
        case .grid2: return "square.grid.2x2"
        case .grid4: return "square.grid.4x3.fill"
        }
    }

    var columnCount: Int {
        switch self {
        case .stacked: return 1
        case .grid2: return 2
        case .grid4: return 4
        }
    }

    /// Horizontal spacing between columns.
    var spacing: CGFloat { self == .grid4 ? 8 : 16 }

    /// Vertical spacing between rows.
    var rowSpacing: CGFloat {
        switch self {
        case .stacked: return 14
        case .grid2: return 20
        case .grid4: return 10
        }
    }

    /// Width / height of the page preview: wide for full-width stacked cards, tall for grid cards.
    var previewAspectRatio: CGFloat { self == .stacked ? 1.7 : 0.72 }
}

/// VoiceOver equivalent of the card's Pin / Unpin context-menu item.
private struct EssentialAccessibilityAction: ViewModifier {
    let isEssential: Bool
    let action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: isEssential ? "Unpin from Essentials" : "Pin to Essentials", action)
        } else {
            content
        }
    }
}

/// `onDrag` only when a provider is given.
private struct OptionalDragSource: ViewModifier {
    let provider: (() -> NSItemProvider)?

    func body(content: Content) -> some View {
        if let provider {
            content.onDrag(provider)
        } else {
            content
        }
    }
}

/// A compact pinned-tab chip in the Essentials bar: site initial + title.
private struct EssentialChipView: View {
    @ObservedObject var tab: BrowserTab
    let isActive: Bool
    let onSelect: () -> Void
    let onUnpin: () -> Void
    let onClose: () -> Void

    private var hostLabel: String {
        guard let host = URL(string: tab.urlString)?.host, !host.isEmpty else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(String((hostLabel.isEmpty ? tab.title : hostLabel).prefix(1)).uppercased())
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundColor(.accentColor)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(.secondarySystemFill)))
            Text(tab.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .frame(maxWidth: 120, alignment: .leading)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color(.secondarySystemGroupedBackground)))
        .overlay(
            Capsule().strokeBorder(isActive ? Color.accentColor : Color(.separator).opacity(0.5),
                                   lineWidth: isActive ? 2 : 0.5)
        )
        .contentShape(Capsule())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button(action: onUnpin) {
                Label("Unpin from Essentials", systemImage: "pin.slash")
            }
            Button(role: .destructive, action: onClose) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Unpin from Essentials", onUnpin)
        .accessibilityAction(named: "Close Tab", onClose)
    }
}

/// A drag-to-reorder in progress: the dragged tab and the grid order currently previewed on screen.
private struct PendingTabReorder: Equatable {
    var draggedID: UUID
    var order: [UUID]
}

/// Live drag-to-reorder for tab cards: as a dragged card passes over another, it moves into that card's place in
/// a local preview; the new position is committed to `BrowserTabManager` once, when the card is dropped.
private struct TabReorderDropDelegate: DropDelegate {
    let targetID: UUID
    /// The grid's committed order, used when no preview exists yet.
    let committedOrder: [UUID]
    @Binding var draggingTabID: UUID?
    @Binding var pendingReorder: PendingTabReorder?
    let onDrop: @MainActor () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { draggingTabID != nil }
    }

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            guard let dragged = draggingTabID, dragged != targetID else { return }
            var ids = pendingReorder?.draggedID == dragged ? (pendingReorder?.order ?? committedOrder) : committedOrder
            guard let from = ids.firstIndex(of: dragged), let to = ids.firstIndex(of: targetID) else { return }
            // Moving forward lands just after the target, moving back just before it.
            ids.remove(at: from)
            ids.insert(dragged, at: to)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                pendingReorder = PendingTabReorder(draggedID: dragged, order: ids)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { onDrop() }
        return true
    }
}
