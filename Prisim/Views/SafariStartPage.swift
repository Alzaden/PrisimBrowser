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

    @ObservedObject private var report = PrivacyReportStore.shared
    @ObservedObject private var background = StartPageBackgroundStore.shared
    @AppStorage(StartPageSettings.showFavoritesKey) private var showFavorites = true
    @AppStorage(StartPageSettings.showFrequentKey) private var showFrequent = true
    @AppStorage(StartPageSettings.showPrivacyKey) private var showPrivacy = true
    /// Observed so a background change re-renders the labels' legibility shadows.
    @AppStorage(StartPageSettings.backgroundKey) private var backgroundStyleRaw = StartPageBackgroundStyle.standard.rawValue
    @State private var showAllFavorites = false
    @State private var showCustomize = false
    @Environment(\.colorScheme) private var colorScheme

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4)

    /// Frequently visited sites: the most visited hosts in history that aren't already favorites.
    private var frequentlyVisited: [(title: String, url: String)] {
        guard !tab.isPrivate else { return [] }
        var counts: [String: (count: Int, title: String, url: String)] = [:]
        for entry in historyManager.entries.prefix(600) {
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
        let favoriteHosts = Set(bookmarksManager.bookmarks.compactMap { FaviconStore.key(for: $0.urlString) })
        return counts.values
            .filter { !favoriteHosts.contains(FaviconStore.key(for: $0.url) ?? "") }
            .sorted { $0.count > $1.count }
            .prefix(8)
            .map { (Self.siteName(from: $0.title), $0.url) }
    }

    private static func siteName(from host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count >= 2 else { return host }
        let name = parts[parts.count - 2]
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    var body: some View {
        if tab.showsFavoritesPage {
            // Computed once per render (it walks up to 600 history entries, parsing each URL).
            let frequent = showFrequent ? frequentlyVisited : []
            ZStack {
                StartPageBackground(isPrivate: tab.isPrivate)
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        if tab.isPrivate { privateBrowsingCard }
                        if showFavorites { favoritesSection }
                        if !frequent.isEmpty { frequentSection(frequent) }
                        if showPrivacy { privacyReportSection }
                        editButton
                    }
                    .padding(.leading, leadingInset + 20)
                    .padding(.trailing, trailingInset + 20)
                    .padding(.top, topInset + 28)
                    .padding(.bottom, bottomInset + 28)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }
                .compatScrollDismissesKeyboardImmediately()
                .hidesTopScrollEdgeEffect()
            }
            .environment(\.colorScheme, tab.isPrivate ? .dark : colorScheme)
            .sheet(isPresented: $showCustomize) {
                StartPageCustomizeView()
            }
            .accessibilityIdentifier("StartPage")
        }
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
        .modifier(OptionalTextShadow(enabled: background.hasImage, opacity: 0.35, radius: 3))
    }

    private func favoritesToggle(total: Int) -> (label: String, action: () -> Void)? {
        guard total > 8 else { return nil }
        let label = showAllFavorites ? "Show Less" : "Show All"
        return (label, {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { showAllFavorites.toggle() }
        })
    }

    private var favoritesSection: some View {
        let all = bookmarksManager.bookmarks
        let shown = showAllFavorites ? all : Array(all.prefix(8))
        return VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Favorites", trailing: favoritesToggle(total: all.count))
            if all.isEmpty {
                Text("Add bookmarks from the More (…) menu and they'll appear here.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                LazyVGrid(columns: columns, alignment: .center, spacing: 18) {
                    ForEach(shown) { item in
                        StartPageTile(title: item.title, urlString: item.urlString, isPrivate: tab.isPrivate,
                                      onOpen: { tab.navigate(to: item.urlString) },
                                      onRemove: { bookmarksManager.toggleBookmark(title: item.title, urlString: item.urlString) },
                                      labelShadow: background.hasImage)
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
                                  labelShadow: background.hasImage)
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
            showCustomize = true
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

/// One app-like favorite tile: a rounded-square site icon and its name.
private struct StartPageTile: View {
    let title: String
    let urlString: String
    let isPrivate: Bool
    let onOpen: () -> Void
    var onRemove: (() -> Void)? = nil
    var onAddFavorite: (() -> Void)? = nil
    var labelShadow: Bool = false

    var body: some View {
        Button(action: onOpen) {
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
            if let onRemove {
                Button(role: .destructive, action: onRemove) { Label("Remove from Favorites", systemImage: "trash") }
            }
        }
        .accessibilityLabel(title)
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

    var hasImage: Bool { StartPageBackgroundStyle.current == .photo && image != nil }

    private static var fileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Prisim", isDirectory: true)
            .appendingPathComponent("start_background.jpg")
    }

    /// The saved photo (up to 2000px) used to be read and decoded synchronously the first time the Start Page was
    /// built (at launch), even with a preset background selected. It now loads and decodes off the main thread.
    private init() {
        guard let url = Self.fileURL else { return }
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
                return image.preparingForDisplay() ?? image
            }.value
            // A photo picked (or removed) meanwhile wins.
            guard let self, self.setGeneration == 0, self.image == nil, let loaded else { return }
            self.image = loaded
        }
    }

    /// Bumped on every `setImage`, so only the latest pick lands when two overlap.
    private var setGeneration = 0

    /// Downscales, JPEG-encodes and writes the photo off the main thread (a full-size camera photo used to be
    /// encoded synchronously on the main actor).
    func setImage(_ newImage: UIImage?) {
        guard let url = Self.fileURL else { return }
        setGeneration += 1
        let generation = setGeneration
        Task { @MainActor [weak self] in
            let saved = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let newImage, let data = newImage.preparingThumbnail(of: Self.fittedSize(newImage.size))?
                    .jpegData(compressionQuality: 0.85) ?? newImage.jpegData(compressionQuality: 0.85) else {
                    try? FileManager.default.removeItem(at: url)
                    return nil
                }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
                return UIImage(data: data).map { $0.preparingForDisplay() ?? $0 }
            }.value
            guard let self, generation == self.setGeneration else { return }
            self.image = saved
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
                        Label(store.image == nil ? "Choose Photo…" : "Change Photo…", systemImage: "photo")
                    }
                    if store.image != nil {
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
