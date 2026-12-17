import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Bookmarks & Favorites Grid

struct BookmarksView: View {
    @ObservedObject var bookmarksManager: BookmarksManager
    let onSelectURL: (String) -> Void
    /// Reading List row (Library): opens an item (offline copy when `offline` is true). Hidden when nil.
    var onOpenReadingItem: ((ReadingListItem, _ offline: Bool) -> Void)? = nil
    @ObservedObject private var readingList = ReadingListManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showImporter = false
    @State private var exportDocument: BookmarksHTMLDocument?
    @State private var importMessage: String?
    @State private var importTask: Task<Void, Never>?

    private let columns = [GridItem(.adaptive(minimum: 84), spacing: 14)]

    var body: some View {
        CompatNavigationStack {
            List {
                if let onOpenReadingItem {
                    Section {
                        NavigationLink {
                            ReadingListView(embedded: true) { item, offline in
                                onOpenReadingItem(item, offline)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                Label("Reading List", systemImage: "eyeglasses")
                                Spacer()
                                if readingList.unreadCount > 0 {
                                    Text("\(readingList.unreadCount)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
                if !bookmarksManager.bookmarks.isEmpty {
                    Section("Favorites") {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(bookmarksManager.bookmarks.prefix(8)) { item in
                                Button {
                                    onSelectURL(item.urlString)
                                    dismiss()
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .fill(Color(.secondarySystemFill))
                                                .frame(width: 56, height: 56)
                                            Text(String(item.title.prefix(1)).uppercased())
                                                .font(.title2.bold())
                                                .foregroundColor(.accentColor)
                                        }
                                        Text(item.title)
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 6)
                    }

                    Section("All Bookmarks (\(bookmarksManager.bookmarks.count))") {
                        ForEach(bookmarksManager.bookmarks) { item in
                            Button {
                                onSelectURL(item.urlString)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.body.weight(.medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(item.urlString)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete(perform: bookmarksManager.delete)
                    }
                } else {
                    Text("No bookmarks yet. Long-press the Bookmarks button and choose Add Bookmark.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            showImporter = true
                        } label: {
                            Label("Import Bookmarks (HTML)…", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            exportDocument = BookmarksHTMLDocument(html: NetscapeBookmarks.export(bookmarksManager.bookmarks))
                        } label: {
                            Label("Export Bookmarks (HTML)…", systemImage: "square.and.arrow.up")
                        }
                        .disabled(bookmarksManager.bookmarks.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Import or Export Bookmarks")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.html, .plainText]) { result in
                importBookmarks(result)
            }
            .fileExporter(
                isPresented: Binding(get: { exportDocument != nil }, set: { if !$0 { exportDocument = nil } }),
                document: exportDocument,
                contentType: .html,
                defaultFilename: "Prisim Bookmarks"
            ) { result in
                if case .failure(let error) = result {
                    importMessage = "Couldn't export bookmarks: \(error.localizedDescription)"
                }
                exportDocument = nil
            }
            .alert(
                "Bookmarks",
                isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })
            ) {
                Button("OK", role: .cancel) { importMessage = nil }
            } message: {
                Text(importMessage ?? "")
            }
        }
    }

    /// Reads a Netscape bookmark file (exported by any browser) and adds the bookmarks that aren't saved yet.
    private func importBookmarks(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            importMessage = "Couldn't open the file: \(error.localizedDescription)"
        case .success(let url):
            importTask?.cancel()
            importTask = Task { @MainActor in
                let entries = await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url) else {
                        return nil as [(title: String, url: String, added: Date?)]?
                    }
                    let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                    return NetscapeBookmarks.parse(html)
                }.value
                guard !Task.isCancelled else { return }
                importTask = nil
                guard let entries else {
                    importMessage = "Couldn't read the file."
                    return
                }
                guard !entries.isEmpty else {
                    importMessage = "No bookmarks found. Choose an HTML bookmarks file exported from a browser."
                    return
                }
                let added = bookmarksManager.importBookmarks(entries)
                importMessage = added == 0
                    ? "All \(entries.count) bookmarks are already saved."
                    : "Imported \(added) bookmark\(added == 1 ? "" : "s")."
            }
        }
    }
}

// MARK: - Browsing History

struct HistoryView: View {
    @ObservedObject var historyManager: HistoryManager
    let onSelectURL: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filtered: [HistoryEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return historyManager.entries }
        return historyManager.entries.filter {
            $0.title.range(of: q, options: .caseInsensitive) != nil
                || $0.urlString.range(of: q, options: .caseInsensitive) != nil
        }
    }

    var body: some View {
        // Filtered once per render (it was evaluated for the empty check, the list and every delete).
        let filtered = self.filtered
        CompatNavigationStack {
            List {
                if filtered.isEmpty {
                    Text(searchText.isEmpty ? "No browsing history yet." : "No matching history.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(filtered) { entry in
                        Button {
                            onSelectURL(entry.urlString)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.body.weight(.medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                HStack {
                                    Text(entry.urlString)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(entry.visitedAt.formatted(date: .omitted, time: .shortened))
                                }
                                .font(.caption)
                                .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onDelete { offsets in
                        // Offsets refer to the filtered list, not `entries`, so delete by ID.
                        let ids = Set(offsets.map { filtered[$0].id })
                        historyManager.delete(ids: ids)
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search history")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !historyManager.entries.isEmpty {
                        Button("Clear", role: .destructive) {
                            historyManager.clearAll()
                        }
                        .foregroundColor(.red)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Downloads

struct DownloadsView: View {
    @ObservedObject var downloadManager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var shareURL: URL?

    var body: some View {
        CompatNavigationStack {
            List {
                if downloadManager.downloads.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text("No Downloads Yet")
                            .font(.headline)
                        Text("Downloaded files are saved to On My iPhone → Prisim → Downloads.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ForEach(downloadManager.downloads) { item in
                        DownloadRowView(
                            item: item,
                            downloadManager: downloadManager,
                            onShare: { shareURL = $0 },
                            onOpenOffline: { url in
                                NotificationCenter.default.post(name: OfflinePageSaver.openArchiveNotification, object: url)
                                dismiss()
                            }
                        )
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                downloadManager.removeDownload(item)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    ShareSheet(items: [url])
                }
            }
        }
    }
}

/// One download with explicit controls for its state:
/// running → Pause (URLSession) + Stop; paused → Resume + Stop; failed / cancelled → Retry + Delete;
/// finished → Share / Save + Delete.
struct DownloadRowView: View {
    let item: DownloadItem
    @ObservedObject var downloadManager: DownloadManager
    let onShare: (URL) -> Void
    /// Opens a saved `.webarchive` offline in the current tab.
    var onOpenOffline: ((URL) -> Void)? = nil

    /// A finished download whose file was moved or deleted outside Prisim (e.g. in the Files app).
    private var isFileMissing: Bool {
        guard item.isCompleted, let url = item.destinationURL else { return false }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    private var iconName: String {
        if item.isCompleted { return isFileMissing ? "doc.badge.ellipsis" : "doc.fill" }
        if item.errorMessage != nil { return "exclamationmark.circle.fill" }
        if item.isCancelled { return "xmark.circle.fill" }
        if item.isPaused { return "pause.circle.fill" }
        return "arrow.down.circle.fill"
    }

    private var iconColor: Color {
        if item.isCompleted { return isFileMissing ? .secondary : .accentColor }
        if item.errorMessage != nil { return .red }
        if item.isCancelled || item.isPaused { return .orange }
        return .secondary
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 20))
                .foregroundColor(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.filename)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                status
            }

            Spacer(minLength: 6)

            controls
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var status: some View {
        if item.isCompleted {
            Text(isFileMissing ? "File moved or deleted"
                 : OfflinePageSaver.isWebArchive(item.destinationURL) ? "Saved page · opens offline" : "Saved to Files")
                .font(.caption2)
                .foregroundColor(isFileMissing ? .secondary : .green)
        } else if let err = item.errorMessage {
            Text(err)
                .font(.caption)
                .foregroundColor(.red)
                .lineLimit(2)
        } else if item.isCancelled {
            Text("Cancelled")
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: item.progress)
                    .tint(item.isPaused ? .orange : .accentColor)
                Text(item.isPaused ? "Paused · \(Int(item.progress * 100))%" : "\(Int(item.progress * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 14) {
            if item.isActive {
                if item.isPaused {
                    controlButton("play.fill", label: "Resume", tint: .accentColor) {
                        downloadManager.resumeDownload(item)
                    }
                } else if downloadManager.canPause(item) {
                    controlButton("pause.fill", label: "Pause", tint: .accentColor) {
                        downloadManager.pauseDownload(item)
                    }
                }
                controlButton("stop.fill", label: "Stop", tint: .red) {
                    downloadManager.stopDownload(item)
                }
            } else if item.isFailedOrCancelled {
                if item.canRetry {
                    controlButton("arrow.clockwise", label: "Retry", tint: .accentColor) {
                        downloadManager.retryDownload(item)
                    }
                }
                deleteButton
            } else {
                if let url = item.destinationURL, !isFileMissing, OfflinePageSaver.isWebArchive(url), let onOpenOffline {
                    controlButton("safari", label: "Open Offline", tint: .accentColor) {
                        onOpenOffline(url)
                    }
                }
                if let url = item.destinationURL, !isFileMissing {
                    controlButton("square.and.arrow.up", label: "Share or Save", tint: .accentColor) {
                        onShare(url)
                    }
                } else if item.canRetry {
                    controlButton("arrow.clockwise", label: "Download Again", tint: .accentColor) {
                        downloadManager.retryDownload(item)
                    }
                }
                deleteButton
            }
        }
    }

    private var deleteButton: some View {
        controlButton("trash", label: "Delete", tint: .red) {
            downloadManager.removeDownload(item)
        }
    }

    /// Borderless so each control in the row gets its own tap (a List row would otherwise fire them all).
    private func controlButton(_ systemImage: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 32, height: 32)
                .background(Circle().fill(tint.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

// MARK: - Reader Mode

struct ReaderArticle: Identifiable, Decodable {
    let id = UUID()
    let title: String
    let url: String
    let blocks: [ReaderBlock]

    enum CodingKeys: String, CodingKey {
        case title, url, blocks
    }
}

struct ReaderBlock: Identifiable, Decodable {
    let id = UUID()
    let tag: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case tag, text
    }
}

struct ReaderModeView: View {
    let article: ReaderArticle
    @Environment(\.dismiss) private var dismiss
    @State private var fontSize: CGFloat = 17

    var body: some View {
        CompatNavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(article.title)
                        .font(.system(size: fontSize + 7, weight: .bold, design: .serif))
                        .foregroundColor(.primary)

                    if let host = URL(string: article.url)?.host {
                        Text(host)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Divider()

                    ForEach(article.blocks) { block in
                        if block.tag == "h1" || block.tag == "h2" || block.tag == "h3" {
                            Text(block.text)
                                .font(.system(size: fontSize + 2, weight: .semibold, design: .serif))
                                .foregroundColor(.primary)
                                .padding(.top, 6)
                        } else if block.tag == "blockquote" {
                            Text(block.text)
                                .font(.system(size: fontSize, design: .serif))
                                .italic()
                                .foregroundColor(.primary.opacity(0.85))
                                .padding(.leading, 12)
                                .overlay(
                                    Rectangle()
                                        .fill(Color.accentColor)
                                        .frame(width: 3),
                                    alignment: .leading
                                )
                        } else {
                            Text(block.text)
                                .font(.system(size: fontSize, design: .serif))
                                .foregroundColor(.primary)
                                .lineSpacing(5)
                        }
                    }
                }
                .padding(20)
            }
            .background(Color(.systemBackground))
            .navigationTitle("Reader View")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("A-") { fontSize = max(13, fontSize - 2) }
                    Button("A+") { fontSize = min(28, fontSize + 2) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - iOS Share Sheet

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Site Settings (Permissions & Cookie Usage)

struct SiteSettingsView: View {
    let host: String
    let isHTTPS: Bool
    @ObservedObject var siteSettingsManager: SiteSettingsManager
    /// True when pushed inside another NavigationStack (from All Site Settings).
    var embedded: Bool = false
    /// Opened from a Private tab: changes apply to Private tabs only and are never saved.
    var isPrivate: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var config: SitePermissionConfig
    /// Website Dark Mode per-site choice (its own store, keyed by host).
    @ObservedObject private var darkModeStore = WebsiteDarkMode.shared
    @State private var cookies: [HTTPCookie] = []
    @State private var dataTypes: [String] = []
    @State private var isLoadingStorage = true
    @State private var clearedBanner = false

    init(host: String, isHTTPS: Bool, siteSettingsManager: SiteSettingsManager, embedded: Bool = false, isPrivate: Bool = false) {
        self.host = host
        self.isHTTPS = isHTTPS
        self.siteSettingsManager = siteSettingsManager
        self.embedded = embedded
        self.isPrivate = isPrivate
        _config = State(initialValue: siteSettingsManager.config(forHost: host, isPrivate: isPrivate))
    }

    var body: some View {
        OptionalNavigationStack(embedded: embedded) {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: isHTTPS ? "lock.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(isHTTPS ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.isEmpty ? "Current Page" : host)
                                .font(.headline)
                            Text(isHTTPS ? "Connection is secure (HTTPS)" : "Connection is not secure")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    Picker(selection: $config.camera) {
                        ForEach(SitePermissionState.allCases) { state in
                            Text(state.label).tag(state)
                        }
                    } label: {
                        Label("Camera", systemImage: "camera.fill")
                    }

                    Picker(selection: $config.microphone) {
                        ForEach(SitePermissionState.allCases) { state in
                            Text(state.label).tag(state)
                        }
                    } label: {
                        Label("Microphone", systemImage: "mic.fill")
                    }

                    Picker(selection: $config.popups) {
                        Text("Allow").tag(SitePermissionState.allow)
                        Text("Block").tag(SitePermissionState.deny)
                    } label: {
                        Label("Pop-ups & Redirects", systemImage: "rectangle.on.rectangle.slash")
                    }

                    Picker(selection: Binding(
                        get: { config.location ?? .ask },
                        set: { config.location = $0 }
                    )) {
                        ForEach(SitePermissionState.allCases) { state in
                            Text(state.label).tag(state)
                        }
                    } label: {
                        Label("Location", systemImage: "location.fill")
                    }

                    if WebsiteDarkMode.isAvailable && !host.isEmpty {
                        Picker(selection: Binding(
                            get: { darkModeStore.mode(forHost: host) },
                            set: { darkModeStore.setMode($0, forHost: host) }
                        )) {
                            ForEach(WebsiteDarkMode.SiteMode.allCases) { mode in
                                Text(mode == .default
                                     ? "Default (\(darkModeStore.isGloballyEnabled ? "On" : "Off"))"
                                     : mode.title)
                                    .tag(mode)
                            }
                        } label: {
                            Label("Website Dark Mode", systemImage: "moon.fill")
                        }
                    }

                    Toggle(isOn: $config.javascriptEnabled) {
                        Label("JavaScript", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                } header: {
                    Text("Permissions")
                } footer: {
                    Text(isPrivate
                         ? "Private Browsing: these changes apply to Private tabs only and are forgotten when they close."
                         : "Camera & Microphone changes apply immediately. JavaScript changes apply on next page load.")
                }

                Section {
                    if isLoadingStorage {
                        HStack {
                            ProgressView()
                                .controlSize(.small)
                            Text("Checking cookies & storage...")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        HStack {
                            Label("Cookies in Use", systemImage: "tray.full.fill")
                            Spacer()
                            Text("\(cookies.count)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                        }

                        if !dataTypes.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Stored Site Data")
                                    .font(.subheadline)
                                Text(dataTypes.joined(separator: " • "))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        if !cookies.isEmpty {
                            DisclosureGroup("View Cookies (\(cookies.count))") {
                                ForEach(cookies, id: \.agIdentity) { cookie in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cookie.name)
                                            .font(.caption.weight(.semibold))
                                        Text(cookie.value)
                                            .font(.caption2.monospaced())
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        Button(role: .destructive) {
                            Task { await clearSiteStorage() }
                        } label: {
                            Label("Clear Site Cookies & Data", systemImage: "trash")
                        }
                        .disabled(cookies.isEmpty && dataTypes.isEmpty)

                        if clearedBanner {
                            Label("Site cookies & storage cleared", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }

                    NavigationLink {
                        CookieManagerView(embedded: true)
                    } label: {
                        Label("All Websites Cookies & Data", systemImage: "globe")
                    }
                } header: {
                    Text("Cookies & Storage Usage")
                }

                SiteContentBlockingToggleSection(host: host)

                Section {
                    Button("Reset Permissions for This Site") {
                        siteSettingsManager.resetSite(host, isPrivate: isPrivate)
                        config = siteSettingsManager.config(forHost: host, isPrivate: isPrivate)
                    }
                    .foregroundColor(.orange)
                }
            }
            .navigationTitle("Site Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !embedded {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .onChange(of: config) { newValue in
                siteSettingsManager.updateConfig(newValue, isPrivate: isPrivate)
            }
            .task {
                await loadSiteStorage()
            }
        }
    }

    private func loadSiteStorage() async {
        isLoadingStorage = true
        let store = WKWebsiteDataStore.default()
        let allCookies = await store.httpCookieStore.allCookies()
        let normalized = host.lowercased()
        cookies = allCookies.filter { cookie in
            let dom = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return !normalized.isEmpty && (normalized == dom || normalized.hasSuffix("." + dom) || dom.hasSuffix("." + normalized))
        }

        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let matching = records.filter { rec in
            let name = rec.displayName.lowercased()
            return !normalized.isEmpty && (normalized == name || normalized.hasSuffix("." + name) || name.hasSuffix("." + normalized))
        }
        let rawTypes = Set(matching.flatMap(\.dataTypes))
        // Several WebKit types share a name (disk and memory cache are both "Cache").
        dataTypes = Set(rawTypes.map { Self.friendlyDataType($0) }).sorted()
        isLoadingStorage = false
    }

    private func clearSiteStorage() async {
        let store = WKWebsiteDataStore.default()
        for cookie in cookies {
            await store.httpCookieStore.deleteCookie(cookie)
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let normalized = host.lowercased()
        let matching = records.filter { rec in
            let name = rec.displayName.lowercased()
            return !normalized.isEmpty && (normalized == name || normalized.hasSuffix("." + name) || name.hasSuffix("." + normalized))
        }
        if !matching.isEmpty {
            await store.removeData(ofTypes: types, for: matching)
        }
        await loadSiteStorage()
        clearedBanner = true
    }

    private static func friendlyDataType(_ raw: String) -> String {
        switch raw {
        case WKWebsiteDataTypeCookies: return "Cookies"
        case WKWebsiteDataTypeLocalStorage: return "Local Storage"
        case WKWebsiteDataTypeSessionStorage: return "Session Storage"
        case WKWebsiteDataTypeIndexedDBDatabases: return "IndexedDB"
        case WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache: return "Cache"
        case WKWebsiteDataTypeServiceWorkerRegistrations: return "Service Workers"
        default: return raw.replacingOccurrences(of: "WKWebsiteDataType", with: "")
        }
    }
}

struct AllSiteSettingsView: View {
    @ObservedObject var siteSettingsManager: SiteSettingsManager

    var body: some View {
        Form {
            Section {
                Picker(selection: $siteSettingsManager.defaultCamera) {
                    ForEach(SitePermissionState.allCases) { state in
                        Text(state.label).tag(state)
                    }
                } label: {
                    Label("Camera", systemImage: "camera.fill")
                }

                Picker(selection: $siteSettingsManager.defaultMicrophone) {
                    ForEach(SitePermissionState.allCases) { state in
                        Text(state.label).tag(state)
                    }
                } label: {
                    Label("Microphone", systemImage: "mic.fill")
                }

                Picker(selection: $siteSettingsManager.defaultPopups) {
                    Text("Allow").tag(SitePermissionState.allow)
                    Text("Block").tag(SitePermissionState.deny)
                } label: {
                    Label("Pop-ups & Redirects", systemImage: "rectangle.on.rectangle.slash")
                }
            } header: {
                Text("Default Permissions (All Sites)")
            }

            Section {
                if siteSettingsManager.sortedSites.isEmpty {
                    Text("No custom per-site permissions yet. Open any site's ⋯ menu → Site Settings to customize.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(siteSettingsManager.sortedSites) { site in
                        NavigationLink {
                            SiteSettingsView(
                                host: site.host,
                                isHTTPS: true,
                                siteSettingsManager: siteSettingsManager,
                                embedded: true
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(site.host)
                                    .font(.body.weight(.medium))
                                Text("Cam: \(site.camera.label) • Mic: \(site.microphone.label) • JS: \(site.javascriptEnabled ? "On" : "Off")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                siteSettingsManager.resetSite(site.host)
                            } label: {
                                Label("Reset", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("Customized Websites")
            }

            ContentBlockingExceptionsSection()

            Section {
                NavigationLink {
                    CookieManagerView(embedded: true)
                } label: {
                    Label("Cookies & Site Data Usage", systemImage: "tray.full.fill")
                }
            } header: {
                Text("Storage & Cookies")
            }
        }
        .navigationTitle("Site Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Navigation helper

/// Wraps content in a NavigationStack (NavigationView on iOS 15) only when presented on its own (e.g. as a sheet).
/// When pushed from another stack, nesting a second NavigationStack breaks the navigation bar.
struct OptionalNavigationStack<Content: View>: View {
    let embedded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if embedded {
            content()
        } else {
            CompatNavigationStack { content() }
        }
    }
}

// MARK: - Favorites start page (On App Launch → Open to Favorites)

/// Classic Favorites page shown over a blank tab opened by On App Launch → Open to Favorites, until something
/// loads in it. Same tiles as the Bookmarks sheet's Favorites grid, on the system background.
struct ClassicFavoritesStartView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var bookmarksManager: BookmarksManager
    var topInset: CGFloat = 0
    var leadingInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var trailingInset: CGFloat = 0

    private let columns = [GridItem(.adaptive(minimum: 76), spacing: 14)]

    var body: some View {
        if tab.showsFavoritesPage && tab.urlString.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Favorites")
                        .font(.title2.bold())
                        .foregroundColor(.primary)
                    if bookmarksManager.bookmarks.isEmpty {
                        Text("No bookmarks yet. Long-press the Bookmarks button and choose Add Bookmark.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(bookmarksManager.bookmarks) { item in
                                Button {
                                    tab.navigate(to: item.urlString)
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .fill(Color(.secondarySystemFill))
                                                .frame(width: 56, height: 56)
                                            Text(String(item.title.prefix(1)).uppercased())
                                                .font(.title2.bold())
                                                .foregroundColor(.accentColor)
                                        }
                                        Text(item.title)
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        bookmarksManager.toggleBookmark(title: item.title, urlString: item.urlString)
                                    } label: {
                                        Label("Remove from Favorites", systemImage: "star.slash")
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.leading, leadingInset + 20)
                .padding(.trailing, trailingInset + 20)
                .padding(.top, topInset + 24)
                .padding(.bottom, bottomInset + 24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemBackground).ignoresSafeArea())
            .accessibilityIdentifier("FavoritesStartPage")
        }
    }
}
