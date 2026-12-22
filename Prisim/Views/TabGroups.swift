import SwiftUI

// MARK: - Model

/// A Safari-style Tab Group: a named space of regular tabs. Private tabs never belong to one.
struct TabGroup: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var name: String
}

/// One space of the tab overview: Private, the ungrouped regular tabs ("N Tabs"), or a Tab Group.
enum TabSpace: Hashable {
    case privateTabs
    case regular
    case group(UUID)

    var isPrivate: Bool { self == .privateTabs }

    var groupID: UUID? {
        if case .group(let id) = self { return id }
        return nil
    }
}

/// Arrange Tabs By (tab overview ••• menu).
enum TabArrangement {
    case title, website
}

/// Tab overview "Organize Tabs" (`ag_tabOrganize`): Never, or Automatically Create Topics (sections per website).
enum TabOrganizeMode: String, CaseIterable, Identifiable {
    case never, topics

    static let storageKey = "ag_tabOrganize"
    var id: String { rawValue }
}

// MARK: - Tabs button long-press menu (Safari iOS 26)

/// The long-press menu of the circular Tabs button, matching Safari: Private, N Tabs and each Tab Group (the current
/// space checkmarked), then Close All N Tabs, Close This Tab, Move to Tab Group ▸, New Private Tab and New Tab.
struct TabsButtonMenuContent: View {
    @ObservedObject var tabManager: BrowserTabManager
    /// Asks for confirmation before closing every tab of the current space.
    let onRequestCloseAll: () -> Void
    /// Asks for a name, then creates a Tab Group (moving the visible tab into it when `true`).
    let onRequestNewGroup: (_ moveActiveTab: Bool) -> Void
    /// Split View (Duo): whether it's open, whether its panes sit side by side (icon), and the open / exit action.
    var isSplitViewActive: Bool = false
    var splitSideBySide: Bool = false
    var onToggleSplitView: (() -> Void)? = nil
    @AppStorage(BrowsingPrefs.splitViewEnabledKey) private var splitViewEnabled = BrowsingPrefs.defaultSplitViewEnabled

    private var active: BrowserTab { tabManager.activeTab }
    private var currentSpace: TabSpace { active.space }

    var body: some View {
        Section {
            spaceButton(.privateTabs, icon: "hand.raised")
            spaceButton(.regular, icon: "iphone")
            ForEach(tabManager.tabGroups) { group in
                spaceButton(.group(group.id), icon: "square.on.square")
            }
        }
        Section {
            let count = tabManager.tabs(in: currentSpace).count
            Button(role: .destructive, action: onRequestCloseAll) {
                Label(count == 1 ? "Close 1 Tab" : "Close All \(count) Tabs", systemImage: "xmark")
            }
            Button(role: .destructive) {
                tabManager.closeTab(active)
            } label: {
                Label("Close This Tab", systemImage: "xmark")
            }
            if let onToggleSplitView, splitViewEnabled || isSplitViewActive {
                Button(action: onToggleSplitView) {
                    Label(isSplitViewActive ? "Exit Split View" : "Open Split View",
                          systemImage: splitSideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2")
                }
            }
            if !active.isPrivate {
                Menu {
                    moveToGroupItems
                } label: {
                    Label("Move to Tab Group", systemImage: "arrow.up.forward.square")
                }
            }
            if tabManager.lastClosedTab != nil {
                Button {
                    tabManager.reopenLastClosedTab()
                } label: {
                    Label("Reopen Closed Tab", systemImage: "arrow.uturn.backward")
                }
            }
            Button {
                tabManager.addTabFromUser(isPrivate: true)
            } label: {
                Label("New Private Tab", systemImage: "plus.square.on.square")
            }
            Button {
                tabManager.addTabFromUser(isPrivate: active.isPrivate, groupID: active.groupID)
            } label: {
                Label("New Tab", systemImage: "plus.square.on.square")
            }
        }
    }

    /// A menu toggle, so the current space gets UIKit's leading checkmark next to its icon (as in Safari).
    private func spaceButton(_ space: TabSpace, icon: String) -> some View {
        Toggle(isOn: Binding(
            get: { space == currentSpace },
            set: { _ in if space != currentSpace { tabManager.switchToSpace(space) } }
        )) {
            Label(tabManager.title(of: space), systemImage: icon)
        }
    }

    @ViewBuilder
    private var moveToGroupItems: some View {
        Button {
            onRequestNewGroup(true)
        } label: {
            Label("New Tab Group", systemImage: "plus.square.dashed")
        }
        if active.groupID != nil {
            Button {
                tabManager.moveTabs([active], toGroup: nil)
            } label: {
                Label(tabManager.title(of: .regular), systemImage: "iphone")
            }
        }
        ForEach(tabManager.tabGroups.filter { $0.id != active.groupID }) { group in
            Button {
                tabManager.moveTabs([active], toGroup: group.id)
            } label: {
                Label(group.name, systemImage: "square.on.square")
            }
        }
    }
}

// MARK: - New Tab Group alert

extension View {
    /// Safari's "New Tab Group" name prompt.
    func newTabGroupAlert(isPresented: Binding<Bool>, onCreate: @escaping (String) -> Void) -> some View {
        modifier(NewTabGroupAlert(isPresented: isPresented, onCreate: onCreate))
    }
}

private struct NewTabGroupAlert: ViewModifier {
    @Binding var isPresented: Bool
    let onCreate: (String) -> Void
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .compatTextFieldAlert(
                "New Tab Group",
                isPresented: $isPresented,
                message: "Enter a name for this Tab Group.",
                fields: [CompatAlertTextField(placeholder: "Name", text: $name)],
                onCancel: { name = "" },
                confirmTitle: "Save",
                onConfirm: {
                    onCreate(name)
                    name = ""
                }
            )
    }
}

// MARK: - Manage Tab Groups

/// Lists the spaces (Private, N Tabs, each Tab Group) with switching, renaming, deleting and creating groups.
struct ManageTabGroupsView: View {
    @ObservedObject var tabManager: BrowserTabManager
    /// The space the tab overview is showing; picking a row switches it.
    @Binding var space: TabSpace
    @Environment(\.dismiss) private var dismiss

    @State private var showNewGroup = false
    @State private var renaming: TabGroup?
    @State private var renameText = ""
    @State private var deleting: TabGroup?

    var body: some View {
        CompatNavigationStack {
            List {
                Section {
                    row(.privateTabs, icon: "hand.raised", subtitle: nil)
                    row(.regular, icon: "iphone", subtitle: nil)
                }
                Section("Tab Groups") {
                    let counts = tabManager.tabs.reduce(into: [UUID: Int]()) { result, tab in
                        if let id = tab.groupID { result[id, default: 0] += 1 }
                    }
                    ForEach(tabManager.tabGroups) { group in
                        let count = counts[group.id, default: 0]
                        row(.group(group.id), icon: "square.on.square",
                            subtitle: count == 1 ? "1 Tab" : "\(count) Tabs")
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleting = group } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    renameText = group.name
                                    renaming = group
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                            .contextMenu {
                                Button {
                                    renameText = group.name
                                    renaming = group
                                } label: { Label("Rename", systemImage: "pencil") }
                                Button(role: .destructive) { deleting = group } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                    Button {
                        showNewGroup = true
                    } label: {
                        Label("New Empty Tab Group", systemImage: "plus.square.on.square")
                    }
                }
            }
            .navigationTitle("Tab Groups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .newTabGroupAlert(isPresented: $showNewGroup) { name in
                let group = tabManager.createTabGroup(named: name)
                space = .group(group.id)
            }
            .compatTextFieldAlert(
                "Rename Tab Group",
                isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                fields: [CompatAlertTextField(placeholder: "Name", text: $renameText)],
                onCancel: { renaming = nil },
                confirmTitle: "Save",
                onConfirm: {
                    if let group = renaming { tabManager.renameTabGroup(group.id, to: renameText) }
                    renaming = nil
                }
            )
            .confirmationDialog(
                "Delete “\(deleting?.name ?? "")”?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete Tab Group", role: .destructive) {
                    if let group = deleting {
                        if space == .group(group.id) { space = .regular }
                        tabManager.deleteTabGroup(group.id)
                    }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("All tabs in this Tab Group will be closed.")
            }
        }
    }

    private func row(_ rowSpace: TabSpace, icon: String, subtitle: String?) -> some View {
        Button {
            space = rowSpace
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .frame(width: 26)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tabManager.title(of: rowSpace))
                        .foregroundColor(.primary)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundColor(.secondary)
                    }
                }
                Spacer()
                if space == rowSpace {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
