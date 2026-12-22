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
    /// The in-flight URL install; cancelled when the sheet goes away so a cancelled install never adds the script.
    @State private var installTask: Task<Void, Never>?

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
                                        UserscriptEditorView(script: scriptBinding) {
                                            userscriptManager.flushPendingSave()
                                        }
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
                            Button("Cancel") {
                                cancelInstall()
                                showInstallURLSheet = false
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            if isInstalling {
                                ProgressView()
                            } else {
                                Button("Install") {
                                    guard installTask == nil else { return }
                                    isInstalling = true
                                    installError = nil
                                    let rawURL = installURLText
                                    installTask = Task {
                                        do {
                                            _ = try await userscriptManager.installFromURL(rawURL)
                                            installURLText = ""
                                            showInstallURLSheet = false
                                        } catch is CancellationError {
                                            // Cancelled by the user: nothing to report.
                                        } catch {
                                            if !Task.isCancelled { installError = error.localizedDescription }
                                        }
                                        // A cancelled task's state was already reset by `cancelInstall()` (and a
                                        // newer install may own it now).
                                        if !Task.isCancelled {
                                            isInstalling = false
                                            installTask = nil
                                        }
                                    }
                                }
                                .disabled(installURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                }
                // Swipe-to-dismiss skips the Cancel button.
                .onDisappear { cancelInstall() }
            }
            .sheet(isPresented: $showNewScriptSheet) {
                NewUserscriptSheet { name, match, runAt, code in
                    userscriptManager.addCustomScript(name: name, matchPattern: match, runAt: runAt, code: code)
                }
            }
            .onDisappear { userscriptManager.flushPendingSave() }
        }
    }

    private func cancelInstall() {
        installTask?.cancel()
        installTask = nil
        isInstalling = false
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
    var onDismiss: () -> Void = {}

    var body: some View {
        Form {
            Section("Details") {
                Toggle("Enabled", isOn: $script.isEnabled)
                TextField("Name", text: $script.name)
                TextField("Match URL (e.g. https://krillion.io/*)", text: $script.matchPattern)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Picker("Run At", selection: $script.runAt) {
                    Text("document-start").tag("document-start")
                    Text("document-end").tag("document-end")
                }
            }

            Section("JavaScript") {
                CodeTextView(text: $script.code)
                    .frame(minHeight: 280)
            }
        }
        .navigationTitle(script.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { onDismiss() }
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
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Picker("Run At", selection: $runAt) {
                        Text("document-start").tag("document-start")
                        Text("document-end").tag("document-end")
                    }
                }

                Section("JavaScript") {
                    CodeTextView(text: $code)
                        .frame(minHeight: 220)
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

/// A plain-text code editor. SwiftUI's `TextEditor` keeps Smart Punctuation on (`autocorrectionDisabled` doesn't
/// turn it off), so typing ' or " inserted curly quotes and the script failed with a syntax error.
private struct CodeTextView: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardType = .asciiCapable
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
        }
    }
}
