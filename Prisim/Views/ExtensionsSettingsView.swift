import SwiftUI
import UniformTypeIdentifiers

/// Installed WebExtensions: enable/disable, delete, run the toolbar action, and import new ones.
/// Pushed inside the Settings `NavigationStack` (and shown in its own stack from the page menu).
struct ExtensionsSettingsView: View {
    @ObservedObject var userscriptManager: UserscriptManager
    @ObservedObject private var manager = WebExtensionManager.shared
    @State private var showImporter = false
    @State private var showLinkInstaller = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    /// A discouraged extension (Dark Reader) picked in the file importer, waiting for "Install Anyway".
    @State private var discouragedImport: DiscouragedInstall<URL>?

    private static var importTypes: [UTType] {
        var types: [UTType] = [.folder, .zip]
        for ext in ["xpi", "crx"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }

    var body: some View {
        extensionsList
            .navigationTitle("Extensions / Userscripts")
    }

    private var extensionsList: some View {
        List {
            Section {
                NavigationLink {
                    UserscriptsView(userscriptManager: userscriptManager, embedded: true)
                } label: {
                    HStack {
                        Label("Userscripts", systemImage: "puzzlepiece.extension.fill")
                        Spacer()
                        Text("\(userscriptManager.scripts.filter(\.isEnabled).count) active")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Userscripts")
            }

            if WebExtensionManager.isSupported {
                Section {
                    NavigationLink {
                        ExtensionHubView()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Extension Hub")
                                Text("Curated extensions that work well in Prisim. One tap to install.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } icon: {
                            Image(systemName: "square.grid.2x2.fill")
                        }
                    }
                }

                Section {
                    Button {
                        showImporter = true
                    } label: {
                        HStack {
                            Label("Import Extension (.zip / .crx / Folder)", systemImage: "square.and.arrow.down")
                            if isImporting {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isImporting)

                    Button {
                        showLinkInstaller = true
                    } label: {
                        Label("Install from Link", systemImage: "link")
                    }
                    .disabled(isImporting)
                } footer: {
                    Text("Import an unpacked extension folder or a packaged .zip, .xpi or .crx file, or paste a Chrome Web Store, Firefox Add-ons or direct download link.")
                }

                Section {
                    if manager.extensions.isEmpty {
                        Text("No extensions installed.")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(manager.extensions) { item in
                            row(for: item)
                        }
                    }
                } header: {
                    Text("Installed WebExtensions")
                }
            } else {
                Section {
                    Label("WebExtensions require iOS 18.4 or later.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.importTypes) { result in
            switch result {
            case .success(let url):
                importExtension(from: url)
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showLinkInstaller) {
            InstallExtensionFromLinkSheet(manager: manager)
        }
        .discouragedInstallAlert($discouragedImport) { url in
            importExtension(from: url, allowDiscouraged: true)
        }
        .alert("Couldn’t Import Extension", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func row(for item: InstalledWebExtension) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body)
                if !item.version.isEmpty {
                    Text("Version \(item.version)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let removed = item.sanitizedPermissions, !removed.isEmpty {
                    Text("Unsupported on iOS: \(removed.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let error = manager.loadErrors[item.id] {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            Spacer()
            if item.isEnabled, let optionsURL = manager.optionsPageURL(for: item.id) {
                Button {
                    if manager.openInNewTab(optionsURL) {
                        NotificationCenter.default.post(name: .prisimExtensionPageDidOpen, object: nil)
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .imageScale(.large)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Extension Settings"))
            }
            if item.isEnabled {
                Button {
                    manager.performAction(for: item.id)
                } label: {
                    Image(systemName: "play.circle")
                        .imageScale(.large)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Open Extension Popup"))
            }
            Toggle("Enabled", isOn: Binding(
                get: { item.isEnabled },
                set: { manager.setEnabled($0, for: item.id) }
            ))
            .labelsHidden()
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                manager.delete(id: item.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @MainActor
    private func importExtension(from url: URL, allowDiscouraged: Bool = false) {
        isImporting = true
        Task {
            do {
                try await manager.importExtension(from: url, allowDiscouraged: allowDiscouraged)
            } catch WebExtensionInstallError.discouraged(let name, let warning) {
                discouragedImport = DiscouragedInstall(name: name, warning: warning, payload: url)
            } catch {
                errorMessage = error.localizedDescription
            }
            isImporting = false
        }
    }
}

/// Paste a Chrome Web Store / Firefox Add-ons page or a direct package link; downloads and installs it.
private struct InstallExtensionFromLinkSheet: View {
    @ObservedObject var manager: WebExtensionManager
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var isInstalling = false
    @State private var errorMessage: String?
    @State private var discouraged: DiscouragedInstall<String>?
    @FocusState private var isFieldFocused: Bool

    private var trimmedLink: String {
        link.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    TextField("https://", text: $link)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.go)
                        .focused($isFieldFocused)
                        .disabled(isInstalling)
                        .onSubmit(install)
                        .onChange(of: link) { _ in errorMessage = nil }
                } header: {
                    Text("Extension Link")
                } footer: {
                    Text("Paste a Chrome Web Store or Firefox Add-ons page, or a direct link to a .zip, .crx or .xpi file.")
                }

                if isInstalling {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Downloading and installing…")
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Label {
                            Text(errorMessage)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .foregroundColor(.red)
                    } header: {
                        Text("Couldn’t Install Extension")
                    }
                }
            }
            .navigationTitle("Install from Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isInstalling)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Install", action: install)
                        .compatFontWeight(.semibold)
                        .disabled(isInstalling || trimmedLink.isEmpty)
                }
            }
            .interactiveDismissDisabled(isInstalling)
            .onAppear { isFieldFocused = true }
            .discouragedInstallAlert($discouraged) { link in
                install(link, allowDiscouraged: true)
            }
        }
    }

    private func install() {
        guard !isInstalling, !trimmedLink.isEmpty else { return }
        install(trimmedLink, allowDiscouraged: false)
    }

    private func install(_ rawURL: String, allowDiscouraged: Bool) {
        isFieldFocused = false
        errorMessage = nil
        isInstalling = true
        Task { @MainActor in
            do {
                try await manager.installFromURL(rawURL, allowDiscouraged: allowDiscouraged)
                isInstalling = false
                dismiss()
            } catch WebExtensionInstallError.discouraged(let name, let warning) {
                isInstalling = false
                discouraged = DiscouragedInstall(name: name, warning: warning, payload: rawURL)
            } catch {
                errorMessage = error.localizedDescription
                isInstalling = false
            }
        }
    }
}


// MARK: - Discouraged extensions (Dark Reader)

/// An install that was stopped because the extension is on the Hub's discouraged list.
struct DiscouragedInstall<Payload>: Identifiable {
    let id = UUID()
    let name: String
    let warning: String
    let payload: Payload
}

private extension View {
    /// Warns before installing a discouraged extension; "Install Anyway" calls `retry` with the original payload.
    func discouragedInstallAlert<Payload>(
        _ item: Binding<DiscouragedInstall<Payload>?>,
        retry: @escaping (Payload) -> Void
    ) -> some View {
        alert(
            Text("Install \(item.wrappedValue?.name ?? "Extension")?"),
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            presenting: item.wrappedValue
        ) { pending in
            Button("Use Website Dark Mode", role: .cancel) {}
            Button("Install Anyway", role: .destructive) { retry(pending.payload) }
        } message: { pending in
            Text(pending.warning)
        }
    }
}

// MARK: - Extension Hub

/// Curated, verified extensions from `extension_hub.json`, grouped by category with one-tap install.
struct ExtensionHubView: View {
    @ObservedObject private var manager = WebExtensionManager.shared
    @State private var query = ""
    @State private var installing: Set<String> = []
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    private let catalog = ExtensionHubCatalog.shared

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredCategories: [(category: ExtensionHubCatalog.Category, entries: [ExtensionHubCatalog.Entry])] {
        let needle = trimmedQuery.lowercased()
        return catalog.categories.compactMap { category in
            let entries = needle.isEmpty || category.title.lowercased().contains(needle)
                ? category.extensions
                : category.extensions.filter {
                    $0.name.lowercased().contains(needle) || $0.summary.lowercased().contains(needle)
                }
            return entries.isEmpty ? nil : (category, entries)
        }
    }

    /// Discouraged extensions to warn about: always while browsing, and when a search mentions them.
    private var visibleWarnings: [ExtensionHubCatalog.Discouraged] {
        let needle = trimmedQuery.lowercased()
        guard !needle.isEmpty else { return catalog.discouraged }
        return catalog.discouraged.filter { entry in
            entry.name.lowercased().contains(needle) || entry.match.contains { $0.contains(needle) || needle.contains($0) }
        }
    }

    var body: some View {
        Group {
            if WebExtensionManager.isSupported {
                list
            } else {
                Text("WebExtensions require iOS 18.4 or later.")
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Extension Hub")
    }

    private var list: some View {
        List {
            ForEach(visibleWarnings) { warning in
                Section {
                    warningCard(warning)
                }
            }

            ForEach(filteredCategories, id: \.category.id) { group in
                Section {
                    ForEach(group.entries) { entry in
                        row(entry)
                    }
                } header: {
                    Label(group.category.title, systemImage: group.category.icon)
                }
            }

            if filteredCategories.isEmpty && visibleWarnings.isEmpty {
                Section {
                    Text("No extensions match “\(trimmedQuery)”. You can still install any extension with Install from Link.")
                        .foregroundColor(.secondary)
                }
            }
        }
        .searchable(text: $query, prompt: Text("Search Extensions"))
        .alert("Couldn’t Install Extension", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("Opened in a New Tab", isPresented: Binding(
            get: { infoMessage != nil },
            set: { if !$0 { infoMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(infoMessage ?? "")
        }
    }

    private func warningCard(_ warning: ExtensionHubCatalog.Discouraged) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(warning.name) isn’t offered")
                    .font(.headline)
                Text(warning.warning)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label("Use Website Dark Mode in Settings → Customization", systemImage: "moon.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ entry: ExtensionHubCatalog.Entry) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.body.weight(.semibold))
                Text(entry.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = entry.note {
                    Label(note, systemImage: "info.circle")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(entry.source.storeLabel)
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.8))
            }
            Spacer(minLength: 8)
            trailing(for: entry)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func trailing(for entry: ExtensionHubCatalog.Entry) -> some View {
        if manager.isInstalled(hubID: entry.id) {
            Label("Installed", systemImage: "checkmark.circle.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.semibold))
                .foregroundColor(.green)
        } else if installing.contains(entry.id) {
            ProgressView()
                .frame(minWidth: 44)
        } else {
            Button("Get") { install(entry) }
                .font(.subheadline.weight(.bold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(entry.source.installLink == nil)
                .accessibilityLabel(Text("Get \(entry.name)"))
        }
    }

    private func install(_ entry: ExtensionHubCatalog.Entry) {
        guard let link = entry.source.installLink, !installing.contains(entry.id) else { return }
        installing.insert(entry.id)
        Task { @MainActor in
            defer { installing.remove(entry.id) }
            do {
                try await manager.installFromURL(link, hubID: entry.id)
            } catch WebExtensionInstallError.notAPackageLink where entry.source.isDirect {
                // A direct link that turned out to be a download page: show it instead.
                if let url = URL(string: link), manager.openInNewTab(url) {
                    infoMessage = String(localized: "\(entry.name) doesn’t offer a direct package. Its download page opened in a new tab.")
                } else {
                    errorMessage = WebExtensionInstallError.notAPackageLink.localizedDescription
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
