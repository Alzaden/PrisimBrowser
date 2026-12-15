import SwiftUI
import UniformTypeIdentifiers

/// Safari-style tab overview: a two-column grid of tab cards with a bottom toolbar
/// (New Tab · Tabs/Private picker · Done).
struct TabSwitcherView: View {
    @ObservedObject var tabManager: BrowserTabManager
    /// When true (Face ID lock enabled and not yet unlocked), private tab previews and titles are hidden.
    var hidePrivateContent: Bool = false
    /// Triggers Face ID / passcode authentication for Private Browsing.
    var onUnlockPrivate: (() -> Void)? = nil
    /// "Close All Tabs & Clear Data" (confirmed first); hidden when nil.
    var onCloseAllAndClearData: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case regular = "Tabs"
        case privateTabs = "Private"
        var id: String { rawValue }
    }

    @State private var mode: Mode
    @State private var showCloseAllConfirmation = false
    @State private var showCloseAllAndClearConfirmation = false
    /// The tab card being dragged to a new position.
    @State private var draggingTabID: UUID?
    /// Where the dragged card currently sits while hovering other cards. Shown immediately but only committed to
    /// `BrowserTabManager` once, on drop (instead of reordering — and re-saving — the real tabs on every hover).
    @State private var pendingReorder: PendingTabReorder?
    /// Stacked (full-width list), 2 Columns (default) or 4 Columns; shared with Settings → Customization.
    @AppStorage(TabLayout.storageKey) private var tabLayoutRaw = TabLayout.defaultLayout.rawValue
    /// Settings → Tabs & Gestures → Tabs Start from Bottom: the grid sits against the toolbar (newest tabs within
    /// thumb reach) and opens scrolled to the bottom.
    @AppStorage(BrowsingPrefs.tabsStartFromBottomKey) private var tabsStartFromBottom = false
    @AppStorage(BrowsingPrefs.splitViewEnabledKey) private var splitViewEnabled = BrowsingPrefs.defaultSplitViewEnabled

    private var tabLayout: TabLayout { TabLayout(rawValue: tabLayoutRaw) ?? .defaultLayout }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: tabLayout.spacing), count: tabLayout.columnCount)
    }

    init(
        tabManager: BrowserTabManager,
        hidePrivateContent: Bool = false,
        onUnlockPrivate: (() -> Void)? = nil,
        onCloseAllAndClearData: (() async -> Void)? = nil
    ) {
        self.tabManager = tabManager
        self.hidePrivateContent = hidePrivateContent
        self.onUnlockPrivate = onUnlockPrivate
        self.onCloseAllAndClearData = onCloseAllAndClearData
        _mode = State(initialValue: tabManager.activeTab.isPrivate ? .privateTabs : .regular)
    }

    private var regularTabsLabel: String {
        let count = tabManager.tabs.filter { !$0.isPrivate }.count
        return count == 1 ? "1 Tab" : "\(count) Tabs"
    }

    private var visibleTabs: [BrowserTab] {
        tabManager.tabs.filter { $0.isPrivate == (mode == .privateTabs) }
    }

    /// Pinned regular tabs, shown in the Essentials bar instead of the grid.
    private var essentialTabs: [BrowserTab] {
        mode == .regular ? visibleTabs.filter(\.isEssential) : []
    }

    /// Grid cards in committed order (no pending drag preview applied).
    private var committedGridTabs: [BrowserTab] {
        mode == .regular ? visibleTabs.filter { !$0.isEssential } : visibleTabs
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

    /// "Pair in Split View": the tab joins the visible tab (same browsing mode) in Split View, and the overview
    /// closes. Nil for the visible tab itself, for tabs already on screen in Split View, and while Settings →
    /// Customization → Split View is off.
    private func splitPairing(for tab: BrowserTab) -> (() -> Void)? {
        guard splitViewEnabled, tab.id != tabManager.activeTabID, !tabManager.isInSplitPair(tab.id),
              tab.isPrivate == tabManager.activeTab.isPrivate else { return nil }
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

    var body: some View {
        ZStack {
            Self.backgroundColor.ignoresSafeArea()

            if visibleTabs.isEmpty {
                emptyState
            } else {
                GeometryReader { viewport in
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(spacing: 0) {
                        if tabsStartFromBottom { Spacer(minLength: 0) }
                        if !essentialTabs.isEmpty {
                            essentialsBar
                                .padding(.top, 12)
                        }
                        // Once per render, not once per card: `committedGridTabs` re-filters every tab and `gridTabs`
                        // sorts the drag preview, so building them inside the ForEach made each render O(n²).
                        let committedOrder = committedGridTabs.map(\.id)
                        let cards = gridTabs
                        LazyVGrid(columns: columns, spacing: tabLayout.rowSpacing) {
                            ForEach(cards, id: \.id) { tab in
                                TabCardView(
                                    tab: tab,
                                    layout: tabLayout,
                                    isActive: tab.id == tabManager.activeTabID,
                                    hideContent: tab.isPrivate && hidePrivateContent,
                                    onSelect: {
                                        tabManager.selectTab(tab)
                                        dismiss()
                                    },
                                    onClose: {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                            tabManager.closeTab(tab)
                                        }
                                    },
                                    onToggleEssential: essentialToggle(for: tab),
                                    isPairedInSplit: tabManager.isInSplitPair(tab.id),
                                    onPairInSplit: splitPairing(for: tab),
                                    onDragStart: {
                                        // A previous drag that ended outside the grid still has its preview: keep it.
                                        commitPendingReorder()
                                        draggingTabID = tab.id
                                        return NSItemProvider(object: tab.id.uuidString as NSString)
                                    }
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
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: tabLayoutRaw)
                        .padding(.horizontal, tabLayout == .grid4 ? 10 : 16)
                        .padding(.top, essentialTabs.isEmpty ? 16 : 8)
                        .padding(.bottom, 24)
                        }
                        .frame(minHeight: tabsStartFromBottom ? viewport.size.height : 0, alignment: .bottom)
                    }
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

            if mode == .privateTabs && hidePrivateContent && !visibleTabs.isEmpty {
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
            if mode == .privateTabs && hidePrivateContent {
                onUnlockPrivate?()
            }
        }
        .onChange(of: mode) { newMode in
            if newMode == .privateTabs && hidePrivateContent {
                onUnlockPrivate?()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomToolbar
        }
        .confirmationDialog(
            "Close all \(visibleTabs.count) Private tabs?",
            isPresented: $showCloseAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Close All Private Tabs", role: .destructive) {
                withAnimation { tabManager.closeAllPrivateTabs() }
            }
            Button("Cancel", role: .cancel) {}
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
        .environment(\.colorScheme, mode == .privateTabs ? .dark : systemColorScheme)
    }

    @Environment(\.colorScheme) private var systemColorScheme

    /// Clean dark grey in Dark Mode (and Private, which forces dark) instead of pure black;
    /// the standard grouped background in Light Mode.
    private static let backgroundColor = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : .systemGroupedBackground
    })

    // MARK: - Empty State

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: mode == .privateTabs ? "hand.raised.fill" : "square.on.square")
                .font(.system(size: 44, weight: .regular))
                .foregroundColor(.secondary)
            Text(mode == .privateTabs ? "Private Browsing" : "No Open Tabs")
                .font(.title3.weight(.semibold))
            Text(mode == .privateTabs
                 ? "Prisim won't remember the pages you visit, your search history, or AutoFill information after you close a Private tab."
                 : "Tap + to open a new tab.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Toolbar

    private var bottomToolbar: some View {
        HStack(spacing: 12) {
            Button {
                tabManager.addTabFromUser(isPrivate: mode == .privateTabs)
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .regular))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(mode == .privateTabs ? "New Private Tab" : "New Tab")

            Menu {
                Picker("Tab Layout", selection: $tabLayoutRaw) {
                    ForEach(TabLayout.allCases) { layout in
                        Label(layout.title, systemImage: layout.systemImage).tag(layout.rawValue)
                    }
                }
                if onCloseAllAndClearData != nil {
                    Section {
                        Button(role: .destructive) {
                            showCloseAllAndClearConfirmation = true
                        } label: {
                            Label("Close All Tabs & Clear Data", systemImage: "xmark.bin")
                        }
                    }
                }
            } label: {
                Image(systemName: tabLayout.systemImage)
                    .font(.system(size: 18, weight: .regular))
                    .frame(width: 36, height: 44)
            }
            .accessibilityLabel("Tab Options")

            Spacer(minLength: 0)

            // Private first, then Normal ("N Tabs"); only the visual order differs from `Mode.allCases`.
            Picker("Tab Group", selection: $mode.animation(.easeInOut(duration: 0.2))) {
                ForEach([Mode.privateTabs, Mode.regular]) { m in
                    Text(m == .regular ? regularTabsLabel : "Private")
                        .tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)

            Spacer(minLength: 0)

            if mode == .privateTabs && !visibleTabs.isEmpty {
                Menu {
                    Button(role: .destructive) {
                        showCloseAllConfirmation = true
                    } label: {
                        Label("Close All Private Tabs", systemImage: "xmark")
                    }
                } label: {
                    Text("Done")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(minWidth: 44, minHeight: 44)
                } primaryAction: {
                    dismiss()
                }
                .accessibilityHint("Long-press to close all Private tabs")
            } else {
                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A single Safari-style tab card: header (icon, title, close) above a page preview.
private struct TabCardView: View {
    @ObservedObject var tab: BrowserTab
    @State private var diskImage: UIImage?
    var layout: TabLayout = .defaultLayout
    let isActive: Bool
    let hideContent: Bool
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

    private var cornerRadius: CGFloat { layout == .grid4 ? 10 : 14 }
    private var headerHeight: CGFloat { layout == .grid4 ? 26 : 34 }
    private var closeHitSize: CGFloat { layout == .grid4 ? 30 : 44 }

    private var hostLabel: String {
        guard let host = URL(string: tab.urlString)?.host, !host.isEmpty else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var totalOffset: CGFloat { swipe.dx + dismissOffset }

    var body: some View {
        VStack(spacing: 0) {
            header
            preview
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // The shadow is drawn from the plain card shape (cheap, cacheable) instead of from the whole rendered
        // card after clipping, which forced an offscreen pass of the preview image. Same silhouette.
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
                .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(isActive ? Color.accentColor : Color(.separator).opacity(0.5),
                              lineWidth: isActive ? (layout == .grid4 ? 2 : 3) : 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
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
        .accessibilityLabel(hideContent ? "Private tab" : tab.title)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Close Tab", onClose)
        .modifier(EssentialAccessibilityAction(isEssential: tab.isEssential, action: onToggleEssential))
        // Long-press reordering and the swipe-to-close drag belong to the card body only. Attached to the whole
        // view (X included) they raced the X for its touch, so a tap on it could be eaten as a drag start.
        .modifier(OptionalDragSource(provider: onDragStart))
        // Simultaneous so vertical scrolling, tap-to-select and long-press reordering keep working.
        .simultaneousGesture(swipeGesture)
        // The X sits on top of the card, outside all of the card's gestures, so one tap always closes.
        .overlay(alignment: .topTrailing) { closeButton }
        .offset(x: totalOffset)
        .opacity(isClosing ? 0 : 1 - min(abs(totalOffset) / 320, 0.75))
        .allowsHitTesting(!isClosing)
    }

    /// A tap target rather than a `Button`: a high-priority tap fires on touch-up even inside the scroll view and
    /// next to the card's drag / long-press recognizers, with no highlight delay.
    private var closeButton: some View {
        Image(systemName: "xmark")
            .font(.system(size: layout == .grid4 ? 8 : 11, weight: .bold))
            .foregroundColor(.secondary)
            .frame(width: layout == .grid4 ? 18 : 24, height: layout == .grid4 ? 18 : 24)
            .background(Circle().fill(Color(.tertiarySystemFill)))
            .accessibilityIdentifier("CloseTabButton")
            // Generous hit area: the whole top-right corner of the header (and a little of the preview below it),
            // so a tap near the X never falls through to the card's select / drag recognizers.
            .frame(width: closeHitSize, height: headerHeight, alignment: .center)
            .padding(.bottom, layout == .grid4 ? 4 : 8)
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded(closeFromButton))
            .padding(.trailing, layout == .grid4 ? 0 : 1)
            .accessibilityElement()
            .accessibilityLabel("Close \(hideContent ? "Private Tab" : tab.title)")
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

    /// Marks the tabs currently paired in Split View.
    private var duoBadge: some View {
        Text("Split")
            .font(.system(size: layout == .grid4 ? 8 : 10, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, layout == .grid4 ? 4 : 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor))
            .fixedSize()
            .accessibilityLabel("In Split View")
    }

    private var header: some View {
        HStack(spacing: layout == .grid4 ? 3 : 6) {
            if layout != .grid4 {
                Image(systemName: tab.isPrivate ? "hand.raised.fill" : (tab.isSleeping ? "moon.zzz" : "globe"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 16)
            }

            Text(hideContent ? "Private Tab" : tab.title)
                .font(.system(size: layout == .grid4 ? 10 : 13, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 2)

            if isPairedInSplit { duoBadge }

            // Room for the X, which is drawn as an overlay above the card's gestures.
            Color.clear.frame(width: closeHitSize - (layout == .grid4 ? 6 : 8), height: 1)
        }
        .padding(.leading, layout == .grid4 ? 6 : 10)
        .frame(height: headerHeight)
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
                Text(String((hostLabel.isEmpty ? tab.title : hostLabel).prefix(1)).uppercased())
                    .font(.system(size: layout == .grid4 ? 16 : 30, weight: .bold, design: .rounded))
                    .foregroundColor(.accentColor)
                    .frame(width: layout == .grid4 ? 30 : 56, height: layout == .grid4 ? 30 : 56)
                    .background(RoundedRectangle(cornerRadius: layout == .grid4 ? 7 : 12, style: .continuous).fill(Color(.secondarySystemFill)))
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
