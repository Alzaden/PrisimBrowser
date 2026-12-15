import SwiftUI
import UIKit
import WebKit

// MARK: - Shared row label

/// Settings row: tinted SF Symbol, title and optional caption (matches the rows in `BrowserSettingsView`).
struct PreferenceLabel: View {
    let title: String
    var subtitle: String? = nil
    let icon: String
    let tint: Color

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } icon: {
            Image(systemName: icon)
                .foregroundColor(tint)
        }
    }
}

// MARK: - Storage & App Data

/// Settings → Privacy → Storage & App Data: what Prisim keeps on this device, by category.
struct StorageAppDataView: View {
    @State private var breakdown: StorageBreakdown?
    @State private var isMeasuring = false
    @State private var showClearCacheConfirmation = false
    @State private var isClearingCache = false
    @State private var cacheCleared = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                if let breakdown {
                    ForEach(breakdown.rows) { row in
                        HStack {
                            PreferenceLabel(title: row.title, icon: row.icon, tint: .blue)
                            Spacer()
                            Text(StorageInspector.format(row.bytes))
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Text("Total").font(.body.weight(.semibold))
                        Spacer()
                        Text(StorageInspector.format(breakdown.total))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Measuring…").foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("On This Device")
            } footer: {
                Text("Website Cache includes WebKit's website data (cookies and site storage too). Compiled Blocker Rules are the filter lists WebKit compiled for the Ad & Tracker Blocker; they're rebuilt when needed.")
            }

            Section {
                Button {
                    showClearCacheConfirmation = true
                } label: {
                    HStack {
                        Label(cacheCleared ? "Cache Cleared" : "Clear Cache (Keep Logins)", systemImage: "sparkles.rectangle.stack")
                        Spacer()
                        if isClearingCache { ProgressView() }
                        if cacheCleared {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        }
                    }
                }
                .disabled(isClearingCache)
                // On the button, so the dialog (a popover on iOS 26+) points at it rather than the middle of the list.
                .confirmationDialog("Clear Cache?", isPresented: $showClearCacheConfirmation, titleVisibility: .visible) {
                    Button("Clear Cache", role: .destructive) {
                        Task {
                            isClearingCache = true
                            await BrowsingDataCleaner.clearCacheKeepingLogins()
                            isClearingCache = false
                            withAnimation { cacheCleared = true }
                            await measure()
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Pages may load a little slower the first time. Logins and site data are kept.")
                }

                Button {
                    guard let breakdown else { return }
                    UIPasteboard.general.string = StorageInspector.summary(breakdown)
                    copied = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } label: {
                    HStack {
                        Label(copied ? "Copied" : "Copy App Size Info", systemImage: "doc.on.doc")
                        Spacer()
                        if copied { Image(systemName: "checkmark").foregroundColor(.green) }
                    }
                }
                .disabled(breakdown == nil)
            } footer: {
                Text("Clear Cache removes cached pages, images and scripts. You stay signed in: cookies, local storage, session storage and IndexedDB are kept.")
            }
        }
        .navigationTitle("Storage & App Data")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await measure() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isMeasuring)
                .accessibilityLabel("Refresh")
            }
        }
        .task { await measure() }
    }

    private func measure() async {
        guard !isMeasuring else { return }
        isMeasuring = true
        breakdown = await StorageInspector.compute()
        isMeasuring = false
    }
}

// MARK: - Browsing & Performance

/// Settings → Customization → Browsing & Performance.
struct BrowsingPerformanceSettingsView: View {
    @ObservedObject var contentBlocker: ContentBlockerManager
    @ObservedObject var tabManager: BrowserTabManager

    @AppStorage(ContentBlockerManager.dataSaverDisableJSKey) private var dataSaverDisableJS = false
    @AppStorage(BrowsingPrefs.lowPowerModeKey) private var lowPowerMode = false
    @AppStorage(BrowsingPrefs.focusModeKey) private var focusMode = false
    @AppStorage(BrowsingPrefs.showFullURLsKey) private var showFullURLs = false
    @AppStorage(BrowsingPrefs.showUnicodeDomainsKey) private var showUnicodeDomains = false
    @AppStorage(BrowsingPrefs.addressBarAutocorrectKey) private var autocorrect = false
    @AppStorage(BrowsingPrefs.openBookmarksInNewTabKey) private var openBookmarksInNewTab = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $contentBlocker.dataSaverEnabled) {
                    PreferenceLabel(
                        title: "Data Saver",
                        subtitle: "Skips images, web fonts, video and audio on every site, so pages use far less data.",
                        icon: "arrow.down.right.and.arrow.up.left.circle.fill",
                        tint: .green
                    )
                }
                if contentBlocker.dataSaverEnabled {
                    Toggle(isOn: $dataSaverDisableJS) {
                        PreferenceLabel(
                            title: "Disable JavaScript",
                            subtitle: "Also turns off scripts, except on sites with their own JavaScript setting in Website Settings.",
                            icon: "curlybraces",
                            tint: .orange
                        )
                    }
                }
                Toggle(isOn: $lowPowerMode) {
                    PreferenceLabel(
                        title: "Low Power Mode",
                        subtitle: "Background tabs you haven't looked at for 30 minutes go to sleep. They reload when you open them.",
                        icon: "battery.25",
                        tint: .yellow
                    )
                }
                .onChange(of: lowPowerMode) { _ in
                    tabManager.runMaintenance()
                }
            } header: {
                Text("Performance")
            } footer: {
                Text("Data Saver applies to pages loaded after it's switched on. Reload a page to apply it there.")
            }

            Section {
                Toggle(isOn: $focusMode) {
                    PreferenceLabel(
                        title: "Focus Mode",
                        subtitle: "Hides the bars completely as soon as you scroll down to read. Scroll up to bring them back.",
                        icon: "text.viewfinder",
                        tint: .indigo
                    )
                }
                Toggle(isOn: $showFullURLs) {
                    PreferenceLabel(
                        title: "Show Full URLs",
                        subtitle: "Shows the whole web address in the address bar instead of just the site name.",
                        icon: "link",
                        tint: .blue
                    )
                }
                Toggle(isOn: $showUnicodeDomains) {
                    PreferenceLabel(
                        title: "Show Unicode Domains",
                        subtitle: "Shows international domain names in their own script. Look-alike names that mix alphabets stay in their xn-- form.",
                        icon: "globe",
                        tint: .teal
                    )
                }
                Toggle(isOn: $autocorrect) {
                    PreferenceLabel(
                        title: "Autocorrect",
                        subtitle: "Corrects spelling while you type in the address bar.",
                        icon: "textformat.abc.dottedunderline",
                        tint: .purple
                    )
                }
                Toggle(isOn: $openBookmarksInNewTab) {
                    PreferenceLabel(
                        title: "Open Bookmarks in New Tab",
                        subtitle: "Bookmarks and Reading List items open in a new tab instead of replacing the current page.",
                        icon: "book",
                        tint: .orange
                    )
                }
            } header: {
                Text("Address Bar & Reading")
            }
        }
        .navigationTitle("Browsing & Performance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Tabs & Gestures

/// Settings → Customization → Tabs & Gestures.
struct TabsGesturesSettingsView: View {
    @ObservedObject var tabManager: BrowserTabManager

    @AppStorage(BrowsingPrefs.autoCloseTabsKey) private var autoCloseTabs = AutoCloseTabsInterval.manually.rawValue
    @AppStorage(BrowsingPrefs.openLinksInBackgroundKey) private var openLinksInBackground = false
    @AppStorage(BrowsingPrefs.showKeyboardOnNewTabKey) private var showKeyboardOnNewTab = false
    @AppStorage(BrowsingPrefs.tabsStartFromBottomKey) private var tabsStartFromBottom = false
    @AppStorage(BrowsingPrefs.shakeToUndoCloseTabKey) private var shakeToUndo = true
    @AppStorage(BrowsingPrefs.toolbarSwipeKey) private var toolbarSwipe = true
    @AppStorage(BrowsingPrefs.edgeSwipeKey) private var edgeSwipe = true
    @AppStorage(BrowsingPrefs.pinchForTabsKey) private var pinchForTabs = false

    var body: some View {
        Form {
            Section {
                Picker(selection: $autoCloseTabs) {
                    ForEach(AutoCloseTabsInterval.allCases) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                } label: {
                    PreferenceLabel(title: "Close Tabs", icon: "xmark.square", tint: .red)
                }
                .pickerStyle(.menu)
                .onChange(of: autoCloseTabs) { _ in tabManager.runMaintenance() }

                Picker(selection: $openLinksInBackground) {
                    Text("In New Tab").tag(false)
                    Text("In Background").tag(true)
                } label: {
                    PreferenceLabel(title: "Open Links", icon: "arrow.up.forward.square", tint: .blue)
                }
                .pickerStyle(.menu)

                Toggle(isOn: $showKeyboardOnNewTab) {
                    PreferenceLabel(title: "Show Keyboard on New Tab", icon: "keyboard", tint: .gray)
                }
                Toggle(isOn: $tabsStartFromBottom) {
                    PreferenceLabel(title: "Tabs Start from Bottom", icon: "arrow.down.to.line", tint: .orange)
                }
                Toggle(isOn: $shakeToUndo) {
                    PreferenceLabel(
                        title: "Shake to Undo Close Tab",
                        subtitle: "Shake your iPhone to reopen the last tab you closed (up to \(BrowserTabManager.closedTabLimit)).",
                        icon: "iphone.radiowaves.left.and.right",
                        tint: .purple
                    )
                }
            } header: {
                Text("Tabs")
            } footer: {
                Text(autoCloseTabs == AutoCloseTabsInterval.manually.rawValue
                     ? "Open Links applies to \"Open in New Tab\" when you touch and hold a link."
                     : "Tabs you haven't viewed in that time close automatically. The tab you're on, pinned Essentials and Private tabs are never closed.")
            }

            Section {
                Toggle(isOn: $toolbarSwipe) {
                    PreferenceLabel(
                        title: "Toolbar Swipe",
                        subtitle: "Swipe left or right on the address bar or toolbar to switch tabs.",
                        icon: "hand.draw",
                        tint: .blue
                    )
                }
                Toggle(isOn: $edgeSwipe) {
                    PreferenceLabel(
                        title: "Edge Swipe",
                        subtitle: "Swipe from the left or right edge of a page to go back or forward.",
                        icon: "arrow.left.and.right",
                        tint: .green
                    )
                }
                .onChange(of: edgeSwipe) { _ in tabManager.applyGestureSettings() }
                Toggle(isOn: $pinchForTabs) {
                    PreferenceLabel(
                        title: "Pinch for Tab Overview",
                        subtitle: "Pinch in with two fingers on a page that's fully zoomed out to see all tabs.",
                        icon: "arrow.down.right.and.arrow.up.left",
                        tint: .orange
                    )
                }
            } header: {
                Text("Gestures")
            }
        }
        .navigationTitle("Tabs & Gestures")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Customize Toolbar

/// Settings → Customization → Customize Toolbar: reorder, add and remove toolbar buttons.
struct ToolbarCustomizationView: View {
    @AppStorage(ToolbarConfiguration.storageKey) private var actionsRaw = ToolbarConfiguration.defaultRawValue

    private var actions: [ToolbarAction] { ToolbarConfiguration.decode(actionsRaw) }
    private var available: [ToolbarAction] { ToolbarAction.allCases.filter { !actions.contains($0) } }

    var body: some View {
        List {
            Section {
                ForEach(actions) { action in
                    Label(action.title, systemImage: action.systemImage)
                        .deleteDisabled(action.isRequired)
                }
                .onMove { source, destination in
                    var updated = actions
                    updated.move(fromOffsets: source, toOffset: destination)
                    actionsRaw = ToolbarConfiguration.encode(updated)
                }
                .onDelete { offsets in
                    var updated = actions
                    updated.remove(atOffsets: offsets)
                    actionsRaw = ToolbarConfiguration.encode(updated)
                }
            } header: {
                Text("Toolbar")
            } footer: {
                Text("Drag to reorder. Up to \(ToolbarConfiguration.maxCount) buttons fit; Tabs always stays. Customizing shows a toolbar row beneath the bottom address bar; Reset to Default restores the compact bar. Spark AI is hidden while AI is off.")
            }
            // With edit mode forced on, a row inserted while the list is on screen gets no delete button or reorder
            // handle. A new identity when the count changes rebuilds the section's rows (a drag keeps the count).
            .id(actions.count)

            if !available.isEmpty {
                Section("More Buttons") {
                    ForEach(available) { action in
                        Button {
                            var updated = actions
                            // In before Tabs while Tabs is the last button (its default spot), not after it.
                            if updated.last?.isRequired == true {
                                updated.insert(action, at: updated.count - 1)
                            } else {
                                updated.append(action)
                            }
                            actionsRaw = ToolbarConfiguration.encode(updated)
                        } label: {
                            HStack {
                                Label(action.title, systemImage: action.systemImage)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundColor(.green)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(actions.count >= ToolbarConfiguration.maxCount)
                    }
                }
                .environment(\.editMode, .constant(.inactive))
            }

            Section {
                Button {
                    actionsRaw = ToolbarConfiguration.defaultRawValue
                } label: {
                    Text("Reset to Default")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(actions == ToolbarConfiguration.defaultActions)
            }
            .environment(\.editMode, .constant(.inactive))
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Customize Toolbar")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Search & Autocomplete

/// Settings → Customization → Search & Autocomplete.
struct SearchAutocompleteSettingsView: View {
    @ObservedObject private var shortcuts = SearchShortcuts.shared
    @AppStorage(SearchEngine.storageKey) private var searchEngine = SearchEngine.defaultEngine.rawValue
    @AppStorage(SearchEngine.privateStorageKey) private var privateSearchEngine = SearchEngine.privateDefaultEngine.rawValue
    @AppStorage(AutocompletePrefs.topHitsKey) private var topHits = AutocompletePrefs.topHitsDefault
    @AppStorage(AutocompletePrefs.searchSuggestionsKey) private var searchSuggestions = AutocompletePrefs.searchSuggestionsDefault
    @AppStorage(AutocompletePrefs.bookmarksHistoryKey) private var bookmarksHistory = AutocompletePrefs.bookmarksHistoryDefault
    @AppStorage(AutocompletePrefs.openTabsKey) private var openTabs = AutocompletePrefs.openTabsDefault
    @State private var editingEngine: CustomSearchEngine?

    private var suggestionProvider: String {
        let regular = SearchEngine(rawValue: searchEngine) ?? .defaultEngine
        return SearchSuggestionService.Provider(engine: regular).title
    }

    var body: some View {
        Form {
            Section {
                Picker(selection: $searchEngine) {
                    ForEach(SearchEngine.allCases) { engine in
                        Text(engine.title).tag(engine.rawValue)
                    }
                } label: {
                    PreferenceLabel(title: "Search Engine", icon: "magnifyingglass", tint: .green)
                }
                .pickerStyle(.menu)

                Picker(selection: $privateSearchEngine) {
                    Text("Same as Search Engine").tag("")
                    ForEach(SearchEngine.allCases) { engine in
                        Text(engine.title).tag(engine.rawValue)
                    }
                } label: {
                    PreferenceLabel(title: "Private Search Engine", icon: "hand.raised.fill", tint: .purple)
                }
                .pickerStyle(.menu)
            } header: {
                Text("Search Engines")
            } footer: {
                Text("Private tabs search with the Private Search Engine.")
            }

            Section {
                Toggle(isOn: $topHits) {
                    PreferenceLabel(title: "Top Hits", subtitle: "The site that best matches what you type comes first.",
                                    icon: "arrow.up.right.circle", tint: .blue)
                }
                .disabled(!bookmarksHistory)
                Toggle(isOn: $searchSuggestions) {
                    PreferenceLabel(title: "Search Suggestions",
                                    subtitle: "Sends what you type to \(suggestionProvider) as you type. No cookies are sent.",
                                    icon: "text.magnifyingglass", tint: .green)
                }
                Toggle(isOn: $bookmarksHistory) {
                    PreferenceLabel(title: "Bookmarks & History", icon: "book", tint: .orange)
                }
                Toggle(isOn: $openTabs) {
                    PreferenceLabel(title: "Open Tabs", subtitle: "Offers \"Switch to Tab\" when a tab matches.",
                                    icon: "square.on.square", tint: .teal)
                }
            } header: {
                Text("Autocomplete")
            } footer: {
                Text("Search suggestions come from Google or Kagi when that's your engine, and from DuckDuckGo otherwise.")
            }

            Section {
                ForEach(shortcuts.customEngines) { engine in
                    Button {
                        editingEngine = engine
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(engine.name).foregroundColor(.primary)
                                Spacer()
                                Text("!\(engine.normalizedTrigger)")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Text(engine.urlTemplate)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete { shortcuts.delete(at: $0) }

                Button {
                    editingEngine = CustomSearchEngine(name: "", trigger: "", urlTemplate: "https://")
                } label: {
                    Label("Add Search Engine", systemImage: "plus")
                }
            } header: {
                Text("Custom Search Engines")
            } footer: {
                Text("Type the trigger before your search (\"yt cats\" or \"!yt cats\"). Use %s in the address where the search goes.")
            }

            Section {
                ForEach(SearchShortcuts.builtInBangs) { bang in
                    HStack {
                        Text("!\(bang.trigger)")
                            .font(.body.monospaced())
                            .frame(minWidth: 52, alignment: .leading)
                        Text(bang.name).foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Bangs")
            } footer: {
                Text("Add a bang at the start or end of a search to search that site directly, like \"!w Lisbon\". A bang on its own opens the site.")
            }
        }
        .navigationTitle("Search & Autocomplete")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingEngine) { engine in
            CustomSearchEngineEditor(engine: engine) { edited in
                if shortcuts.customEngines.contains(where: { $0.id == edited.id }) {
                    shortcuts.update(edited)
                } else {
                    shortcuts.add(edited)
                }
            }
        }
    }
}

private struct CustomSearchEngineEditor: View {
    @State var engine: CustomSearchEngine
    let onSave: (CustomSearchEngine) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    TextField("Name", text: $engine.name)
                    TextField("Trigger (e.g. yt)", text: $engine.trigger)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    TextField("https://example.com/search?q=%s", text: $engine.urlTemplate)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 14, design: .monospaced))
                } footer: {
                    Text(engine.isValid || engine.urlTemplate.count <= 8
                         ? "The address must start with https:// and contain %s where the search text goes."
                         : "Needs a name, a one-word trigger and an http(s) address containing %s.")
                }
            }
            .navigationTitle(engine.name.isEmpty ? "Search Engine" : engine.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var cleaned = engine
                        cleaned.name = engine.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        cleaned.trigger = engine.normalizedTrigger
                        cleaned.urlTemplate = engine.urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(cleaned)
                        dismiss()
                    }
                    .disabled(!engine.isValid)
                }
            }
        }
    }
}

// MARK: - App Links

/// Settings → Privacy → App Links.
struct AppLinksSettingsView: View {
    @ObservedObject private var manager = AppOpenerManager.shared
    @State private var showResetConfirmation = false

    var body: some View {
        Form {
            Section {
                Picker(selection: $manager.universalLinksPolicy) {
                    ForEach(AppOpenPolicy.allCases) { Text($0.title).tag($0) }
                } label: {
                    PreferenceLabel(title: "Universal Links", icon: "link", tint: .blue)
                }
                .pickerStyle(.menu)
            } footer: {
                Text(universalFooter)
            }

            Section {
                Picker(selection: $manager.deeplinksPolicy) {
                    ForEach(AppOpenPolicy.allCases) { Text($0.title).tag($0) }
                } label: {
                    PreferenceLabel(title: "App Deeplinks", icon: "arrow.up.forward.app", tint: .orange)
                }
                .pickerStyle(.menu)
            } footer: {
                Text("Links like mailto:, tel: or spotify: that open another app. Ask confirms each one; Allow opens them when you tap; Don't Allow ignores them.")
            }

            if manager.allowedCount > 0 {
                Section("Always Allowed") {
                    ForEach(manager.allowedHosts.sorted(), id: \.self) { host in
                        Label(host, systemImage: "globe")
                    }
                    .onDelete { offsets in
                        let hosts = manager.allowedHosts.sorted()
                        offsets.map { hosts[$0] }.forEach(manager.removeAllowedHost)
                    }
                    ForEach(manager.allowedSchemes.sorted(), id: \.self) { scheme in
                        Label("\(scheme):", systemImage: "app.badge")
                    }
                    .onDelete { offsets in
                        let schemes = manager.allowedSchemes.sorted()
                        offsets.map { schemes[$0] }.forEach(manager.removeAllowedScheme)
                    }
                }
            }

            Section {
                Button("Reset Allowed Apps", role: .destructive) {
                    showResetConfirmation = true
                }
                .disabled(manager.allowedCount == 0)
                // On the button, so the dialog (a popover on iOS 26+) points at it rather than the middle of the list.
                .confirmationDialog("Reset Allowed Apps?", isPresented: $showResetConfirmation, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) { manager.resetAllowedApps() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Sites and apps you chose to always allow will ask again (or follow the settings above).")
                }
            }
        }
        .navigationTitle("App Links")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var universalFooter: String {
        switch manager.universalLinksPolicy {
        case .deny:
            return "Web links always open in Prisim. You can still choose Open in App from a link's menu."
        case .ask:
            return "Links stay in Prisim; after you tap a link to another site, an Open in App bar appears briefly."
        case .allow:
            return "Tapped links to another site open in their app when one is installed (never from Private tabs)."
        }
    }
}

// MARK: - Reading List

/// Library → Reading List: saved pages, readable offline.
struct ReadingListView: View {
    var embedded: Bool = false
    /// Opens an item: the offline copy when `offline` is true and one exists, otherwise the live page.
    let onOpen: (ReadingListItem, _ offline: Bool) -> Void
    @ObservedObject private var manager = ReadingListManager.shared
    @AppStorage("ag_readingListUnreadOnly") private var unreadOnly = false
    @State private var showClearConfirmation = false
    @Environment(\.dismiss) private var dismiss

    private var items: [ReadingListItem] {
        unreadOnly ? manager.items.filter { !$0.isRead } : manager.items
    }

    var body: some View {
        OptionalNavigationStack(embedded: embedded) {
            List {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "eyeglasses")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text(unreadOnly ? "No Unread Items" : "Reading List Is Empty")
                            .font(.headline)
                        Text("Choose Add to Reading List from Page Tools, or touch and hold the Bookmarks button. Pages are saved for offline reading.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(items) { item in
                        row(item)
                    }
                    .onDelete { offsets in
                        offsets.map { items[$0] }.forEach(manager.remove)
                    }
                }
            }
            .navigationTitle("Reading List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Toggle(isOn: $unreadOnly) { Label("Show Unread Only", systemImage: "line.3.horizontal.decrease") }
                        Button(role: .destructive) {
                            showClearConfirmation = true
                        } label: {
                            Label("Clear Reading List", systemImage: "trash")
                        }
                        .disabled(manager.items.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Reading List Options")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !embedded {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .confirmationDialog("Clear Reading List?", isPresented: $showClearConfirmation, titleVisibility: .visible) {
                Button("Clear Reading List", role: .destructive) { manager.removeAll() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes every saved page and its offline copy.")
            }
        }
    }

    private func row(_ item: ReadingListItem) -> some View {
        let offline = manager.archiveURL(for: item) != nil
        return Button {
            manager.setRead(true, for: item)
            onOpen(item, offline)
            if !embedded { dismiss() }
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(item.isRead ? Color.clear : Color.accentColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.body.weight(item.isRead ? .regular : .medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        if offline {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption2)
                                .accessibilityLabel("Saved offline")
                        }
                        Text(URL(string: item.urlString)?.host ?? item.urlString)
                            .lineLimit(1)
                        Spacer()
                        Text(item.addedAt.formatted(date: .abbreviated, time: .omitted))
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .contextMenu {
            Button {
                manager.setRead(true, for: item)
                onOpen(item, false)
                if !embedded { dismiss() }
            } label: {
                Label("Open Live Page", systemImage: "safari")
            }
            Button {
                manager.setRead(!item.isRead, for: item)
            } label: {
                Label(item.isRead ? "Mark as Unread" : "Mark as Read",
                      systemImage: item.isRead ? "circle.fill" : "checkmark.circle")
            }
            Button {
                SecurePasteboard.copyLink(item.urlString)
            } label: {
                Label("Copy Link", systemImage: "link")
            }
            Button(role: .destructive) {
                manager.remove(item)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}
