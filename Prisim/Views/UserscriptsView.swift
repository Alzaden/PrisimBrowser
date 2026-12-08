import SwiftUI

/// Tampermonkey-style Userscripts manager for toggling, installing from Greasy Fork/URL, and editing site mods.
struct UserscriptsView: View {
    @ObservedObject var userscriptManager: UserscriptManager
    /// True when pushed inside another NavigationStack (e.g. from Settings): no nested stack, no Done button.
    var embedded: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var showInstallURLSheet = false
    @State private var showNewScriptSheet = false
    @State private var installURLText = ""
    @State private var isInstalling = false
    @State private var installError: String?

    var body: some View {
        OptionalNavigationStack(embedded: embedded) {
            List {
                Section {
                    Button {
                        installError = nil
                        showInstallURLSheet = true
                    } label: {
                        Label("Install from Greasy Fork / URL", systemImage: "link.badge.plus")
                    }

                    Button {
                        showNewScriptSheet = true
                    } label: {
                        Label("Write Custom Script", systemImage: "square.and.pencil")
                    }
                }

                Section {
                    if userscriptManager.scripts.isEmpty {
                        Text("No userscripts installed.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(userscriptManager.scripts) { script in
                            if let scriptBinding = binding(for: script.id) {
                                HStack(spacing: 12) {
                                    NavigationLink {
                                        UserscriptEditorView(script: scriptBinding)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(script.name)
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(2)
                                            Text("\(script.matchPattern) • \(script.runAt)")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                    }

                                    Toggle("", isOn: scriptBinding.isEnabled)
                                        .labelsHidden()
                                }
                            }
                        }
                        .onDelete(perform: userscriptManager.deleteScripts)
                    }
                } header: {
                    Text("Installed Scripts (\(userscriptManager.scripts.count))")
                } footer: {
                    Text("Scripts only run on pages matching their @match / @include patterns. Reload the page after changing a script.")
                }
            }
            .navigationTitle("Userscripts (Mods)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !embedded {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $showInstallURLSheet) {
                CompatNavigationStack {
                    Form {
                        Section {
                            TextField("https://greasyfork.org/en/scripts/...", text: $installURLText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .keyboardType(.URL)
                        } header: {
                            Text("Greasy Fork or .user.js URL")
                        } footer: {
                            Text("Paste a Greasy Fork script page link or any direct .user.js URL.")
                        }

                        if let err = installError {
                            Section {
                                Text(err)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                    }
                    .navigationTitle("Install Userscript")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Cancel") { showInstallURLSheet = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            if isInstalling {
                                ProgressView()
                            } else {
                                Button("Install") {
                                    Task {
                                        isInstalling = true
                                        installError = nil
                                        do {
                                            _ = try await userscriptManager.installFromURL(installURLText)
                                            installURLText = ""
                                            showInstallURLSheet = false
                                        } catch {
                                            installError = error.localizedDescription
                                        }
                                        isInstalling = false
                                    }
                                }
                                .disabled(installURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showNewScriptSheet) {
                NewUserscriptSheet { name, match, runAt, code in
                    userscriptManager.addCustomScript(name: name, matchPattern: match, runAt: runAt, code: code)
                }
            }
        }
    }

    private func binding(for id: UUID) -> Binding<UserscriptItem>? {
        guard userscriptManager.scripts.contains(where: { $0.id == id }) else {
            return nil
        }
        return Binding(
            get: {
                userscriptManager.scripts.first(where: { $0.id == id })
                    ?? UserscriptItem(id: id, name: "", matchPattern: "*://*/*", runAt: "document-end", code: "", sourceURL: nil, isEnabled: false)
            },
            set: { updated in
                if let idx = userscriptManager.scripts.firstIndex(where: { $0.id == id }) {
                    userscriptManager.scripts[idx] = updated
                }
            }
        )
    }
}

private struct UserscriptEditorView: View {
    @Binding var script: UserscriptItem

    var body: some View {
        Form {
            Section("Details") {
                Toggle("Enabled", isOn: $script.isEnabled)
                TextField("Name", text: $script.name)
                TextField("Match URL (e.g. https://krillion.io/*)", text: $script.matchPattern)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Picker("Run At", selection: $script.runAt) {
                    Text("document-start").tag("document-start")
                    Text("document-end").tag("document-end")
                }
            }

            Section("JavaScript") {
                TextEditor(text: $script.code)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 280)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
            }
        }
        .navigationTitle(script.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NewUserscriptSheet: View {
    let onSave: (String, String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var matchPattern = "*://*/*"
    @State private var runAt = "document-end"
    @State private var code = "// Your JavaScript here\n"

    var body: some View {
        CompatNavigationStack {
            Form {
                Section("Metadata") {
                    TextField("Script Name", text: $name)
                    TextField("Match Pattern (e.g. https://example.com/*)", text: $matchPattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Picker("Run At", selection: $runAt) {
                        Text("document-start").tag("document-start")
                        Text("document-end").tag("document-end")
                    }
                }

                Section("JavaScript") {
                    TextEditor(text: $code)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 220)
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                }
            }
            .navigationTitle("New Userscript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        onSave(name, matchPattern, runAt, code)
                        dismiss()
                    }
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
