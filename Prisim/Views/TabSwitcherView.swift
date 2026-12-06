import SwiftUI
import UniformTypeIdentifiers

/// Safari-style tab overview: a two-column grid of tab cards with a bottom toolbar
/// (New Tab · Tabs/Private picker · Done).
struct TabSwitcherView: View {
    @ObservedObject var tabManager: BrowserTabManager
    /// When true (Face ID lock enabled and not yet unlocked), private tab previews and titles are hidden.
    var hidePrivateContent: Bool = false
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case regular = "Tabs"
        case privateTabs = "Private"
        var id: String { rawValue }
    }

    @State private var mode: Mode
    @State private var showCloseAllConfirmation = false
    /// The tab card being dragged to a new position.
    @State private var draggingTabID: UUID?

    private let columns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    init(tabManager: BrowserTabManager, hidePrivateContent: Bool = false) {
        self.tabManager = tabManager
        self.hidePrivateContent = hidePrivateContent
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

    private var gridTabs: [BrowserTab] {
        mode == .regular ? visibleTabs.filter { !$0.isEssential } : visibleTabs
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
            Color(.systemGroupedBackground).ignoresSafeArea()

            if visibleTabs.isEmpty {
                emptyState
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        if !essentialTabs.isEmpty {
                            essentialsBar
                                .padding(.top, 12)
                        }
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(gridTabs) { tab in
                                TabCardView(
                                    tab: tab,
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
                                    onToggleEssential: essentialToggle(for: tab)
                                )
                                .id(tab.id)
                                .onDrag {
                                    draggingTabID = tab.id
                                    return NSItemProvider(object: tab.id.uuidString as NSString)
                                }
                                .onDrop(
                                    of: [UTType.text],
                                    delegate: TabReorderDropDelegate(
                                        targetID: tab.id,
                                        tabManager: tabManager,
                                        draggingTabID: $draggingTabID
                                    )
                                )
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, essentialTabs.isEmpty ? 16 : 8)
                        .padding(.bottom, 24)
                    }
                    // Dropping between cards still ends the drag.
                    .onDrop(of: [UTType.text], isTargeted: nil) { _ in
                        draggingTabID = nil
                        return false
                    }
                    .onAppear {
                        scroller.scrollTo(tabManager.activeTabID, anchor: .center)
                    }
                }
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
        .environment(\.colorScheme, mode == .privateTabs ? .dark : systemColorScheme)
    }

    @Environment(\.colorScheme) private var systemColorScheme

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
                tabManager.addTab(isPrivate: mode == .privateTabs)
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .regular))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(mode == .privateTabs ? "New Private Tab" : "New Tab")

            Spacer(minLength: 0)

            Picker("Tab Group", selection: $mode.animation(.easeInOut(duration: 0.2))) {
                ForEach(Mode.allCases) { m in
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
    let isActive: Bool
    let hideContent: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    /// Pin / unpin to Essentials; nil for Private tabs (they're never pinned or saved).
    var onToggleEssential: (() -> Void)? = nil

    private var hostLabel: String {
        guard let host = URL(string: tab.urlString)?.host, !host.isEmpty else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            preview
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isActive ? Color.accentColor : Color(.separator).opacity(0.5),
                              lineWidth: isActive ? 3 : 0.5)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
            Button(role: .destructive, action: onClose) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(hideContent ? "Private tab" : tab.title)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Close Tab", onClose)
        .modifier(EssentialAccessibilityAction(isEssential: tab.isEssential, action: onToggleEssential))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: tab.isPrivate ? "hand.raised.fill" : (tab.isSleeping ? "moon.zzz" : "globe"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 16)

            Text(hideContent ? "Private Tab" : tab.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 2)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color(.tertiarySystemFill)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(tab.title)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 34)
    }

    private var preview: some View {
        Color(.systemBackground)
            .aspectRatio(0.72, contentMode: .fit)
            .overlay { previewContent }
            .clipped()
    }

    @ViewBuilder
    private var previewContent: some View {
        if hideContent {
            Image(systemName: "lock.fill")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
        } else if let snapshot = tab.snapshot {
            Image(uiImage: snapshot)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            VStack(spacing: 8) {
                Text(String((hostLabel.isEmpty ? tab.title : hostLabel).prefix(1)).uppercased())
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(.accentColor)
                    .frame(width: 56, height: 56)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemFill)))
                if !hostLabel.isEmpty {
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

/// Live drag-to-reorder for tab cards: as a dragged card passes over another, it moves into that card's place.
private struct TabReorderDropDelegate: DropDelegate {
    let targetID: UUID
    let tabManager: BrowserTabManager
    @Binding var draggingTabID: UUID?

    func validateDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { draggingTabID != nil }
    }

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            guard let dragged = draggingTabID, dragged != targetID else { return }
            let ids = tabManager.tabs.map(\.id)
            guard let from = ids.firstIndex(of: dragged), let to = ids.firstIndex(of: targetID) else { return }
            // Moving forward lands just after the target, moving back just before it.
            let beforeID: UUID? = from < to ? (to + 1 < ids.count ? ids[to + 1] : nil) : targetID
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                tabManager.moveTab(id: dragged, before: beforeID)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated { draggingTabID = nil }
        return true
    }
}
