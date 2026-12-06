import SwiftUI

/// Gemini-style "Recent chats" sheet: New chat, search, pinned + date-grouped sessions,
/// with pin / rename / delete via swipe and context menus.
struct MayoChatHistoryView: View {
    @ObservedObject var controller: AgentTakeoverController
    /// Called after a chat is opened or a new one started, so the host can dismiss and focus the drawer.
    let onFinish: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var renamingSession: MayoChatSession?
    @State private var renameText = ""
    @State private var pendingDelete: MayoChatSession?
    @State private var showDeleteAll = false

    var body: some View {
        NavigationStack {
            List {
                if searchQuery.isEmpty {
                    Section {
                        newChatRow
                    }
                }

                if controller.chatSessions.isEmpty {
                    emptyState(icon: "bubble.left.and.bubble.right",
                               title: "No chats yet",
                               message: "Your conversations with Sparkle will appear here.")
                } else if sections.isEmpty {
                    emptyState(icon: "magnifyingglass",
                               title: "No results",
                               message: "No chats match \u{201C}\(searchQuery)\u{201D}.")
                } else {
                    ForEach(sections, id: \.title) { section in
                        Section {
                            ForEach(section.sessions) { session in
                                row(session)
                            }
                        } header: {
                            Text(section.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                                .textCase(nil)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
            .navigationTitle("Sparkle Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !controller.chatSessions.isEmpty {
                        Menu {
                            Button(role: .destructive) {
                                showDeleteAll = true
                            } label: {
                                Label("Delete All Chats", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("More")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .alert("Rename Chat", isPresented: renameAlertBinding) {
                TextField("Chat name", text: $renameText)
                Button("Save") {
                    if let session = renamingSession {
                        controller.renameSession(session.id, to: renameText)
                    }
                    renamingSession = nil
                }
                Button("Cancel", role: .cancel) { renamingSession = nil }
            }
            .confirmationDialog("Delete this chat?", isPresented: deleteAlertBinding, titleVisibility: .visible,
                                presenting: pendingDelete) { session in
                Button("Delete", role: .destructive) {
                    withAnimation { controller.deleteSession(session.id) }
                }
            } message: { session in
                Text("\u{201C}\(session.title)\u{201D} will be permanently removed.")
            }
            .confirmationDialog("Delete all Sparkle chats?", isPresented: $showDeleteAll, titleVisibility: .visible) {
                Button("Delete All Chats", role: .destructive) {
                    withAnimation { controller.deleteAllSessions() }
                }
            } message: {
                Text("This permanently removes your entire Sparkle chat history from this device.")
            }
        }
        .tint(MayoStyle.tint)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Rows

    private var newChatRow: some View {
        Button {
            controller.clearChat()
            finish()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(MayoStyle.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("New chat")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New Sparkle chat")
    }

    private func row(_ session: MayoChatSession) -> some View {
        let isActive = session.id == controller.activeSessionID
        return Button {
            controller.openSession(session.id)
            finish()
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: session.isPinned ? "pin.fill" : "bubble.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isActive ? MayoStyle.tint : .secondary)
                    .frame(width: 32, height: 32)
                    .background(
                        (isActive ? MayoStyle.tint.opacity(colorScheme == .dark ? 0.25 : 0.14) : Color(.tertiarySystemFill)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !session.preview.isEmpty {
                        Text(session.preview)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 4) {
                        if !session.pageTitle.isEmpty {
                            Image(systemName: "doc.text")
                                .font(.system(size: 9, weight: .semibold))
                            Text(session.pageTitle)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("·")
                        }
                        Text(Self.timestamp(for: session.updatedAt))
                            .fixedSize()
                    }
                    .font(.caption2)
                    .foregroundColor(Color(.tertiaryLabel))
                }

                Spacer(minLength: 0)

                if isActive {
                    Text("Current")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(MayoStyle.tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(MayoStyle.tint.opacity(0.12), in: Capsule())
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                withAnimation { controller.deleteSession(session.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                beginRename(session)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.gray)
        }
        .swipeActions(edge: .leading) {
            Button {
                withAnimation { controller.togglePin(session.id) }
            } label: {
                Label(session.isPinned ? "Unpin" : "Pin", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            .tint(MayoStyle.tint)
        }
        .contextMenu {
            Button {
                withAnimation { controller.togglePin(session.id) }
            } label: {
                Label(session.isPinned ? "Unpin" : "Pin", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                beginRename(session)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                pendingDelete = session
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.title)\(session.isPinned ? ", pinned" : ""), \(Self.timestamp(for: session.updatedAt))")
        .accessibilityHint(isActive ? "Current chat" : "Opens this chat")
    }

    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(MayoStyle.gradient)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .listRowBackground(Color.clear)
    }

    // MARK: - Grouping & search

    private struct ChatSection {
        let title: String
        let sessions: [MayoChatSession]
    }

    private var searchQuery: String { searchText.trimmed }

    private var filteredSessions: [MayoChatSession] {
        let sorted = controller.chatSessions
            .filter { !$0.messages.isEmpty }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard !searchQuery.isEmpty else { return sorted }
        return sorted.filter { session in
            session.title.localizedCaseInsensitiveContains(searchQuery)
                || session.pageTitle.localizedCaseInsensitiveContains(searchQuery)
                || session.messages.contains { $0.text.localizedCaseInsensitiveContains(searchQuery) }
        }
    }

    /// Pinned first, then Today / Yesterday / Previous 7 Days / Previous 30 Days / month buckets.
    private var sections: [ChatSection] {
        let sessions = filteredSessions
        var result: [ChatSection] = []
        let pinned = sessions.filter(\.isPinned)
        if !pinned.isEmpty { result.append(ChatSection(title: "Pinned", sessions: pinned)) }

        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        var order: [String] = []
        var buckets: [String: [MayoChatSession]] = [:]
        for session in sessions where !session.isPinned {
            let key = Self.bucketTitle(for: session.updatedAt, startOfToday: startOfToday, calendar: calendar)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(session)
        }
        result += order.map { ChatSection(title: $0, sessions: buckets[$0] ?? []) }
        return result
    }

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter
    }()

    private static func bucketTitle(for date: Date, startOfToday: Date, calendar: Calendar) -> String {
        if date >= startOfToday { return "Today" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: startOfToday).day ?? 0
        switch days {
        case ...1: return "Yesterday"
        case ...7: return "Previous 7 Days"
        case ...30: return "Previous 30 Days"
        default: return monthFormatter.string(from: date)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return formatter
    }()

    private static func timestamp(for date: Date) -> String {
        Calendar.current.isDateInToday(date) ? timeFormatter.string(from: date) : dateFormatter.string(from: date)
    }

    // MARK: - Actions

    private var renameAlertBinding: Binding<Bool> {
        Binding(get: { renamingSession != nil }, set: { if !$0 { renamingSession = nil } })
    }

    private var deleteAlertBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private func beginRename(_ session: MayoChatSession) {
        renameText = session.title
        renamingSession = session
    }

    private func finish() {
        dismiss()
        onFinish()
    }
}
