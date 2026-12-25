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
    /// The non-private space the pill's middle segment returns to.
    @State private var lastNonPrivateSpace: TabSpace
    /// The last Tab Group viewed, so the pill's third segment returns to it directly.
    @State private var lastGroupID: UUID?
    /// Measured width and active drag segment for the 3-way pill scrubber.
    /// Width + window frame (the root swipe ignores drags that begin on the pill). A reference box: only gesture
    /// handlers read it, so geometry writes don't re-render the switcher.
    @State private var pillGeometry = PillGeometry()
    @State private var switcherDragSegment: Int?
    /// Set once a pill scrub changes the pill's segment count (Tabs → Groups overscroll, or Groups → Tabs). The pill
    /// then resizes and re-centers under the finger, so the rest of that drag is ignored until the finger lifts;
    /// otherwise the same finger position maps onto the new layout and snaps to another segment or double-fires.
    @State private var pillScrubLatched = false
    /// True from the first change of a pill scrub until just after it ends, so the root swipe ignores it even when
    /// the pill's label (and so its frame) changes during the drag.
    @State private var pillDragActive = false
    /// Set by a card while it owns a swipe-left-to-close, so the root swipe doesn't also page to Groups.
    @State private var cardSwipe = CardSwipeCoordinator()
    /// +1 when the last space change moved right across [ Private | Tabs | Groups ], -1 when it moved left; drives
    /// the horizontal slide between spaces.
    @State private var spaceSlideDirection: CGFloat = 1
    /// The sliding selection inside the Private / N Tabs / Groups pill.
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
    @State private var isShowingGroupsGrid = false
    @State private var showNewGroup = false
    @State private var renamingGroup: TabGroup?
    @State private var renameGroupText = ""
    @State private var deletingGroup: TabGroup?
    /// The New Tab Group alert moves the selected tabs into the new group (Select Tabs → Move).
    @State private var newGroupMovesSelection = false
    /// Short confirmation ("Copied 3 Links") after a ••• menu action.
    @State private var toast: String?
    /// Undo Close Tab: the regular tab just closed here (shown for 5 seconds above the bottom bar).
    @State private var undoClosedTab: BrowserTabManager.ClosedTab?

    private var tabLayout: TabLayout { TabLayout(rawValue: tabLayoutRaw) ?? .defaultLayout }
    private var organizeMode: TabOrganizeMode { TabOrganizeMode(rawValue: organizeRaw) ?? .never }

    /// iPhone Duo's unfolded inner display: the screen's width / height (quantized), else nil. Seeded from the screen
    /// in `init` (so the first frame already has the right grid) and refreshed from the switcher's own geometry.
    @State private var duoInnerAspect: CGFloat?
    /// iPhone Duo inner display: extra trailing room so controls and cards clear the vertical status-bar column when
    /// it isn't reported as a trailing safe area.
    @State private var duoStatusColumnClearance: CGFloat = 0

    private var isDuoInner: Bool { duoInnerAspect != nil }

    /// A regular iPhone held in landscape: the screen's width / height (quantized), else nil. Seeded and refreshed
    /// like `duoInnerAspect`; always nil on iPhone Duo and iPad.
    @State private var phoneLandscapeAspect: CGFloat?

    /// "2 Columns" shows 3 on the wide Duo inner display and on an iPhone in landscape (cards stay balanced instead of
    /// filling the whole height).
    private var columnCount: Int {
        (isDuoInner || phoneLandscapeAspect != nil) && tabLayout == .grid2 ? 3 : tabLayout.columnCount
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: tabLayout.spacing), count: columnCount)
    }

    /// Card preview width / height: the layout's own on iPhone; on the Duo inner display grid cards follow the
    /// screen's shape (wider, shorter cards that fit two rows between the floating bars). Stacked keeps its ratio.
    /// iPhone in landscape: wide cards, so a full row and its titles fit between the bars. A full-width Stacked card
    /// becomes a strip showing the top of the page (at 1.7 it would be taller than the screen).
    private var cardAspectRatio: CGFloat {
        if let phoneLandscapeAspect {
            return tabLayout == .stacked ? 3.2 : min(max(phoneLandscapeAspect, 1.25), 1.65)
        }
        guard let duoInnerAspect, tabLayout != .stacked else { return tabLayout.previewAspectRatio }
        return min(max(duoInnerAspect, 0.8), 1.4)
    }

    /// "4 Columns" cards are about twice as wide on an iPhone in landscape: load the "2 Columns" size so they stay crisp.
    private var cardThumbnailMaxPixelSize: CGFloat {
        phoneLandscapeAspect != nil && tabLayout == .grid4
            ? TabLayout.grid2.thumbnailMaxPixelSize : tabLayout.thumbnailMaxPixelSize
    }

    // Duo inner display: breathing room below the top bezel curve / above the bottom one, clear of the rounded
    // corners and the trailing status-bar column. Zero on every other device.
    private var duoTopExtra: CGFloat { isDuoInner ? 14 : 0 }
    private var duoBottomExtra: CGFloat { isDuoInner ? 12 : 0 }
    private var duoLeadingExtra: CGFloat { isDuoInner ? 14 : 0 }
    private var duoTrailingExtra: CGFloat { isDuoInner ? 14 + duoStatusColumnClearance : 0 }
    private var gridSidePadding: CGFloat { tabLayout == .grid4 ? 10 : 18 }

    /// Non-nil (the quantized width / height) on iPhone Duo's unfolded inner display.
    private static func duoInnerAspect(for size: CGSize) -> CGFloat? {
        guard BrowsingPrefs.isIPhoneDuo, min(size.width, size.height) >= 600, size.height > 0 else { return nil }
        return (size.width / size.height * 20).rounded() / 20
    }

    /// Non-nil (the quantized width / height) on a regular iPhone in landscape.
    private static func phoneLandscapeAspect(for size: CGSize) -> CGFloat? {
        guard UIDevice.current.userInterfaceIdiom == .phone, !BrowsingPrefs.isIPhoneDuo,
              size.height > 0, size.width > size.height else { return nil }
        return (size.width / size.height * 20).rounded() / 20
    }

    /// Updates the Duo / landscape layout from the switcher's geometry; writes state only when the result changes.
    private func updateDuoLayout(_ proxy: GeometryProxy) {
        let insets = proxy.safeAreaInsets
        let full = CGSize(width: proxy.size.width + insets.leading + insets.trailing,
                          height: proxy.size.height + insets.top + insets.bottom)
        let aspect = Self.duoInnerAspect(for: full)
        // Landscape inner display: the status bar is a ~40pt trailing column.
        let clearance: CGFloat = aspect.map { $0 > 1 ? max(0, 40 - insets.trailing) : 0 } ?? 0
        let landscape = Self.phoneLandscapeAspect(for: full)
        if aspect != duoInnerAspect { duoInnerAspect = aspect }
        if landscape != phoneLandscapeAspect { phoneLandscapeAspect = landscape }
        if clearance != duoStatusColumnClearance { duoStatusColumnClearance = clearance }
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
        _lastGroupID = State(initialValue: current.groupID)
        let screen = UIScreen.main.bounds.size
        let duoAspect = Self.duoInnerAspect(for: screen)
        _duoInnerAspect = State(initialValue: duoAspect)
        _phoneLandscapeAspect = State(initialValue: Self.phoneLandscapeAspect(for: screen))
        _duoStatusColumnClearance = State(initialValue: (duoAspect ?? 0) > 1 ? 40 : 0)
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
            Haptics.selection()
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                tabManager.setEssential(tab, !tab.isEssential)
            }
        }
    }

    // MARK: - Space Slide

    private static let spaceSlideAnimation = Animation.spring(response: 0.28, dampingFraction: 0.88)

    /// Position across [ Private | Tabs | Groups ]: the Groups grid and an open Tab Group share the third slot.
    private func slideOrdinal(_ target: TabSpace, groupsGrid: Bool) -> Int {
        if groupsGrid || target.groupID != nil { return 2 }
        return target == .privateTabs ? 0 : 1
    }

    /// Identity of the page being shown; a change slides the old page out and the new one in.
    private var spaceSlideKey: String {
        if isShowingGroupsGrid { return "groups" }
        switch space {
        case .privateTabs: return "private"
        case .regular: return "tabs"
        case .group(let id): return "group-\(id.uuidString)"
        }
    }

    /// Insertion and removal both follow `spaceSlideDirection`, like paging between browser tabs.
    private var spaceSlideTransition: AnyTransition {
        let forward = spaceSlideDirection > 0
        return .asymmetric(insertion: .move(edge: forward ? .trailing : .leading),
                           removal: .move(edge: forward ? .leading : .trailing))
    }

    /// Runs `change` animated as a directional slide. A removed page keeps the transition it last rendered with,
    /// so when the direction flips the outgoing page is re-rendered with the new direction first (one runloop
    /// later the switch happens), otherwise it would slide out the wrong way.
    private func slideSpace(direction: CGFloat, _ change: @escaping () -> Void, then afterward: (() -> Void)? = nil) {
        let apply = {
            withAnimation(Self.spaceSlideAnimation) { change() }
            afterward?()
        }
        if direction != spaceSlideDirection {
            spaceSlideDirection = direction
            DispatchQueue.main.async(execute: apply)
        } else {
            apply()
        }
    }

    /// `direction` overrides the computed one (the swipe gesture passes the finger's direction).
    private func showGroupsGrid(direction: CGFloat? = nil) {
        if tabManager.activeTab.isDisappearing { tabManager.discardDisappearingTabs(keepingSplitPair: true) }
        finishDrag()
        selectedIDs = []
        isSearching = false
        isSelecting = false
        guard !isShowingGroupsGrid else { return }
        Haptics.selection()
        let from = slideOrdinal(space, groupsGrid: false)
        // From inside a Tab Group, the Groups grid is "back out" (left) unless a swipe says otherwise.
        let resolved = direction ?? (from < 2 ? 1 : -1)
        slideSpace(direction: resolved) {
            isShowingGroupsGrid = true
        }
    }

    private func switchSpace(_ newSpace: TabSpace, direction: CGFloat? = nil) {
        guard newSpace != space || isShowingGroupsGrid else { return }
        Haptics.selection()
        if tabManager.activeTab.isDisappearing { tabManager.discardDisappearingTabs(keepingSplitPair: true) }
        finishDrag()
        selectedIDs = []
        if newSpace != .privateTabs { lastNonPrivateSpace = newSpace }
        if let groupID = newSpace.groupID { lastGroupID = groupID }
        let from = slideOrdinal(space, groupsGrid: isShowingGroupsGrid)
        let to = slideOrdinal(newSpace, groupsGrid: false)
        // Same slot (Groups grid → a group, group → group): opening goes forward.
        let resolved = direction ?? (to < from ? -1 : 1)
        slideSpace(direction: resolved, {
            isShowingGroupsGrid = false
            space = newSpace
        }, then: {
            if newSpace == .privateTabs && hidePrivateContent {
                onUnlockPrivate?()
            }
        })
    }

    private var activeSwitcherSegment: Int {
        if isShowingGroupsGrid || space.groupID != nil { return 2 }
        if space == .privateTabs { return 0 }
        return 1
    }

    private func switchToSegment(_ segment: Int) {
        switch segment {
        case 0:
            switchSpace(.privateTabs)
        case 1:
            switchSpace(.regular)
        default:
            showGroupsGrid()
        }
    }

    private var tabSpaceSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .onEnded { value in
                handleTabSpaceSwipe(startLocation: value.startLocation, translation: value.translation)
            }
    }

    /// Standard horizontal paging across [ Private | Tabs | Groups ]: swipe left goes right, swipe right goes left.
    private func handleTabSpaceSwipe(startLocation: CGPoint, translation: CGSize) {
        guard !isSearching, !isSelecting, draggingTabID == nil, !pillDragActive else { return }
        // The Private | N Tabs | Groups pill has its own scrubber: a drag that starts on the pill must not
        // also switch the space in the root gesture (Groups → Tabs used to overshoot to Private).
        guard !pillGeometry.frame.contains(startLocation) else { return }
        // A left swipe on a tab card closes that card; it must not also page to the next space.
        guard !cardSwipe.claimsCurrentDrag else { return }
        let dx = translation.width
        let dy = translation.height
        guard abs(dx) > abs(dy) * 1.35, abs(dx) >= 55 else { return }

        // Swipe left pages right (content slides in from the trailing edge), swipe right pages left.
        let direction: CGFloat = dx < 0 ? 1 : -1

        if isShowingGroupsGrid {
            if dx > 0 {
                switchSpace(.regular, direction: direction)
            }
            return
        }

        switch space {
        case .regular:
            if dx < 0 {
                showGroupsGrid(direction: direction)
            } else {
                switchSpace(.privateTabs, direction: direction)
            }
        case .privateTabs:
            if dx < 0 {
                switchSpace(.regular, direction: direction)
            }
        case .group:
            if dx > 0 {
                switchSpace(.regular, direction: direction)
            } else {
                showGroupsGrid(direction: direction)
            }
        }
    }

    /// ✓ (Done): back to the browser, on the shown space (a new tab when it's empty), like Safari.
    private func done() {
        if isShowingGroupsGrid {
            dismiss()
            return
        }
        if tabManager.activeTab.space != space {
            tabManager.switchToSpace(space)
        }
        dismiss()
    }

    /// Closes a tab from its card / chip and, when it went to Recently Closed (never Private or Disappearing tabs),
    /// offers Undo for 5 seconds.
    private func closeWithUndo(_ tab: BrowserTab) {
        let previous = tabManager.lastClosedTab?.id
        tabManager.closeTab(tab)
        guard let closed = tabManager.lastClosedTab, closed.id != previous else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { undoClosedTab = closed }
        let id = closed.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if undoClosedTab?.id == id { withAnimation(.easeIn(duration: 0.2)) { undoClosedTab = nil } }
        }
    }

    private func undoCloseTab() {
        guard let closed = undoClosedTab else { return }
        Haptics.light()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            undoClosedTab = nil
            tabManager.reopenClosedTab(id: closed.id)
        }
    }

    /// "Title" or the domain, shortened for menus and the Undo toast.
    private static func closedTabLabel(_ closed: BrowserTabManager.ClosedTab, limit: Int = 32) -> String {
        let title = closed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = closed.url.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        let text = title.isEmpty || title.count > limit ? (host ?? closed.url.absoluteString) : title
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    private func undoCloseToast(_ closed: BrowserTabManager.ClosedTab) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "xmark.square")
                .foregroundColor(.secondary)
            Text(verbatim: "Closed \(Self.closedTabLabel(closed, limit: 24))")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: undoCloseTab) {
                Text("Undo").font(.subheadline.weight(.bold))
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .accessibilityIdentifier("UndoCloseTabButton")
            Button {
                withAnimation(.easeIn(duration: 0.2)) { undoClosedTab = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .liquidGlass(.capsule, interactive: false)
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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
                                Haptics.light()
                                tabManager.selectTab(tab)
                                dismiss()
                            },
                            onUnpin: {
                                Haptics.selection()
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                    tabManager.setEssential(tab, false)
                                }
                            },
                            onClose: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                    closeWithUndo(tab)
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

    /// The page for the shown space. It slides as one unit, so the Private Browsing Lock card rides along with the
    /// locked Private page.
    private var spacePage: some View {
        ZStack {
            if isShowingGroupsGrid {
                if tabManager.tabGroups.isEmpty {
                    emptyGroupsState
                } else {
                    tabGroupsGrid
                }
            } else if visibleTabs.isEmpty {
                emptyState
            } else if isSearching && !trimmedQuery.isEmpty && gridTabs.isEmpty {
                noResults
            } else {
                grid
                    .blur(radius: isSearchDimmed ? 22 : 0)
                    .allowsHitTesting(!isSearchDimmed)
            }

            if !isShowingGroupsGrid && space == .privateTabs && hidePrivateContent && !visibleTabs.isEmpty {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var body: some View {
        ZStack {
            background.ignoresSafeArea()

            // Private / Tabs / Tab Groups pages slide horizontally (keyed by the shown page) instead of swapping in
            // place. The clip is horizontal only, so cards still scroll under the floating top/bottom glass.
            ZStack {
                spacePage
                    .id(spaceSlideKey)
                    .transition(spaceSlideTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { updateDuoLayout(proxy) }
                        .onChange(of: proxy.size) { _ in updateDuoLayout(proxy) }
                }
            )
            .clipShape(HorizontalClip())

            if isSearchDimmed && !isShowingGroupsGrid {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { endSearch() }
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(tabSpaceSwipeGesture)
        .onAppear {
            if space == .privateTabs && hidePrivateContent {
                onUnlockPrivate?()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !isSearching {
                topBar
                    .padding(.top, duoTopExtra)
                    .padding(.leading, duoLeadingExtra)
                    .padding(.trailing, duoTrailingExtra)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Floating glass controls: the grid scrolls underneath them (no toolbar band). The Search Tabs bar rides
        // the keyboard, since a bottom safe-area inset follows it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if let undoClosedTab, !isSearching, !isSelecting {
                    undoCloseToast(undoClosedTab)
                }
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
            .padding(.bottom, duoBottomExtra)
            .padding(.leading, duoLeadingExtra)
            .padding(.trailing, duoTrailingExtra)
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlass(.capsule, interactive: false)
                    .padding(.top, 70 + duoTopExtra)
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
                Haptics.medium()
                withAnimation { tabManager.closeAll(in: space) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .compatTextFieldAlert(
            "Rename Tab Group",
            isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil } }
            ),
            fields: [CompatAlertTextField(placeholder: "Name", text: $renameGroupText)],
            onCancel: { renamingGroup = nil },
            confirmTitle: "Save",
            onConfirm: {
                if let group = renamingGroup {
                    tabManager.renameTabGroup(group.id, to: renameGroupText)
                }
                renamingGroup = nil
            }
        )
        .confirmationDialog(
            "Delete “\(deletingGroup?.name ?? "")”?",
            isPresented: Binding(
                get: { deletingGroup != nil },
                set: { if !$0 { deletingGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Tab Group", role: .destructive) {
                if let group = deletingGroup {
                    Haptics.medium()
                    let wasActiveSpace = (space == .group(group.id))
                    tabManager.deleteTabGroup(group.id)
                    if wasActiveSpace {
                        if tabManager.tabGroups.isEmpty {
                            switchSpace(.regular)
                        } else {
                            showGroupsGrid()
                        }
                    }
                }
                deletingGroup = nil
            }
            Button("Cancel", role: .cancel) { deletingGroup = nil }
        } message: {
            Text("All tabs in this Tab Group will be closed.")
        }
        .newTabGroupAlert(isPresented: $showNewGroup) { name in
            let moving = newGroupMovesSelection
                ? tabManager.tabs.filter { selectedIDs.contains($0.id) && !$0.isPrivate }
                : []
            let group = tabManager.createTabGroup(named: name, moving: moving)
            Haptics.success()
            newGroupMovesSelection = false
            endSelecting()
            switchSpace(.group(group.id))
        }
        .onChange(of: tabManager.tabGroups) { groups in
            // A deleted group falls back to the Groups grid (or ungrouped tabs if none remain).
            if let id = space.groupID, !groups.contains(where: { $0.id == id }) {
                if groups.isEmpty { switchSpace(.regular) } else { showGroupsGrid() }
            }
            if let id = lastNonPrivateSpace.groupID, !groups.contains(where: { $0.id == id }) { lastNonPrivateSpace = .regular }
        }
        .alert(CloseAllTabsAndClearData.title, isPresented: $showCloseAllAndClearConfirmation) {
            Button(CloseAllTabsAndClearData.confirmTitle, role: .destructive) {
                Haptics.warning()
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
        let showsTopics = organizeMode == .topics && !isSearching
        let reorderable = !isSearching && !isSelecting && !showsTopics
        // Computed once per grid render, and skipped when cards aren't reorderable (topics sections pass
        // `reorderable: false`): `committedGridTabs` re-filters every tab, so doing it inside each topic
        // section's grid made topics mode O(sections × tabs).
        let committedOrder = reorderable ? committedGridTabs.map(\.id) : []
        return GeometryReader { viewport in
        ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 0) {
                if tabsStartFromBottom { Spacer(minLength: 0) }
                if !essentialTabs.isEmpty && !isSelecting {
                    essentialsBar
                        .padding(.top, 4)
                }
                if space.groupID != nil && !isSearching {
                    HStack {
                        Text(tabManager.title(of: space))
                            .font(.system(size: 22, weight: .bold))
                        Spacer()
                    }
                    .padding(.leading, (tabLayout == .grid4 ? 14 : 22) + duoLeadingExtra)
                    .padding(.trailing, (tabLayout == .grid4 ? 14 : 22) + duoTrailingExtra)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                }
                Group {
                    if showsTopics {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(topicSections, id: \.title) { section in
                                Text(section.title)
                                    .font(.system(size: 20, weight: .bold))
                                    .padding(.leading, 4)
                                cardGrid(section.tabs, reorderable: false, committedOrder: [])
                            }
                        }
                    } else {
                        cardGrid(gridTabs, reorderable: reorderable, committedOrder: committedOrder)
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: tabLayoutRaw)
                .padding(.leading, gridSidePadding + duoLeadingExtra)
                .padding(.trailing, gridSidePadding + duoTrailingExtra)
                .padding(.top, isDuoInner ? 14 : 8)
                // Extra room under the last row so a thumb can comfortably swipe-left-to-close it above the toolbar.
                .padding(.bottom, Self.gridBottomPadding)
                // Bottom anchor: entering a space whose tabs don't include the active tab (e.g. Private → Tabs) lands
                // here, like the switcher's initial open, instead of at the top of the list.
                Color.clear
                    .frame(height: 1)
                    .id(Self.gridBottomAnchorID)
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
                // Each page is keyed by its space, so this runs on the initial open AND on every space switch.
                // Scroll synchronously (before the first frame, so no flash at the top), then once more after the
                // lazy grid has laid out its rows. Never while searching: results reappearing must not yank.
                scrollToInitialPosition(scroller)
                DispatchQueue.main.async { scrollToInitialPosition(scroller) }
            }
            .onDisappear { finishDrag() }
        }
        }
    }

    /// Bottom inset inside the grid/list (was 24; +40 for thumb room on the last row).
    private static let gridBottomPadding: CGFloat = 64
    private static let gridBottomAnchorID = "tab-switcher-grid-bottom"

    /// The active tab when it's on this page; otherwise the bottom of the list.
    private func scrollToInitialPosition(_ scroller: ScrollViewProxy) {
        guard !isSearching else { return }
        let activeID = tabManager.activeTabID
        if gridTabs.contains(where: { $0.id == activeID }) {
            scroller.scrollTo(activeID, anchor: tabsStartFromBottom ? .bottom : .center)
        } else {
            scroller.scrollTo(Self.gridBottomAnchorID, anchor: .bottom)
        }
    }

    /// Add / Remove from Favorites for a card's long-press menu. Nil for Private and Disappearing tabs (their sites
    /// must never land in persistent Favorites); the card itself also hides it for blank / Start Page tabs.
    private func favoriteToggle(for tab: BrowserTab) -> TabFavoriteToggle? {
        guard !tab.isPrivate, !tab.isDisappearing else { return nil }
        let manager = bookmarksManager
        return TabFavoriteToggle(
            isFavorite: { manager.isBookmarked($0) },
            toggle: { title, urlString in
                let adding = !manager.isBookmarked(urlString)
                manager.toggleBookmark(title: title, urlString: urlString)
                if adding { Haptics.success() } else { Haptics.light() }
            }
        )
    }

    private func cardGrid(_ tabs: [BrowserTab], reorderable: Bool, committedOrder: [UUID]) -> some View {
        // Start Page cards draw the first Favorites; read once per grid (a prefix of an in-memory array).
        let favorites = Array(bookmarksManager.bookmarks.prefix(8))
        return LazyVGrid(columns: columns, spacing: tabLayout.rowSpacing) {
            ForEach(tabs, id: \.id) { tab in
                TabCardView(
                    tab: tab,
                    layout: tabLayout,
                    previewAspectRatio: cardAspectRatio,
                    thumbnailMaxPixelSize: cardThumbnailMaxPixelSize,
                    isActive: tab.id == tabManager.activeTabID,
                    hideContent: tab.isPrivate && hidePrivateContent,
                    selection: isSelecting ? selectedIDs.contains(tab.id) : nil,
                    onSelect: {
                        if isSelecting {
                            Haptics.selection()
                            if selectedIDs.contains(tab.id) { selectedIDs.remove(tab.id) } else { selectedIDs.insert(tab.id) }
                        } else {
                            Haptics.light()
                            tabManager.selectTab(tab)
                            dismiss()
                        }
                    },
                    onClose: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            selectedIDs.remove(tab.id)
                            closeWithUndo(tab)
                        }
                    },
                    onToggleEssential: essentialToggle(for: tab),
                    isPairedInSplit: tabManager.isInSplitPair(tab.id),
                    onPairInSplit: isSelecting ? nil : splitPairing(for: tab),
                    onOpenInDisappearing: { url in
                        tabManager.openInDisappearingTab(url)
                        dismiss()
                    },
                    onDuplicate: isSelecting ? nil : {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            _ = tabManager.duplicateTab(tab)
                        }
                    },
                    onDragStart: reorderable ? {
                        // A previous drag that ended outside the grid still has its preview: keep it.
                        commitPendingReorder()
                        draggingTabID = tab.id
                        return NSItemProvider(object: tab.id.uuidString as NSString)
                    } : nil,
                    moveMenu: tab.isPrivate ? nil : AnyView(moveMenuItems(for: [tab])),
                    favoriteToggle: isSelecting ? nil : favoriteToggle(for: tab),
                    swipeCoordinator: cardSwipe,
                    startPageFavorites: tab.showsFavoritesPage && tab.urlString.isEmpty ? favorites : []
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

    // MARK: - Tab Groups Grid

    /// How far (pt) a pill scrub must travel past the right edge of `N Tabs` to reveal Groups.
    private static let pillGroupsOverscroll: CGFloat = 28

    /// Subtle one-line reminder of how to reach Groups now that the pill hides them at rest.
    private var groupsReachTip: some View {
        Text("Tip: Swipe left from Tabs or drag right past Tabs on the pill.")
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("GroupsReachTip")
    }

    private var tabGroupsGrid: some View {
        ScrollView {
            groupsReachTip
                .padding(.horizontal, gridSidePadding)
                .padding(.top, isDuoInner ? 10 : 4)
            LazyVGrid(columns: columns, spacing: tabLayout.rowSpacing) {
                ForEach(tabManager.tabGroups) { group in
                    let groupTabs = tabManager.tabs(in: .group(group.id))
                    TabGroupCardView(
                        group: group,
                        tabs: groupTabs,
                        layout: tabLayout,
                        previewAspectRatio: cardAspectRatio,
                        isActive: space == .group(group.id),
                        onOpen: { switchSpace(.group(group.id)) },
                        onRename: {
                            renameGroupText = group.name
                            renamingGroup = group
                        },
                        onDelete: { deletingGroup = group }
                    )
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: tabLayoutRaw)
            .padding(.leading, gridSidePadding + duoLeadingExtra)
            .padding(.trailing, gridSidePadding + duoTrailingExtra)
            .padding(.top, isDuoInner ? 14 : 8)
            .padding(.bottom, Self.gridBottomPadding)
        }
        .hidesTopScrollEdgeEffect()
    }

    private var emptyGroupsState: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 44, weight: .regular))
                .foregroundColor(.secondary)
            Text("No Tab Groups")
                .font(.title3.weight(.semibold))
            Text("Group related tabs together to keep your browsing organized.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button {
                newGroupMovesSelection = false
                showNewGroup = true
            } label: {
                Label("New Tab Group", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
            groupsReachTip
                .padding(.horizontal, 32)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        } else if isShowingGroupsGrid {
            GlassContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Text("Tab Groups")
                        .font(.title3.weight(.bold))
                        .padding(.leading, 4)

                    Spacer(minLength: 0)

                    organizeMenu

                    Button {
                        newGroupMovesSelection = false
                        showNewGroup = true
                    } label: {
                        glassCircleLabel("folder.badge.plus", size: 18, weight: .medium)
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.circle)
                    .accessibilityLabel("New Tab Group")
                    .accessibilityIdentifier("NewTabGroupButton")
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 10)
        } else if space.groupID != nil {
            GlassContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button(action: { showGroupsGrid() }) {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("Groups")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .padding(.horizontal, 14)
                        .frame(height: Self.circleSize)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.capsule)
                    .accessibilityLabel("Back to Tab Groups")
                    .accessibilityIdentifier("BackToGroupsButton")

                    Spacer(minLength: 0)

                    Button(action: startSearch) {
                        glassCircleLabel("magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.circle)
                    .accessibilityLabel("Search Tabs")
                    .accessibilityIdentifier("SearchTabsButton")

                    moreMenu
                }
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

                    Button {
                        tabManager.addDisappearingTab()
                        dismiss()
                    } label: {
                        Image(systemName: "hourglass")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.orange)
                            .frame(width: Self.circleSize, height: Self.circleSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.circle)
                    .accessibilityLabel("New Disappearing Tab")
                    .accessibilityIdentifier("NewDisappearingTabButton")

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
        let duplicateCount = tabManager.duplicateTabs(in: space).count
        return Menu {
            Section {
                Button {
                    tabManager.addDisappearingTab()
                    dismiss()
                } label: {
                    Label("New Disappearing Tab", systemImage: "hourglass")
                }
                Button(action: { showGroupsGrid() }) {
                    Label("Tab Groups", systemImage: "square.stack.3d.up")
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
                Button {
                    Haptics.medium()
                    let closed = withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        tabManager.closeDuplicateTabs(in: space)
                    }
                    if closed > 0 { showToast(closed == 1 ? "Closed 1 Duplicate" : "Closed \(closed) Duplicates") }
                } label: {
                    Label(duplicateCount > 0 ? "Close \(duplicateCount) Duplicate\(duplicateCount == 1 ? "" : "s")"
                                             : "Close Duplicates",
                          systemImage: "square.on.square.squareshape.controlhandles")
                }
                .disabled(duplicateCount == 0)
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

    /// `+` long-press: Reopen Last Closed Tab and the Recently Closed list (hidden while nothing was closed).
    @ViewBuilder
    private var recentlyClosedMenuItems: some View {
        if let last = tabManager.lastClosedTab {
            Section {
                Button {
                    Haptics.light()
                    undoClosedTab = nil
                    tabManager.reopenLastClosedTab()
                    dismiss()
                } label: {
                    Label("Reopen \u{201C}\(Self.closedTabLabel(last, limit: 28))\u{201D}", systemImage: "arrow.uturn.backward")
                }
                .accessibilityLabel("Reopen Last Closed Tab")
                .accessibilityIdentifier("ReopenLastClosedTabButton")
                if !tabManager.recentlyClosedTabs.isEmpty {
                    Menu {
                        ForEach(tabManager.recentlyClosedTabs.reversed()) { closed in
                            Button {
                                Haptics.light()
                                if undoClosedTab?.id == closed.id { undoClosedTab = nil }
                                tabManager.reopenClosedTab(id: closed.id)
                                dismiss()
                            } label: {
                                Label(Self.closedTabLabel(closed, limit: 40), systemImage: "globe")
                            }
                        }
                    } label: {
                        Label("Recently Closed", systemImage: "clock.arrow.circlepath")
                    }
                }
            }
        }
    }

    // MARK: - Bottom toolbar

    private var bottomToolbar: some View {
        GlassContainer(spacing: 14) {
            HStack(spacing: 10) {
                if isShowingGroupsGrid {
                    Button {
                        newGroupMovesSelection = false
                        showNewGroup = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundColor(.primary)
                            .frame(width: 50, height: 50)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liquidGlass(.circle)
                    .accessibilityLabel("New Tab Group")
                    .accessibilityIdentifier("NewTabGroupBottomButton")
                } else {
                    Menu {
                        Button {
                            Haptics.light()
                            tabManager.addTabFromUser(isPrivate: isPrivateSpace, groupID: space.groupID)
                            dismiss()
                        } label: {
                            Label("New Tab", systemImage: "plus.square")
                        }
                        Button {
                            Haptics.light()
                            tabManager.addTabFromUser(isPrivate: true)
                            dismiss()
                        } label: {
                            Label("New Private Tab", systemImage: "hand.raised")
                        }
                        Button {
                            Haptics.light()
                            tabManager.addDisappearingTab()
                            dismiss()
                        } label: {
                            Label("New Disappearing Tab", systemImage: "hourglass")
                        }
                        recentlyClosedMenuItems
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundColor(.primary)
                            .frame(width: 50, height: 50)
                            .contentShape(Circle())
                    } primaryAction: {
                        Haptics.light()
                        tabManager.addTabFromUser(isPrivate: isPrivateSpace, groupID: space.groupID)
                        dismiss()
                    }
                    .compatFixedMenuOrder()
                    .liquidGlass(.circle)
                    .accessibilityLabel(isPrivateSpace ? "New Private Tab" : "New Tab")
                    .accessibilityHint("Press and hold for Private or Disappearing Tab, or to reopen closed tabs")
                    .accessibilityIdentifier("NewTabButton")
                }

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

    /// Liquid Glass pill: `Private | N Tabs` at rest; the third `Groups` (or active group name) segment only appears
    /// while Tab Groups are on screen. Tap any segment to switch, or drag across the pill to scrub between spaces with
    /// haptics; dragging past the right edge of `N Tabs` reveals Groups.
    private var groupSwitcher: some View {
        let showingGroups = isShowingGroupsGrid || space.groupID != nil
        let groupsLabel: String = {
            if !isShowingGroupsGrid, let id = space.groupID, let g = tabManager.tabGroups.first(where: { $0.id == id }) {
                return g.name
            }
            return "Groups"
        }()

        return HStack(spacing: 0) {
            Button {
                switchSpace(.privateTabs)
            } label: {
                segmentLabel(0, selected: !isShowingGroupsGrid && space == .privateTabs) {
                    Text("Private")
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Private")
            .accessibilityAddTraits(!isShowingGroupsGrid && space == .privateTabs ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("PrivateSegment")

            Button {
                switchSpace(.regular)
            } label: {
                segmentLabel(1, selected: !isShowingGroupsGrid && space == .regular) {
                    Text(tabManager.title(of: .regular))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tabManager.title(of: .regular))
            .accessibilityAddTraits(!isShowingGroupsGrid && space == .regular ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("TabsSegment")

            if showingGroups {
                Button {
                    showGroupsGrid()
                } label: {
                    segmentLabel(2, selected: true) {
                        Text(groupsLabel)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(groupsLabel)
                .accessibilityAddTraits([.isButton, .isSelected])
                .accessibilityHint("Tap to view Tab Groups")
                .accessibilityIdentifier("GroupsSegment")
                // Fade + slight grow from the Tabs side, inside the glass. (A `.move(edge: .trailing)` slid the label
                // in from outside the pill and offset the selection indicator on top of its own slide.)
                .transition(.opacity.combined(with: .scale(scale: 0.88, anchor: .leading)))
            }
        }
        // One persistent selection capsule that glides between the segments' frames. It is never inserted or
        // removed, so it can't cross-fade or ride the third segment's insertion transition.
        .background(
            selectionIndicator
                .matchedGeometryEffect(id: activeSwitcherSegment, in: groupSelection, properties: .frame,
                                       isSource: false)
        )
        .padding(4)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { pillGeometry.frame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { pillGeometry.frame = $0 }
            }
        )
        .liquidGlass(.capsule)
        // Same spring as the page slide (the state changes already run inside it): pill, glass and indicator move as
        // one. The old `.easeInOut(0.22)` here overrode the slide's spring for the contents only, so the contents
        // and indicator raced ahead of the glass capsule and the page.
        .animation(Self.spaceSlideAnimation, value: showingGroups)
        .simultaneousGesture(
            // Global space: the pill re-centers as it grows/shrinks, so a pill-local x would jump under a still finger.
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { value in
                    // Latch ownership for the whole drag: the pill resizes as its label changes (e.g. a group name
                    // to "N Tabs"), which moves its frame away from where the drag began.
                    if !pillDragActive { pillDragActive = true }
                    handlePillScrub(at: value.location.x)
                }
                .onEnded { _ in
                    switcherDragSegment = nil
                    pillScrubLatched = false
                    // Let the root swipe's onEnded for this same touch see that the drag belonged to the pill.
                    DispatchQueue.main.async { pillDragActive = false }
                }
        )
        .accessibilityIdentifier("TabGroupSwitcher")
    }

    private func segmentLabel<L: View>(_ index: Int, selected: Bool, @ViewBuilder label: () -> L) -> some View {
        label()
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: 88)
            .foregroundColor(selected ? .primary : .secondary)
            .padding(.horizontal, 12)
            .frame(height: 40)
            // Geometry source for the shared selection indicator, and the hit-test frame for the pill scrubber.
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { pillGeometry.segmentFrames[index] = geo.frame(in: .global) }
                        .onChange(of: geo.frame(in: .global)) { pillGeometry.segmentFrames[index] = $0 }
                        .onDisappear { pillGeometry.segmentFrames[index] = nil }
                }
                .matchedGeometryEffect(id: index, in: groupSelection, properties: .frame, isSource: true)
            )
            .contentShape(Capsule())
    }

    private var selectionIndicator: some View {
        Capsule()
            .fill(segmentFill)
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
            .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 1)
    }

    /// Scrubs the pill to the segment under the finger (global x), hit-tested against the segments' real frames
    /// (not equal thirds: "Private", "N Tabs" and a group name have different widths).
    private func handlePillScrub(at x: CGFloat) {
        guard !pillScrubLatched else { return }
        let frames = pillGeometry.segmentFrames
        guard let tabsFrame = frames[1], let privateFrame = frames[0] else { return }
        let showingGroups = isShowingGroupsGrid || space.groupID != nil
        let current = switcherDragSegment ?? activeSwitcherSegment

        if !showingGroups && x > tabsFrame.maxX + 4 + Self.pillGroupsOverscroll {
            // Overscroll past `N Tabs` reveals Groups (showGroupsGrid fires the selection haptic once), then latch:
            // the pill grows and re-centers, so this finger position must not be re-mapped onto the 3-segment layout.
            switcherDragSegment = 2
            pillScrubLatched = true
            showGroupsGrid()
            return
        }

        let ordered = (0..<(showingGroups ? 3 : 2)).compactMap { i in frames[i].map { (i, $0) } }
        var target: Int
        if x <= privateFrame.minX {
            target = 0
        } else if let hit = ordered.first(where: { x >= $0.1.minX && x < $0.1.maxX }) {
            target = hit.0
        } else {
            target = ordered.last?.0 ?? current
        }
        // Hysteresis: a finger resting on a boundary must be a few points into the neighbor before it switches, so
        // tremor doesn't flicker the page back and forth.
        if target != current, let frame = frames[target] {
            let hysteresis: CGFloat = 6
            if target > current && x < frame.minX + hysteresis && x <= frame.maxX { target = current }
            if target < current && x > frame.maxX - hysteresis && x >= frame.minX { target = current }
        }
        guard target != current else {
            switcherDragSegment = current
            return
        }
        switcherDragSegment = target
        // Leaving Groups for Tabs shrinks and re-centers the pill under the finger (the same x would now land on
        // Private): latch so this drag ends on Tabs.
        if (target == 2) != showingGroups { pillScrubLatched = true }
        switchToSegment(target)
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
/// Favorites actions handed to a tab card's long-press menu (keeps `TabCardView` free of `BookmarksManager`).
struct TabFavoriteToggle {
    let isFavorite: (String) -> Bool
    let toggle: (_ title: String, _ urlString: String) -> Void
}

private struct TabCardView: View {
    @ObservedObject var tab: BrowserTab
    @State private var diskImage: UIImage?
    var layout: TabLayout = .defaultLayout
    /// Preview width / height (the layout's own, or wider cards on iPhone Duo's inner display).
    var previewAspectRatio: CGFloat = TabLayout.defaultLayout.previewAspectRatio
    var thumbnailMaxPixelSize: CGFloat = TabLayout.defaultLayout.thumbnailMaxPixelSize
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
    var onOpenInDisappearing: ((URL) -> Void)? = nil
    /// Duplicate: a new copy of this tab right after it (the overview stays open); nil while selecting.
    var onDuplicate: (() -> Void)? = nil
    /// Long-press drag-to-reorder. Attached to the card underneath the X, so it never competes for the X's touch.
    var onDragStart: (() -> NSItemProvider)? = nil
    /// Move to Tab Group items for the context menu (nil for Private tabs).
    var moveMenu: AnyView? = nil
    /// Add / Remove from Favorites (nil in Select Tabs and for Private / Disappearing tabs).
    var favoriteToggle: TabFavoriteToggle? = nil
    /// Tells the switcher's root space-swipe that this card owns the current left swipe.
    fileprivate var swipeCoordinator: CardSwipeCoordinator? = nil
    /// The first Favorites, drawn in a Start Page tab's miniature preview (empty for other tabs).
    var startPageFavorites: [BookmarkItem] = []

    /// Live horizontal swipe-left to close; resets with a spring when the finger lifts or the gesture is cancelled.
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.3, dampingFraction: 0.82)))
    private var swipe = SwipeState()
    /// Where the card flies to once a swipe-left commits to closing it.
    @State private var dismissOffset: CGFloat = 0
    @State private var isClosing = false

    private struct SwipeState {
        /// Locked on the gesture's first change: true for a clean leftward swipe, false otherwise (scroll, right swipe).
        var isLeft: Bool?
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

    /// The page's web address when it can become a Favorite: a loaded http(s) page, not a blank / Start Page tab.
    private var favoritableURL: String? {
        guard !hideContent, !tab.isPrivate, !tab.isDisappearing, !tab.showsFavoritesPage,
              let scheme = URL(string: tab.urlString)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return tab.urlString
    }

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
            if let onDuplicate {
                Button(action: onDuplicate) {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }
            }
            if let moveMenu {
                Menu {
                    moveMenu
                } label: {
                    Label("Move to Tab Group", systemImage: "arrow.up.forward.square")
                }
            }
            if let favoriteToggle, let urlString = favoritableURL {
                let isFavorite = favoriteToggle.isFavorite(urlString)
                Button {
                    favoriteToggle.toggle(tab.title, urlString)
                } label: {
                    if isFavorite {
                        Label("Remove from Favorites", systemImage: "star.slash")
                    } else {
                        Label("Add to Favorites", systemImage: "star")
                    }
                }
            }
            if !hideContent, !tab.urlString.isEmpty {
                Button {
                    SecurePasteboard.copyLink(tab.urlString)
                } label: {
                    Label("Copy Link", systemImage: "link")
                }
                if let url = URL(string: tab.urlString), let onOpenInDisappearing {
                    Button { onOpenInDisappearing(url) } label: {
                        Label("Open in Disappearing Tab", systemImage: "hourglass")
                    }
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
        .opacity(isClosing ? 0 : 1 - min(abs(totalOffset) / 320, 0.7))
        .allowsHitTesting(!isClosing)
        // Release the root space-swipe as soon as this card's swipe ends or is cancelled (GestureState resets on both;
        // `onEnded` alone never fires for a cancelled drag, which would leave space switching blocked).
        .onChange(of: swipe.isLeft == true) { owning in
            guard let swipeCoordinator else { return }
            swipeCoordinator.cardSwipeActive = owning
            if !owning { swipeCoordinator.lastCardSwipeEnd = Date() }
        }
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
                    .fill(tab.isDisappearing ? Color.orange.opacity(0.08) : Color.clear)
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(tab.isDisappearing ? Color.orange.opacity(0.95) : (isActive ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.08)),
                                  style: tab.isDisappearing ? StrokeStyle(lineWidth: layout == .grid4 ? 1.8 : 2.2, dash: [6, 4]) : StrokeStyle(lineWidth: isActive ? (layout == .grid4 ? 2 : 2.5) : 0.5))
            )
            .overlay(alignment: .topLeading) {
                if tab.isDisappearing {
                    disappearingBadge
                } else if isPairedInSplit { duoBadge }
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
                Image(systemName: tab.isDisappearing ? "hourglass" : (tab.isPrivate ? "hand.raised.fill" : "safari"))
                    .font(.system(size: layout == .grid4 ? 10 : 15, weight: .semibold))
                    .foregroundColor(tab.isDisappearing ? .orange : .secondary)
            } else {
                SiteIconView(urlString: tab.urlString, title: tab.title, size: layout == .grid4 ? 12 : 20,
                             cornerRadius: layout == .grid4 ? 3 : 5, isPrivate: tab.isPrivate, isDisappearing: tab.isDisappearing)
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
                .foregroundColor(tab.isDisappearing ? .orange : .primary)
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
            .background(Circle().fill(Color.black.opacity(0.62)))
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
        Haptics.rigid()
        onClose()
    }

    /// Horizontal swipe-left to close (works for every card, including the bottom row, since it never fights the
    /// vertical scroll). Vertical drags (scrolling) and rightward drags (space switching) are ignored.
    private var swipeGesture: some Gesture {
        // Global space: the card moves with the finger, so local translations would feed back and jitter.
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($swipe) { value, state, _ in
                if state.isLeft == nil {
                    let w = value.translation.width, h = value.translation.height
                    state.isLeft = w < 0 && abs(w) > abs(h) * 1.25
                }
                state.dx = state.isLeft == true ? min(0, value.translation.width) : 0
            }
            .onEnded { value in
                let w = value.translation.width, h = value.translation.height
                guard !isClosing, w < 0, abs(w) > abs(h) * 1.25 else { return }
                let predicted = value.predictedEndTranslation.width
                let commits = w < -75 || (predicted < -170 && w < -24)
                guard commits else { return } // the gesture state springs back on its own
                swipeClose(from: min(0, w))
            }
    }

    private func swipeClose(from liveOffset: CGFloat) {
        // Hand the finger's offset over to `dismissOffset` without a jump (the live GestureState resets to 0 as the
        // finger lifts), then fly the card off to the left while it fades.
        // One crisp click as the swipe commits past the close threshold (never per drag frame).
        Haptics.rigid()
        var handoff = Transaction()
        handoff.disablesAnimations = true
        withTransaction(handoff) { dismissOffset = liveOffset }
        withAnimation(.easeOut(duration: 0.16)) {
            dismissOffset = -500
            isClosing = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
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

    /// Prominent orange capsule badge for Disappearing Tabs (mirrors `duoBadge`).
    private var disappearingBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "hourglass")
                .font(.system(size: layout == .grid4 ? 7 : 10, weight: .bold))
            if layout != .grid4 {
                Text("Temp")
                    .font(.system(size: 11, weight: .bold))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, layout == .grid4 ? 5 : 8)
        .padding(.vertical, layout == .grid4 ? 3 : 4)
        .background(Capsule().fill(Color.orange))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
        .shadow(color: Color.orange.opacity(0.32), radius: 4, x: 0, y: 1)
        .fixedSize()
        .padding(layout == .grid4 ? 5 : 9)
        .accessibilityLabel("Disappearing Tab")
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
            .aspectRatio(previewAspectRatio, contentMode: .fit)
            .overlay { previewContent }
            .task(id: "\(tab.id)-\(tab.snapshotVersion)-\(tab.snapshot == nil)-\(layout.rawValue)-\(thumbnailMaxPixelSize)") {
                let maxPixelSize = thumbnailMaxPixelSize
                diskImage = tab.snapshot == nil ? tab.cachedCardThumbnail(maxPixelSize: maxPixelSize) : nil
                let image = await tab.cardThumbnail(maxPixelSize: maxPixelSize)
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
            // A Start Page tab: a miniature of the real Start Page (backdrop, Favorites, search pill).
            StartPageMiniPreview(isPrivate: tab.isPrivate, favorites: startPageFavorites)
        } else if let snapshot = tab.snapshot ?? diskImage ?? tab.cachedCardThumbnail() {
            let snapshotAspect = snapshot.size.height > 0 ? snapshot.size.width / snapshot.size.height : 0
            // Landscape snapshot in a narrower card (or wide Split View pane): fit the full width pinned to the top
            // over the page's background color, like Safari, instead of cropping off the right half.
            if snapshotAspect > previewAspectRatio + 0.05 {
                let fill = tab.pageBackgroundColor.map(Color.init) ?? Color(.systemBackground)
                fill.overlay(alignment: .top) {
                    Image(uiImage: snapshot)
                        .resizable()
                        .scaledToFit()
                }
            } else {
                // Pinned to the page's top-leading corner, like Safari: `Color.clear` takes the card's exact size and
                // the fill overflows below (tall pages). A flexible `.frame(alignment: .top)` grows to the fill's size
                // and ends up centred, cutting off the page's header on cards narrower than the screen (iPhone Duo's
                // cover display).
                Color.clear.overlay(alignment: .topLeading) {
                    Image(uiImage: snapshot)
                        .resizable()
                        .scaledToFill()
                }
            }
        } else {
            VStack(spacing: layout == .grid4 ? 4 : 8) {
                SiteIconView(urlString: tab.urlString, title: tab.title, size: layout == .grid4 ? 28 : 56,
                             isPrivate: tab.isPrivate, isDisappearing: tab.isDisappearing)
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

    /// Longest side of a card's downsampled thumbnail. Page previews are about twice as tall as wide, so this is
    /// roughly twice the card's width in pixels. Full-width stacked cards need the whole saved preview.
    var thumbnailMaxPixelSize: CGFloat {
        switch self {
        case .stacked: return 2000
        case .grid2: return 1200
        case .grid4: return 600
        }
    }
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

// MARK: - Tab Group Card View

private struct TabGroupCardView: View {
    let group: TabGroup
    let tabs: [BrowserTab]
    var layout: TabLayout = .defaultLayout
    /// Preview width / height (the layout's own, or wider cards on iPhone Duo's inner display).
    var previewAspectRatio: CGFloat = TabLayout.defaultLayout.previewAspectRatio
    let isActive: Bool
    let onOpen: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    private var cornerRadius: CGFloat {
        switch layout {
        case .grid4: return 14
        case .grid2: return 24
        case .stacked: return 28
        }
    }

    private var countLabel: String {
        tabs.count == 1 ? "1 Tab" : "\(tabs.count) Tabs"
    }

    var body: some View {
        VStack(spacing: layout == .grid4 ? 5 : 9) {
            preview
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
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

            HStack(spacing: layout == .grid4 ? 4 : 6) {
                Image(systemName: "square.on.square")
                    .font(.system(size: layout == .grid4 ? 10 : 13, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text(group.name)
                    .font(.system(size: layout == .grid4 ? 11 : 15, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if layout != .grid4 {
                    Spacer(minLength: 4)
                    Text(countLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .contextMenu {
            Button(action: onRename) {
                Label("Rename", systemImage: "pencil")
            }
            Button(role: .destructive, action: onDelete) {
                Label("Delete Tab Group", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(group.name), \(countLabel)")
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Rename", onRename)
        .accessibilityAction(named: "Delete Tab Group", onDelete)
    }

    private var preview: some View {
        Color(.tertiarySystemBackground)
            .aspectRatio(previewAspectRatio, contentMode: .fit)
            .overlay {
                if tabs.isEmpty {
                    VStack(spacing: layout == .grid4 ? 3 : 8) {
                        Image(systemName: "square.on.square")
                            .font(.system(size: layout == .grid4 ? 18 : 30, weight: .regular))
                            .foregroundColor(.secondary.opacity(0.6))
                        if layout != .grid4 {
                            Text("Empty Group")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } else if tabs.count == 1, let single = tabs.first {
                    TabGroupMiniTile(tab: single, compact: layout == .grid4)
                } else {
                    let previewTabs = Array(tabs.prefix(4))
                    let tileSpacing: CGFloat = layout == .grid4 ? 3 : 6
                    let tilePadding: CGFloat = layout == .grid4 ? 4 : 8
                    VStack(spacing: tileSpacing) {
                        HStack(spacing: tileSpacing) {
                            TabGroupMiniTile(tab: previewTabs[0], compact: true)
                            if previewTabs.count > 1 {
                                TabGroupMiniTile(tab: previewTabs[1], compact: true)
                            } else {
                                Color.clear
                            }
                        }
                        HStack(spacing: tileSpacing) {
                            if previewTabs.count > 2 {
                                TabGroupMiniTile(tab: previewTabs[2], compact: true)
                            } else {
                                Color(.quaternarySystemFill)
                                    .clipShape(RoundedRectangle(cornerRadius: layout == .grid4 ? 5 : 10, style: .continuous))
                            }
                            if previewTabs.count > 3 {
                                TabGroupMiniTile(tab: previewTabs[3], compact: true)
                            } else {
                                Color(.quaternarySystemFill)
                                    .clipShape(RoundedRectangle(cornerRadius: layout == .grid4 ? 5 : 10, style: .continuous))
                            }
                        }
                    }
                    .padding(tilePadding)
                }
            }
            .clipped()
    }
}

private struct TabGroupMiniTile: View {
    @ObservedObject var tab: BrowserTab
    let compact: Bool
    @State private var diskImage: UIImage?

    var body: some View {
        let radius: CGFloat = compact ? 8 : 12
        Color(.systemBackground)
            .overlay {
                if tab.showsFavoritesPage && tab.urlString.isEmpty {
                    StartPageMiniPreview(isPrivate: tab.isPrivate)
                } else if let snapshot = tab.snapshot ?? diskImage ?? tab.cachedCardThumbnail() {
                    Color.clear.overlay(alignment: .topLeading) {
                        Image(uiImage: snapshot)
                            .resizable()
                            .scaledToFill()
                    }
                } else {
                    // A Disappearing tab can be moved into a group: its favicon must stay out of the disk cache.
                    SiteIconView(urlString: tab.urlString, title: tab.title, size: compact ? 20 : 36,
                                 isPrivate: tab.isPrivate, isDisappearing: tab.isDisappearing)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
            )
            .task(id: "\(tab.id)-\(tab.snapshotVersion)-\(tab.snapshot == nil)-\(compact)") {
                let maxPixelSize = (compact ? TabLayout.grid4 : .grid2).thumbnailMaxPixelSize
                diskImage = tab.snapshot == nil ? tab.cachedCardThumbnail(maxPixelSize: maxPixelSize) : nil
                let image = await tab.cardThumbnail(maxPixelSize: maxPixelSize)
                if !Task.isCancelled { diskImage = image }
            }
            .onDisappear { diskImage = nil }
    }
}

/// Pill scrubber geometry, held by reference so GeometryReader writes don't invalidate `TabSwitcherView`.
private final class PillGeometry {
    var frame: CGRect = .zero
    /// Global frames of the Private / N Tabs / Groups segments, by index.
    var segmentFrames: [Int: CGRect] = [:]
}

/// Shared between the switcher's root space-swipe and the cards' swipe-left-to-close. A reference box written only
/// from gesture handlers (no re-renders): while a card owns a left swipe, the root swipe must not also page spaces.
/// Clips only the left/right edges (the space slide), leaving content free to scroll under the floating top bar and
/// bottom toolbar, which sit in the safe-area insets outside this view's frame.
private struct HorizontalClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: 0, dy: -10_000))
    }
}

private final class CardSwipeCoordinator {
    var cardSwipeActive = false
    var lastCardSwipeEnd: Date = .distantPast

    /// A card claimed the current drag, or just finished one (the two simultaneous `onEnded`s fire in any order).
    var claimsCurrentDrag: Bool {
        cardSwipeActive || Date().timeIntervalSince(lastCardSwipeEnd) < 0.35
    }
}
