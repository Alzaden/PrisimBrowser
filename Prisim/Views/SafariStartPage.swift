import PhotosUI
import SwiftUI
import UIKit

// MARK: - Start Page (iOS 26 Safari)

/// Safari-style Start Page shown over a blank tab (New Tab, or On App Launch → Open to Favorites) until something
/// loads: Favorites as app-like icon tiles, Frequently Visited, a glass Privacy Report card with the trackers the
/// content blocker really stopped this week, and an Edit button for sections and the background.
/// The page runs edge-to-edge under the floating glass bar; `topInset` / `bottomInset` keep its content clear.
struct FavoritesStartView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var bookmarksManager: BookmarksManager
    @ObservedObject var historyManager: HistoryManager
    var trackerBlockingOn: Bool = true
    var topInset: CGFloat = 0
    var leadingInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    /// Opens Browser Settings from the gear at the top right (no gear when nil).
    var onOpenSettings: (() -> Void)? = nil

    @ObservedObject private var report = PrivacyReportStore.shared
    @ObservedObject private var background = StartPageBackgroundStore.shared
    @StateObject private var frequentCache = FrequentlyVisitedCache()
    @AppStorage(StartPageSettings.showFavoritesKey) private var showFavorites = true
    @AppStorage(StartPageSettings.showFrequentKey) private var showFrequent = true
    @AppStorage(StartPageSettings.showPrivacyKey) private var showPrivacy = true
    /// Observed so a background change re-renders the labels' legibility shadows.
    @AppStorage(StartPageSettings.backgroundKey) private var backgroundStyleRaw = StartPageBackgroundStyle.standard.rawValue
    @State private var showAllFavorites = false
    /// Edit (Start Page sections/background), Edit Favorites, or the Add / Edit Favorite form. One `sheet(item:)`:
    /// several `.sheet` modifiers on one view are unreliable on iOS 15.
    @State private var activeSheet: StartPageSheet?
    @Environment(\.colorScheme) private var colorScheme

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4)

    /// Frequently visited sites: the most visited hosts in history that aren't already favorites. Cached until
    /// history or bookmarks change, so ordinary re-renders no longer rescan up to 600 entries.
    private var frequentlyVisited: [(title: String, url: String)] {
        guard !tab.isPrivate else { return [] }
        return frequentCache.sites(
            history: historyManager.entries, historyVersion: historyManager.version,
            bookmarks: bookmarksManager.bookmarks, bookmarksVersion: bookmarksManager.version
        )
    }

    /// Shadow enablement for the photo background, derived from the observed style setting and loaded image
    /// instead of re-reading UserDefaults on every shadow modifier.
    private var photoBackgroundActive: Bool {
        // Private tabs never draw the photo (`StartPageBackground` falls back to graphite there).
        !tab.isPrivate && backgroundStyleRaw == StartPageBackgroundStyle.photo.rawValue && background.image != nil
    }

    var body: some View {
        if tab.showsFavoritesPage {
            // Computed once per render (it walks up to 600 history entries, parsing each URL).
            let frequent = showFrequent ? frequentlyVisited : []
            ZStack {
                StartPageBackground(isPrivate: tab.isPrivate)
                ScrollView {
                    VStack(spacing: 0) {
                        // Scrolls with the page, so it never covers a tile, and sits at the page's own edge even
                        // where the column below is narrower (unfolded iPhone Duo).
                        if let onOpenSettings {
                            settingsButton(onOpenSettings)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.trailing, trailingInset + 20)
                                .padding(.top, 4)
                                .padding(.bottom, 8)
                        }
                        VStack(alignment: .leading, spacing: 30) {
                            if tab.isPrivate { privateBrowsingCard }
                            if showFavorites { favoritesSection }
                            if !frequent.isEmpty { frequentSection(frequent) }
                            if showPrivacy { privacyReportSection }
                            editButton
                        }
                        .padding(.leading, leadingInset + 20)
                        .padding(.trailing, trailingInset + 20)
                        .padding(.top, onOpenSettings == nil ? 28 : 0)
                        .frame(maxWidth: 640)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.top, topInset)
                    .padding(.bottom, bottomInset + 28)
                }
                .compatScrollDismissesKeyboardImmediately()
                .hidesTopScrollEdgeEffect()
            }
            .environment(\.colorScheme, tab.isPrivate ? .dark : colorScheme)
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .customize:
                    StartPageCustomizeView()
                case .favorites:
                    FavoritesEditorView(bookmarksManager: bookmarksManager)
                case .favoriteForm(let target):
                    FavoriteFormView(bookmarksManager: bookmarksManager, target: target)
                }
            }
            .accessibilityIdentifier("StartPage")
        }
    }

    /// Same compact glass circle as the Favorites pencil, in a 44 pt tap target.
    private func settingsButton(_ action: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            action()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
                .frame(width: 32, height: 32)
                // Not interactive: inside the label, it must not compete with the button for the touch.
                .liquidGlass(.circle, interactive: false)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The 44 pt target is 6 pt wider than the circle on each side: keep the circle on the page margin.
        .padding(.horizontal, -6)
        .accessibilityLabel("Browser Settings")
        .accessibilityIdentifier("StartPageSettingsButton")
    }

    // MARK: Sections

    private func sectionHeader(_ title: String, trailing: (label: String, action: () -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            if let trailing {
                Button(trailing.label, action: trailing.action)
                    .font(.system(size: 15, weight: .medium))
            }
        }
        // Only over a photo: a `.clear` shadow still costs an offscreen blur pass on every frame of a scroll.
        .modifier(OptionalTextShadow(enabled: photoBackgroundActive, opacity: 0.35, radius: 3))
    }

    private func favoritesToggle(total: Int) -> (label: String, action: () -> Void)? {
        guard total > 8 else { return nil }
        let label = showAllFavorites ? "Show Less" : "Show All"
        return (label, {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { showAllFavorites.toggle() }
        })
    }

    /// Favorites header: Show All / Show Less (more than 8) and a compact glass pencil that opens Edit Favorites.
    private func favoritesHeader(total: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Favorites")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            if let toggle = favoritesToggle(total: total) {
                Button(toggle.label, action: toggle.action)
                    .font(.system(size: 15, weight: .medium))
            }
            Button {
                Haptics.selection()
                activeSheet = .favorites
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .liquidGlass(.circle)
            .accessibilityLabel("Edit Favorites")
            .accessibilityIdentifier("EditFavoritesButton")
        }
        .modifier(OptionalTextShadow(enabled: photoBackgroundActive, opacity: 0.35, radius: 3))
    }

    private var favoritesSection: some View {
        let all = bookmarksManager.bookmarks
        let shown = showAllFavorites ? all : Array(all.prefix(8))
        return VStack(alignment: .leading, spacing: 16) {
            favoritesHeader(total: all.count)
            if all.isEmpty {
                Button {
                    Haptics.light()
                    activeSheet = .favoriteForm(.add)
                } label: {
                    Label("Add Favorite", systemImage: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 18)
                        .frame(height: 38)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlass(.capsule)
            } else {
                LazyVGrid(columns: columns, alignment: .center, spacing: 18) {
                    ForEach(shown) { item in
                        StartPageTile(title: item.title, urlString: item.urlString, isPrivate: tab.isPrivate,
                                      onOpen: { tab.navigate(to: item.urlString) },
                                      onRemove: {
                                          Haptics.light()
                                          bookmarksManager.removeBookmark(id: item.id)
                                      },
                                      onEdit: { activeSheet = .favoriteForm(.edit(item)) },
                                      labelShadow: photoBackgroundActive)
                    }
                }
            }
        }
    }

    private func frequentSection(_ frequent: [(title: String, url: String)]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Frequently Visited")
            LazyVGrid(columns: columns, alignment: .center, spacing: 18) {
                ForEach(frequent, id: \.url) { item in
                    StartPageTile(title: item.title, urlString: item.url, isPrivate: false,
                                  onOpen: { tab.navigate(to: item.url) },
                                  onAddFavorite: { bookmarksManager.toggleBookmark(title: item.title, urlString: item.url) },
                                  labelShadow: photoBackgroundActive)
                }
            }
        }
    }

    private var privacyReportSection: some View {
        let count = report.weeklyCount
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader("Privacy Report")
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white, Color.white.opacity(0.55))
                    .frame(width: 46, height: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 0.42, green: 0.45, blue: 0.52),
                                                          Color(red: 0.25, green: 0.27, blue: 0.33)],
                                                 startPoint: .top, endPoint: .bottom))
                    )
                Text("\(count)")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.primary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(trackerBlockingOn
                         ? "In the last seven days, Prisim has prevented \(count == 1 ? "1 tracker" : "\(count) trackers") from profiling you."
                         : "Ad & Tracker Blocking is off. Turn it on in Settings → Privacy.")
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if trackerBlockingOn, let top = report.mostContactedTracker {
                        Text("Most contacted: \(top)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .liquidGlass(.rounded(24), interactive: false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("PrivacyReportCard")
        }
    }

    private var privateBrowsingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 17, weight: .semibold))
                Text("Private Browsing")
                    .font(.system(size: 20, weight: .bold))
            }
            Text("Prisim won't remember the pages you visit, your search history, or AutoFill information after you close a Private tab. Private tabs stay separate from your other tabs.")
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(.primary)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlass(.rounded(24), interactive: false)
    }

    private var editButton: some View {
        Button {
            activeSheet = .customize
        } label: {
            Text("Edit")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
                .padding(.horizontal, 26)
                .frame(height: 38)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .liquidGlass(.capsule)
        .frame(maxWidth: .infinity)
        .accessibilityLabel("Edit Start Page")
    }
}

/// Caches Frequently Visited for the Start Page, keyed by the history and bookmarks versions, so re-rendering the
/// Start Page no longer walks up to 600 history entries and parses each URL every time.
@MainActor
private final class FrequentlyVisitedCache: ObservableObject {
    private var historyVersion = -1
    private var bookmarksVersion = -1
    private var cached: [(title: String, url: String)] = []

    func sites(history: [HistoryEntry], historyVersion: Int,
               bookmarks: [BookmarkItem], bookmarksVersion: Int) -> [(title: String, url: String)] {
        guard historyVersion != self.historyVersion || bookmarksVersion != self.bookmarksVersion else { return cached }
        var counts: [String: (count: Int, title: String, url: String)] = [:]
        for entry in history.prefix(600) {
            guard let key = FaviconStore.key(for: entry.urlString) else { continue }
            if var existing = counts[key] {
                existing.count += 1
                counts[key] = existing
            } else {
                let root = URL(string: entry.urlString).flatMap { u -> String? in
                    guard let scheme = u.scheme, let host = u.host else { return nil }
                    return "\(scheme)://\(host)"
                } ?? entry.urlString
                counts[key] = (1, key, root)
            }
        }
        let favoriteHosts = Set(bookmarks.compactMap { FaviconStore.key(for: $0.urlString) })
        cached = counts.values
            .filter { !favoriteHosts.contains(FaviconStore.key(for: $0.url) ?? "") }
            .sorted { $0.count > $1.count }
            .prefix(8)
            .map { (Self.siteName(from: $0.title), $0.url) }
        self.historyVersion = historyVersion
        self.bookmarksVersion = bookmarksVersion
        return cached
    }

    private static func siteName(from host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count >= 2 else { return host }
        let name = parts[parts.count - 2]
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// One app-like favorite tile: a rounded-square site icon and its name.
private struct StartPageTile: View {
    let title: String
    let urlString: String
    let isPrivate: Bool
    let onOpen: () -> Void
    var onRemove: (() -> Void)? = nil
    var onAddFavorite: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var labelShadow: Bool = false

    var body: some View {
        Button {
            Haptics.light()
            onOpen()
        } label: {
            VStack(spacing: 7) {
                SiteIconView(urlString: urlString, title: title, size: 62, cornerRadius: 15, isPrivate: isPrivate)
                    // Shadow from the plain tile shape (the icon is an opaque rounded square), not from the rendered
                    // icon image, which forced an offscreen pass per tile.
                    .background(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .fill(Color.white)
                            .shadow(color: .black.opacity(0.12), radius: 4, x: 0, y: 2)
                    )
                Text(title)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .modifier(OptionalTextShadow(enabled: labelShadow, opacity: 0.5, radius: 2))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(StartTilePressStyle())
        .contextMenu {
            Button(action: onOpen) { Label("Open", systemImage: "safari") }
            Button { SecurePasteboard.copyLink(urlString) } label: { Label("Copy Link", systemImage: "link") }
            if let onAddFavorite {
                Button(action: onAddFavorite) { Label("Add to Favorites", systemImage: "star") }
            }
            if let onEdit {
                Button(action: onEdit) { Label("Edit Favorite", systemImage: "pencil") }
            }
            if let onRemove {
                Button(role: .destructive, action: onRemove) { Label("Remove from Favorites", systemImage: "trash") }
            }
        }
        .accessibilityLabel(title)
    }
}

// MARK: - Edit Favorites

/// The sheets the Start Page can show.
enum StartPageSheet: Identifiable {
    case customize
    case favorites
    case favoriteForm(FavoriteFormTarget)

    var id: String {
        switch self {
        case .customize: return "customize"
        case .favorites: return "favorites"
        case .favoriteForm(let target): return "form-\(target.id)"
        }
    }
}

/// Add a new Favorite, or edit an existing one.
enum FavoriteFormTarget: Identifiable {
    case add
    case edit(BookmarkItem)

    var id: String {
        switch self {
        case .add: return "add"
        case .edit(let item): return item.id.uuidString
        }
    }
}

enum FavoriteURL {
    /// `example.com` → `https://example.com`; only `http` / `https` URLs with a host are accepted.
    static func normalized(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0 == " " }) else { return nil }
        if !text.contains("://") {
            // A bare domain or `host/path`; anything with another scheme (`mailto:`, `javascript:`) is rejected below.
            text = "https://" + text
        }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              host.contains(".") || host == "localhost" else { return nil }
        return url.absoluteString
    }
}

/// Start Page → Favorites pencil: add, edit (tap a row), reorder and remove Favorites. `BookmarksManager` stays the
/// single source of truth; everything here is a plain local update.
struct FavoritesEditorView: View {
    @ObservedObject var bookmarksManager: BookmarksManager
    @Environment(\.dismiss) private var dismiss
    @State private var formTarget: FavoriteFormTarget?

    var body: some View {
        CompatNavigationStack {
            List {
                Section {
                    Button {
                        Haptics.light()
                        formTarget = .add
                    } label: {
                        Label("Add Favorite", systemImage: "plus.circle.fill")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityIdentifier("AddFavoriteButton")
                }
                Section {
                    if bookmarksManager.bookmarks.isEmpty {
                        Text("No Favorites yet.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(bookmarksManager.bookmarks) { item in
                        Button {
                            Haptics.selection()
                            formTarget = .edit(item)
                        } label: {
                            HStack(spacing: 12) {
                                SiteIconView(urlString: item.urlString, title: item.title, size: 32, cornerRadius: 8, isPrivate: false)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(item.urlString)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "pencil")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Edit")
                    }
                    .onDelete { offsets in
                        Haptics.light()
                        bookmarksManager.delete(at: offsets)
                    }
                    .onMove { source, destination in
                        Haptics.selection()
                        bookmarksManager.move(from: source, to: destination)
                    }
                } header: {
                    Text("Favorites")
                } footer: {
                    Text("Tap a Favorite to edit it. Swipe left or tap Edit to remove or reorder.")
                }
            }
            .navigationTitle("Edit Favorites")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $formTarget) { target in
                FavoriteFormView(bookmarksManager: bookmarksManager, target: target)
            }
        }
    }
}

/// Title + URL form for adding or editing a Favorite (a sheet: TextFields inside alerts need iOS 16).
struct FavoriteFormView: View {
    @ObservedObject var bookmarksManager: BookmarksManager
    let target: FavoriteFormTarget
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var urlText: String
    @State private var errorText: String?

    init(bookmarksManager: BookmarksManager, target: FavoriteFormTarget) {
        self.bookmarksManager = bookmarksManager
        self.target = target
        switch target {
        case .add:
            _title = State(initialValue: "")
            _urlText = State(initialValue: "")
        case .edit(let item):
            _title = State(initialValue: item.title)
            _urlText = State(initialValue: item.urlString)
        }
    }

    private var isEditing: Bool {
        if case .edit = target { return true }
        return false
    }

    private var normalizedURL: String? { FavoriteURL.normalized(urlText) }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .submitLabel(.next)
                    TextField("URL (e.g. example.com)", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if let errorText {
                        Text(errorText).foregroundColor(.red)
                    } else if !urlText.trimmingCharacters(in: .whitespaces).isEmpty, normalizedURL == nil {
                        Text("Enter a web address starting with http:// or https://, or a domain like example.com.")
                    }
                }
                if case .edit(let item) = target {
                    Section {
                        Button(role: .destructive) {
                            Haptics.light()
                            bookmarksManager.removeBookmark(id: item.id)
                            dismiss()
                        } label: {
                            Label("Remove from Favorites", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? "Edit Favorite" : "Add Favorite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Add", action: save)
                        .disabled(normalizedURL == nil)
                }
            }
        }
    }

    private func save() {
        guard let url = normalizedURL else {
            errorText = "That doesn't look like a web address."
            Haptics.error()
            return
        }
        switch target {
        case .add:
            if bookmarksManager.isBookmarked(url) {
                errorText = "That site is already a Favorite."
                Haptics.warning()
                return
            }
            bookmarksManager.addBookmark(title: title, urlString: url)
        case .edit(let item):
            guard bookmarksManager.updateBookmark(id: item.id, title: title, urlString: url) else {
                errorText = "Another Favorite already uses that address."
                Haptics.warning()
                return
            }
        }
        Haptics.success()
        dismiss()
    }
}

private struct StartTilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - Background

enum StartPageSettings {
    static let showFavoritesKey = "ag_start_showFavorites"
    static let showFrequentKey = "ag_start_showFrequent"
    static let showPrivacyKey = "ag_start_showPrivacy"
    static let backgroundKey = "ag_start_background"
}

/// Start Page backgrounds (Edit → Background).
enum StartPageBackgroundStyle: String, CaseIterable, Identifiable {
    case standard, aurora, sunset, ocean, meadow, graphite, photo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Default"
        case .aurora: return "Aurora"
        case .sunset: return "Sunset"
        case .ocean: return "Ocean"
        case .meadow: return "Meadow"
        case .graphite: return "Graphite"
        case .photo: return "Photo"
        }
    }

    /// Two soft colour washes (top-leading, bottom-trailing) over the base.
    func washes(dark: Bool) -> (Color, Color) {
        switch self {
        case .standard, .photo:
            return dark ? (Color(red: 0.16, green: 0.18, blue: 0.30), Color(red: 0.24, green: 0.14, blue: 0.26))
                        : (Color(red: 0.80, green: 0.87, blue: 1.00), Color(red: 0.98, green: 0.86, blue: 0.93))
        case .aurora:
            return dark ? (Color(red: 0.05, green: 0.35, blue: 0.38), Color(red: 0.30, green: 0.12, blue: 0.45))
                        : (Color(red: 0.62, green: 0.93, blue: 0.88), Color(red: 0.80, green: 0.72, blue: 1.00))
        case .sunset:
            return dark ? (Color(red: 0.45, green: 0.18, blue: 0.12), Color(red: 0.35, green: 0.10, blue: 0.30))
                        : (Color(red: 1.00, green: 0.80, blue: 0.62), Color(red: 1.00, green: 0.70, blue: 0.78))
        case .ocean:
            return dark ? (Color(red: 0.04, green: 0.20, blue: 0.42), Color(red: 0.02, green: 0.32, blue: 0.40))
                        : (Color(red: 0.62, green: 0.82, blue: 1.00), Color(red: 0.60, green: 0.94, blue: 0.96))
        case .meadow:
            return dark ? (Color(red: 0.10, green: 0.30, blue: 0.16), Color(red: 0.26, green: 0.30, blue: 0.08))
                        : (Color(red: 0.74, green: 0.94, blue: 0.74), Color(red: 0.95, green: 0.95, blue: 0.70))
        case .graphite:
            return dark ? (Color(white: 0.18), Color(white: 0.10))
                        : (Color(white: 0.86), Color(white: 0.93))
        }
    }

    static var current: StartPageBackgroundStyle {
        UserDefaults.standard.string(forKey: StartPageSettings.backgroundKey).flatMap(Self.init(rawValue:)) ?? .standard
    }
}

/// The custom Start Page photo (Edit → Background → Photo), stored at `Application Support/Prisim/start_background.jpg`.
@MainActor
final class StartPageBackgroundStore: ObservableObject {
    static let shared = StartPageBackgroundStore()
    @Published private(set) var image: UIImage?
    /// True when a photo file exists on disk, so the Customize sheet can still offer Use / Remove while the
    /// decoded image is unloaded (the photo loads only while the photo background is selected).
    @Published private(set) var savedPhotoExists: Bool

    private static var fileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Prisim", isDirectory: true)
            .appendingPathComponent("start_background.jpg")
    }

    private init() {
        savedPhotoExists = Self.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Bumped on every `setImage`, so only the latest pick lands when two overlap or a stale load finishes.
    private var setGeneration = 0
    /// True while the photo background is selected. The photo loads lazily only then, and the decoded image is
    /// dropped when the style switches away so it doesn't stay in memory behind a preset background.
    private var photoActive = false
    private var hasLoadedPhoto = false
    private var loadTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?

    /// The Start Page called for `style`: load the saved photo off the main thread only for the photo background,
    /// and drop the decoded image (and any pending load) when the style switches away from it.
    func prepare(for style: StartPageBackgroundStyle) {
        if style == .photo {
            guard !photoActive else { return }
            photoActive = true
            loadPhotoIfNeeded()
        } else {
            photoActive = false
            unloadPhoto()
        }
    }

    private func loadPhotoIfNeeded() {
        // A new pick still being written sets `image` itself when it lands.
        guard writeTask == nil else {
            hasLoadedPhoto = true
            return
        }
        guard !hasLoadedPhoto, image == nil, let url = Self.fileURL else { return }
        hasLoadedPhoto = true
        let generation = setGeneration
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
                return image.preparingForDisplay() ?? image
            }.value
            guard let self, !Task.isCancelled, generation == self.setGeneration, self.photoActive else { return }
            self.loadTask = nil
            self.image = loaded
            self.savedPhotoExists = loaded != nil
        }
    }

    private func unloadPhoto() {
        loadTask?.cancel()
        loadTask = nil
        hasLoadedPhoto = false
        if image != nil { image = nil }
    }

    /// Downscales, JPEG-encodes and writes the photo off the main thread. Writes are serialized: the previous
    /// task is cancelled and awaited, and the generation token is checked before the file is written or removed.
    func setImage(_ newImage: UIImage?) {
        guard let url = Self.fileURL else { return }
        setGeneration += 1
        let generation = setGeneration
        loadTask?.cancel()
        loadTask = nil
        hasLoadedPhoto = false
        let previous = writeTask
        previous?.cancel()
        writeTask = Task { @MainActor [weak self] in
            // Serialize disk writes: a cancelled older write finishes (or bows out) before this one touches the file.
            await previous?.value
            guard !Task.isCancelled, let self, generation == self.setGeneration else { return }
            let prepared = await Task.detached(priority: .userInitiated) { () -> (data: Data?, image: UIImage?)? in
                guard let newImage else { return (nil, nil) }
                guard let data = newImage.preparingThumbnail(of: Self.fittedSize(newImage.size))?
                    .jpegData(compressionQuality: 0.85) ?? newImage.jpegData(compressionQuality: 0.85) else { return nil }
                return (data, UIImage(data: data).map { $0.preparingForDisplay() ?? $0 })
            }.value
            guard !Task.isCancelled, generation == self.setGeneration else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                if let data = prepared?.data {
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    do { try data.write(to: url, options: .atomic) } catch { return nil }
                } else {
                    // A removed photo, or an image that couldn't be encoded: delete the saved file.
                    try? FileManager.default.removeItem(at: url)
                }
                return prepared?.image
            }.value
            guard !Task.isCancelled, generation == self.setGeneration else { return }
            self.writeTask = nil
            self.savedPhotoExists = result != nil
            if self.photoActive {
                self.image = result
                self.hasLoadedPhoto = true
            } else {
                self.image = nil
            }
        }
    }

    /// Long side capped at 2000px (plenty for a phone background, a fraction of a full-size photo's memory).
    nonisolated private static func fittedSize(_ size: CGSize) -> CGSize {
        let scale = min(1, 2000 / max(size.width, size.height, 1))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

/// Wallpaper-friendly backdrop: the grouped background with two soft colour washes, or the chosen photo.
struct StartPageBackground: View {
    var isPrivate: Bool = false
    @AppStorage(StartPageSettings.backgroundKey) private var styleRaw = StartPageBackgroundStyle.standard.rawValue
    @ObservedObject private var store = StartPageBackgroundStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let style = StartPageBackgroundStyle(rawValue: styleRaw) ?? .standard
        let dark = colorScheme == .dark || isPrivate
        ZStack {
            (dark ? Color(red: 0.07, green: 0.07, blue: 0.09) : Color(red: 0.95, green: 0.95, blue: 0.97))
            if style == .photo, let image = store.image, !isPrivate {
                GeometryReader { geo in
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                Color.black.opacity(dark ? 0.25 : 0.08)
            } else {
                let (a, b) = (isPrivate ? StartPageBackgroundStyle.graphite : style).washes(dark: dark)
                RadialGradient(colors: [a.opacity(dark ? 0.9 : 0.75), .clear], center: .topLeading,
                               startRadius: 10, endRadius: 520)
                RadialGradient(colors: [b.opacity(dark ? 0.8 : 0.7), .clear], center: .bottomTrailing,
                               startRadius: 10, endRadius: 560)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .onAppear { store.prepare(for: style) }
        .onChange(of: styleRaw) { newValue in
            store.prepare(for: StartPageBackgroundStyle(rawValue: newValue) ?? .standard)
        }
    }
}

// MARK: - Miniature (tab overview)

/// A Start Page tab's card in the tab overview: a miniature of the real Start Page (its backdrop, the Favorites grid,
/// a Privacy Report card and the floating search pill) instead of a placeholder icon. Laid out once at a phone-sized
/// reference width with the Start Page's own metrics and scaled down to the card, so every card layout (stacked,
/// 2 or 4 columns, group tiles) shows the same proportions. Plain fills only: no glass, blurs or shadows, so a grid
/// of these stays as cheap as the snapshot cards around it.
struct StartPageMiniPreview: View {
    var isPrivate: Bool
    /// The first Favorites (up to 8) to show as real icons; empty draws neutral tiles.
    var favorites: [BookmarkItem] = []
    @AppStorage(StartPageSettings.showFavoritesKey) private var showFavorites = true
    @AppStorage(StartPageSettings.showPrivacyKey) private var showPrivacy = true
    @Environment(\.colorScheme) private var colorScheme

    /// The Start Page's own layout width (a phone in portrait).
    private static let referenceWidth: CGFloat = 390
    /// Wide cards (stacked, iPhone Duo's inner display) are laid out at least this tall, on a proportionally wider
    /// logical page, so Favorites, Privacy Report and the search pill all fit instead of a zoomed-in crop.
    private static let wideMinimumHeight: CGFloat = 600
    /// Portrait cards (iPhone grid, 0.72) keep the exact 390pt phone layout.
    private static let portraitAspectLimit: CGFloat = 0.75
    /// The content column's widest extent on a wide logical page (centred, like the Start Page on a wide screen).
    private static let maxColumnWidth: CGFloat = 480
    private static let tileSize: CGFloat = 62

    /// The logical page width for a card of `size`.
    static func logicalWidth(for size: CGSize) -> CGFloat {
        let aspect = max(size.width, 1) / max(size.height, 1)
        guard aspect > portraitAspectLimit else { return referenceWidth }
        return max(referenceWidth, aspect * wideMinimumHeight)
    }

    var body: some View {
        GeometryReader { geo in
            let width = Self.logicalWidth(for: geo.size)
            let scale = max(geo.size.width, 1) / width
            let height = geo.size.height / max(scale, 0.01)
            content
                .frame(width: width, height: height)
                .scaleEffect(scale, anchor: .topLeading)
        }
        .environment(\.colorScheme, isPrivate ? .dark : colorScheme)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var dark: Bool { colorScheme == .dark || isPrivate }
    private var placeholderFill: Color { Color.primary.opacity(dark ? 0.16 : 0.12) }
    private var cardFill: Color { dark ? Color.white.opacity(0.09) : Color.white.opacity(0.72) }
    private var cardStroke: Color { dark ? Color.white.opacity(0.10) : Color.black.opacity(0.05) }

    private var content: some View {
        ZStack(alignment: .bottom) {
            StartPageBackground(isPrivate: isPrivate)
            VStack(alignment: .leading, spacing: 30) {
                if isPrivate { privateCard }
                if showFavorites { favoritesGrid }
                if showPrivacy { privacyCard }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 54 + 28)
            .frame(maxWidth: Self.maxColumnWidth, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            searchPill
                .frame(maxWidth: Self.maxColumnWidth)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 22, weight: .bold))
            .foregroundColor(.primary)
            .lineLimit(1)
    }

    private var favoritesGrid: some View {
        let shown = Array(favorites.prefix(8))
        let count = shown.isEmpty ? 8 : shown.count
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4)
        return VStack(alignment: .leading, spacing: 16) {
            header("Favorites")
            LazyVGrid(columns: columns, alignment: .center, spacing: 18) {
                ForEach(0..<count, id: \.self) { index in
                    tile(shown.indices.contains(index) ? shown[index] : nil)
                }
            }
        }
    }

    private func tile(_ item: BookmarkItem?) -> some View {
        VStack(spacing: 7) {
            Group {
                if let item {
                    SiteIconView(urlString: item.urlString, title: item.title, size: Self.tileSize,
                                 cornerRadius: 15, isPrivate: isPrivate)
                } else {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(cardFill)
                        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(cardStroke))
                }
            }
            .frame(width: Self.tileSize, height: Self.tileSize)
            Capsule()
                .fill(placeholderFill)
                .frame(width: 40, height: 8)
        }
    }

    private var privacyCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            header("Privacy Report")
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.42, green: 0.45, blue: 0.52),
                                                  Color(red: 0.25, green: 0.27, blue: 0.33)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 46, height: 46)
                    .overlay(
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundColor(.white)
                    )
                VStack(alignment: .leading, spacing: 8) {
                    Capsule().fill(placeholderFill).frame(height: 10)
                    Capsule().fill(placeholderFill).frame(width: 150, height: 10)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(cardFill))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(cardStroke))
        }
    }

    private var privateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 17, weight: .semibold))
                Text("Private Browsing")
                    .font(.system(size: 20, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundColor(.primary)
            Capsule().fill(placeholderFill).frame(height: 9)
            Capsule().fill(placeholderFill).frame(width: 190, height: 9)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(cardStroke))
    }

    /// The floating address capsule at the bottom of the page.
    private var searchPill: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .medium))
            Text("Search or enter website")
                .font(.system(size: 17))
                .lineLimit(1)
        }
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(Capsule().fill(dark ? Color.white.opacity(0.14) : Color.white.opacity(0.9)))
        .overlay(Capsule().strokeBorder(cardStroke))
        .padding(.horizontal, 16)
        .padding(.bottom, 26)
    }
}

// MARK: - Customize sheet

/// Edit Start Page: which sections show, and the background (presets or a photo).
struct StartPageCustomizeView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(StartPageSettings.showFavoritesKey) private var showFavorites = true
    @AppStorage(StartPageSettings.showFrequentKey) private var showFrequent = true
    @AppStorage(StartPageSettings.showPrivacyKey) private var showPrivacy = true
    @AppStorage(StartPageSettings.backgroundKey) private var styleRaw = StartPageBackgroundStyle.standard.rawValue
    @ObservedObject private var store = StartPageBackgroundStore.shared

    private let swatchColumns = [GridItem(.adaptive(minimum: 74), spacing: 12)]

    var body: some View {
        CompatNavigationStack {
            Form {
                Section("Sections") {
                    Toggle(isOn: $showFavorites) { Label("Favorites", systemImage: "star") }
                    Toggle(isOn: $showFrequent) { Label("Frequently Visited", systemImage: "clock.arrow.circlepath") }
                    Toggle(isOn: $showPrivacy) { Label("Privacy Report", systemImage: "shield.lefthalf.filled") }
                }
                Section("Background") {
                    LazyVGrid(columns: swatchColumns, spacing: 12) {
                        ForEach(StartPageBackgroundStyle.allCases.filter { $0 != .photo }) { style in
                            swatch(style)
                        }
                    }
                    .padding(.vertical, 6)
                    CompatPhotoPicker(onPick: { data in
                        guard let image = UIImage(data: data) else { return }
                        store.setImage(image)
                        styleRaw = StartPageBackgroundStyle.photo.rawValue
                    }) {
                        Label(store.savedPhotoExists ? "Change Photo…" : "Choose Photo…", systemImage: "photo")
                    }
                    if store.savedPhotoExists {
                        Button {
                            styleRaw = StartPageBackgroundStyle.photo.rawValue
                        } label: {
                            Label("Use Photo", systemImage: styleRaw == StartPageBackgroundStyle.photo.rawValue
                                  ? "checkmark.circle.fill" : "circle")
                        }
                        Button(role: .destructive) {
                            store.setImage(nil)
                            if styleRaw == StartPageBackgroundStyle.photo.rawValue {
                                styleRaw = StartPageBackgroundStyle.standard.rawValue
                            }
                        } label: {
                            Label("Remove Photo", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("Customize Start Page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .compatMediumLargeDetents()
    }

    private func swatch(_ style: StartPageBackgroundStyle) -> some View {
        let selected = styleRaw == style.rawValue
        let (a, b) = style.washes(dark: false)
        return Button {
            if !selected { Haptics.selection() }
            styleRaw = style.rawValue
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [a, b], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor : Color(.separator), lineWidth: selected ? 3 : 0.5)
                    )
                Text(style.title)
                    .font(.caption)
                    .foregroundColor(.primary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A text shadow applied only when `enabled` (a `.clear` shadow is still rendered: an offscreen pass for nothing).
private struct OptionalTextShadow: ViewModifier {
    let enabled: Bool
    let opacity: Double
    let radius: CGFloat

    func body(content: Content) -> some View {
        if enabled {
            content.shadow(color: .black.opacity(opacity), radius: radius)
        } else {
            content
        }
    }
}
