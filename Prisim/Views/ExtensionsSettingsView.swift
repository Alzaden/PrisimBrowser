import SwiftUI
import UniformTypeIdentifiers

/// Installed WebExtensions: enable/disable, delete, run the toolbar action, and import new ones.
/// Pushed inside the Settings `NavigationStack` (and shown in its own stack from the page menu).
struct ExtensionsSettingsView: View {
    @ObservedObject private var manager = WebExtensionManager.shared
    @State private var showImporter = false
    @State private var showLinkInstaller = false
    @State private var isImporting = false
    @State private var errorMessage: String?

    private static var importTypes: [UTType] {
        var types: [UTType] = [.folder, .zip]
        for ext in ["xpi", "crx"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }

    var body: some View {
        Group {
            if WebExtensionManager.isSupported {
                extensionsList
            } else {
                unsupportedMessage
            }
        }
        .navigationTitle("Extensions")
    }

    private var unsupportedMessage: some View {
        VStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text("WebExtensions require iOS 18.4 or later.")
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var extensionsList: some View {
        List {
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
                Text("Import an unpacked extension folder or a packaged .zip, .xpi or .crx file, or paste a Chrome Web Store, Firefox Add-ons or direct download link. Extensions run in regular tabs only, never in Private tabs.")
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
                Text("Installed")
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
                if let error = manager.loadErrors[item.id] {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            Spacer()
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
    private func importExtension(from url: URL) {
        isImporting = true
        Task {
            do {
                try await manager.importExtension(from: url)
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
        }
    }

    private func install() {
        guard !isInstalling, !trimmedLink.isEmpty else { return }
        let rawURL = trimmedLink
        isFieldFocused = false
        errorMessage = nil
        isInstalling = true
        Task { @MainActor in
            do {
                try await manager.installFromURL(rawURL)
                isInstalling = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isInstalling = false
            }
        }
    }
}
