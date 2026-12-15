import Combine
import Foundation
import UIKit

/// One open regular tab as saved on disk.
struct PersistedTab: Codable, Equatable {
    var id: UUID
    var url: String
    var title: String
    var isEssential: Bool
    /// The Tab Group the tab belongs to (absent in sessions saved before Tab Groups).
    var groupID: UUID?
    /// When the tab was last on screen (Auto-Close Tabs). Optional: sessions saved by older builds don't have it.
    var lastVisitedAt: Date?
}

/// The open regular tabs, in order, and the selected one. Private tabs are never saved.
struct PersistedTabSession: Codable, Equatable {
    var version: Int = 1
    var selectedID: UUID?
    var tabs: [PersistedTab]
    /// Tab Groups, in order (absent in sessions saved before Tab Groups).
    var groups: [TabGroup]?
}

/// Settings > Customization > On App Launch (`ag_startupBehavior`). Applied only when tabs are restored at launch.
enum StartupBehavior: String, CaseIterable, Identifiable {
    /// Restore the saved regular tabs and reopen the active tab's page.
    case lastPage
    /// Restore the saved regular tabs and focus the last active one, but show the start page in it.
    case lastTab
    /// Restore the saved regular tabs (asleep) and open and focus a fresh tab showing Favorites (no website loads).
    case favorites
    /// Restore the saved regular tabs (asleep) and open and focus a fresh new tab.
    case newTab

    static let storageKey = "ag_startupBehavior"

    static var current: StartupBehavior {
        UserDefaults.standard.string(forKey: storageKey).flatMap(StartupBehavior.init(rawValue:)) ?? .lastPage
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lastPage: return "Open to Last Page / Tabs"
        case .lastTab: return "Open to Same Tab, Home"
        case .favorites: return "Open to Favorites"
        case .newTab: return "Open to a New Tab"
        }
    }
}

/// Saves the open regular tabs to `Application Support/Prisim/open_tabs.json` (plus a small JPEG preview per tab
/// in `tab_snapshots/`) and restores them at launch. Writes are debounced and atomic, on a background queue.
@MainActor
final class TabSessionStore {
    nonisolated static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Prisim", isDirectory: true)
    }

    nonisolated static var fileURL: URL? {
        directory?.appendingPathComponent("open_tabs.json", isDirectory: false)
    }

    nonisolated static var snapshotDirectory: URL? {
        directory?.appendingPathComponent("tab_snapshots", isDirectory: true)
    }

    /// `WKWebView.interactionState` per tab (back/forward list + scroll position), written when the app leaves the
    /// foreground, so a restored tab wakes instantly with its history instead of a fresh load.
    nonisolated static var stateDirectory: URL? {
        directory?.appendingPathComponent("tab_states", isDirectory: true)
    }

    /// Reads a tab's saved interaction state (a few KB; read when the tab wakes). Only used when it was saved for
    /// the same address the tab is about to restore, so a stale state never overrides a newer page.
    static func loadInteractionState(for id: UUID, matching url: URL?) -> Any? {
        guard let file = stateDirectory?.appendingPathComponent("\(id.uuidString).plist"),
              let data = try? Data(contentsOf: file),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let state = dict["state"] as? Data,
              let saved = dict["url"] as? String else { return nil }
        if let url, saved != url.absoluteString { return nil }
        return state
    }

    private nonisolated static let ioQueue = DispatchQueue(label: "com.alzaden.prisim.tab-persistence", qos: .utility)

    private var saveTask: Task<Void, Never>?
    private var observers: [UUID: AnyCancellable] = [:]
    private var lastSaved: PersistedTabSession?
    /// `BrowserTab.snapshotVersion` of the preview last written (or restored) per tab, so unchanged previews aren't
    /// encoded again. A version number instead of the image itself, so no second reference keeps a decoded image alive.
    private var writtenSnapshots: [UUID: Int] = [:]
    /// Hash of the interaction-state file last written per tab, so unchanged states aren't rewritten.
    private var writtenStates: [UUID: Int] = [:]
    /// Sleeping tabs whose saved state (`savedInteractionStateVersion`) was already serialized and compared, so
    /// ordinary saves skip them until the state is replaced (sleep / wake / clear) or the tab wakes.
    private var checkedSleepingStates: [UUID: String] = [:]

    nonisolated init() {}

    // MARK: Restore

    /// The saved regular tabs, every one asleep except the selected one; nil when there's no usable saved session.
    /// With `.lastTab`, the selected tab keeps its place but opens the start page instead of its saved page.
    /// (`.newTab` / `.favorites` are applied by `BrowserTabManager`, which adds the fresh tab.)
    static func restoreTabs(behavior: StartupBehavior = .lastPage) -> (tabs: [BrowserTab], activeID: UUID, groups: [TabGroup])? {
        guard let file = fileURL,
              let data = try? Data(contentsOf: file),
              let session = try? JSONDecoder().decode(PersistedTabSession.self, from: data)
        else { return nil }

        var seen = Set<UUID>()
        var valid: [(saved: PersistedTab, url: URL)] = []
        for saved in session.tabs {
            guard seen.insert(saved.id).inserted,
                  let url = URL(string: saved.url), isRestorable(url)
            else { continue }
            valid.append((saved, url))
        }
        guard let last = valid.last else { return nil }

        // A selection that no longer exists (or was never a saved regular tab) falls back to the last regular tab.
        let activeID = session.selectedID.flatMap { id in valid.first(where: { $0.saved.id == id })?.saved.id } ?? last.saved.id

        let groups = session.groups ?? []
        let groupIDs = Set(groups.map(\.id))
        var tabs: [BrowserTab] = []
        for (saved, url) in valid {
            if behavior == .lastTab && saved.id == activeID {
                // Same tab, but on the start page (the app's new-tab page), not the saved page.
                let tab = BrowserTab(isPrivate: false, deferInitialLoad: true, id: saved.id)
                tab.isEssential = saved.isEssential
                tab.groupID = saved.groupID.flatMap { groupIDs.contains($0) ? $0 : nil }
                tab.lastActiveAt = saved.lastVisitedAt ?? Date()
                tabs.append(tab)
                continue
            }
            let tab = BrowserTab(initialURL: url, isPrivate: false, deferInitialLoad: true, id: saved.id,
                                 deferConfiguration: saved.id != activeID || behavior == .favorites || behavior == .newTab)
            let title = saved.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { tab.title = title }
            tab.isEssential = saved.isEssential
            tab.groupID = saved.groupID.flatMap { groupIDs.contains($0) ? $0 : nil }
            // Tabs saved before Auto-Close Tabs existed count as visited now (never closed straight after an update).
            tab.lastActiveAt = saved.lastVisitedAt ?? Date()
            // Preview cards request their images on demand; sleeping tabs also defer WebKit setup.
            // Its first load replays the saved address: a file URL there is dropped instead of re-downloaded.
            tab.replaysSavedAddress = true
            tab.hasPersistedInteractionState = true
            tabs.append(tab)
        }

        let now = Date()
        for (offset, tab) in tabs.enumerated() {
            if tab.id == activeID {
                tab.lastSelectedAt = now
                tab.lastActiveAt = now
            } else {
                tab.isSleeping = true
                tab.lastSelectedAt = now.addingTimeInterval(-Double(tabs.count - offset))
            }
        }
        return (tabs, activeID, groups)
    }

    /// Remembers the previews that are on disk for restored tabs, so they aren't written back unchanged once
    /// `BrowserTab.diskPreview()` reads them in (that doesn't bump `snapshotVersion`). A tab with
    /// no saved preview has no image, so nothing is written for it until a new preview is captured (version bump).
    func noteRestored(_ tabs: [BrowserTab]) {
        for tab in tabs {
            writtenSnapshots[tab.id] = tab.snapshotVersion
        }
    }

    private nonisolated static func loadSnapshot(for id: UUID) -> UIImage? {
        guard let dir = snapshotDirectory else { return nil }
        return UIImage(contentsOfFile: dir.appendingPathComponent("\(id.uuidString).jpg").path)
    }

    /// Reads (and decodes, off the main thread) the saved previews of `ids`, then hands the ones found to
    /// `completion` on the main actor. Runs on the write queue, so a preview still being written is read after it.
    nonisolated static func loadSnapshots(for ids: [UUID], completion: @escaping @MainActor ([UUID: UIImage]) -> Void) {
        ioQueue.async {
            var images: [UUID: UIImage] = [:]
            for id in ids {
                guard let image = loadSnapshot(for: id) else { continue }
                images[id] = image.preparingForDisplay() ?? image
            }
            Task { @MainActor in completion(images) }
        }
    }

    /// Memory warning: drops the decoded previews of `tabs` that are safely on disk (written now if needed), so
    /// `BrowserTab.diskPreview()` can read them back. Private tabs' previews are never written,
    /// so they're kept.
    func dropPersistedSnapshots(of tabs: [BrowserTab], manager: BrowserTabManager) {
        saveNow(for: manager)
        for tab in tabs where !tab.isPrivate && tab.snapshot != nil {
            guard writtenSnapshots[tab.id] == tab.snapshotVersion else { continue }
            tab.snapshot = nil
        }
    }

    private nonisolated static func isRestorable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    // MARK: Save

    /// Watches the regular tabs' title, address, pin and preview, saving (debounced) when one changes.
    func observe(_ tabs: [BrowserTab], manager: BrowserTabManager) {
        let regular = tabs.filter { !$0.isPrivate }
        let ids = Set(regular.map(\.id))
        observers = observers.filter { ids.contains($0.key) }
        for tab in regular where observers[tab.id] == nil {
            // Initial values are already represented by the restored session or the tabs didSet save.
            observers[tab.id] = Publishers.Merge5(
                tab.$title.dropFirst().map { _ in () },
                tab.$urlString.dropFirst().map { _ in () },
                tab.$isEssential.dropFirst().map { _ in () },
                tab.$snapshot.dropFirst().compactMap { $0 }.map { _ in () },
                tab.$groupID.dropFirst().map { _ in () }
            )
            .sink { [weak self, weak manager] _ in
                Task { @MainActor [weak self, weak manager] in
                    guard let self, let manager else { return }
                    self.scheduleSave(for: manager)
                }
            }
        }
    }

    func scheduleSave(for manager: BrowserTabManager, delay nanoseconds: UInt64 = 1_000_000_000) {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self, weak manager] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self, let manager else { return }
            self.saveNow(for: manager)
        }
    }

    /// Writes the current regular tabs (skipped when nothing changed since the last write). With
    /// `includingInteractionStates` (app leaving the foreground) each tab's back/forward + scroll state is saved too.
    func saveNow(for manager: BrowserTabManager, includingInteractionStates: Bool = false) {
        saveTask?.cancel()
        saveTask = nil

        let regular = manager.tabs.filter { !$0.isPrivate }
        var entries: [PersistedTab] = []
        for tab in regular {
            guard let url = tab.restorableURL, Self.isRestorable(url) else { continue }
            // Whole minutes, so the session file isn't rewritten for every tab switch's sub-second timestamp change.
            let visited = Date(timeIntervalSinceReferenceDate: (tab.lastActiveAt.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
            entries.append(PersistedTab(
                id: tab.id, url: url.absoluteString, title: tab.title, isEssential: tab.isEssential,
                groupID: tab.groupID, lastVisitedAt: visited
            ))
        }
        let keep = Set(entries.map(\.id))

        // The visible tab, or (while a Private tab is showing) the regular tab shown most recently.
        let selectedID: UUID?
        if keep.contains(manager.activeTabID) {
            selectedID = manager.activeTabID
        } else {
            selectedID = regular.filter { keep.contains($0.id) }.max(by: { $0.lastSelectedAt < $1.lastSelectedAt })?.id
        }

        // Only new previews are written; the JPEG encoding happens on `ioQueue`, off the main thread.
        var snapshotWrites: [(UUID, UIImage)] = []
        for tab in regular where keep.contains(tab.id) {
            guard let image = tab.snapshot, writtenSnapshots[tab.id] != tab.snapshotVersion else { continue }
            writtenSnapshots[tab.id] = tab.snapshotVersion
            snapshotWrites.append((tab.id, image))
        }
        writtenSnapshots = writtenSnapshots.filter { keep.contains($0.key) }

        // Back/forward + scroll state of every saved tab (a few KB each; only changed ones are written). Written on
        // each save, not just on suspension, so a force-quit or crash still restores history.
        var stateWrites: [(UUID, Data)] = []
        let urls = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.url) })
        for tab in regular {
            // A sleeping tab's state only changes when it's replaced: skip the plist encode + hash of every
            // unchanged one on each debounced save (main thread).
            let sleepingKey = tab.hasLiveInteractionState ? nil : "\(tab.savedInteractionStateVersion)|\(urls[tab.id] ?? "")"
            if !includingInteractionStates, let sleepingKey, checkedSleepingStates[tab.id] == sleepingKey,
               writtenStates[tab.id] != nil {
                continue
            }
            guard let url = urls[tab.id], let state = tab.currentInteractionState as? Data,
                  let data = try? PropertyListSerialization.data(
                    fromPropertyList: ["url": url, "state": state], format: .binary, options: 0)
            else { continue }
            checkedSleepingStates[tab.id] = sleepingKey
            guard includingInteractionStates || writtenStates[tab.id] != data.hashValue else { continue }
            writtenStates[tab.id] = data.hashValue
            stateWrites.append((tab.id, data))
        }
        let staleStates = writtenStates.keys.contains { !keep.contains($0) }
        writtenStates = writtenStates.filter { keep.contains($0.key) }
        checkedSleepingStates = checkedSleepingStates.filter { keep.contains($0.key) }
        if !stateWrites.isEmpty || staleStates {
            let states = stateWrites
            Self.ioQueue.async { Self.writeStates(states, keeping: keep) }
        }

        let session = PersistedTabSession(selectedID: selectedID, tabs: entries,
                                          groups: manager.tabGroups.isEmpty ? nil : manager.tabGroups)
        let sessionChanged = session != lastSaved
        guard sessionChanged || !snapshotWrites.isEmpty else { return }
        lastSaved = session
        let pendingSnapshots = snapshotWrites
        Self.ioQueue.async {
            let sessionData = sessionChanged ? try? JSONEncoder().encode(session) : nil
            Self.write(sessionData: sessionData, snapshots: pendingSnapshots, keeping: keep)
        }
    }

    nonisolated static func removeAllInteractionStates() {
        ioQueue.async {
            guard let dir = stateDirectory else { return }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private nonisolated static func writeStates(_ states: [(UUID, Data)], keeping keep: Set<UUID>) {
        let fm = FileManager.default
        guard let dir = stateDirectory else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (id, data) in states {
            try? data.write(to: dir.appendingPathComponent("\(id.uuidString).plist"), options: [.atomic, .completeFileProtection])
        }
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), keep.contains(id) { continue }
            try? fm.removeItem(at: file)
        }
    }

    private nonisolated static func write(sessionData: Data?, snapshots: [(UUID, UIImage)], keeping keep: Set<UUID>) {
        let fm = FileManager.default
        guard let dir = directory else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let sessionData, let file = fileURL {
            try? sessionData.write(to: file, options: [.atomic])
        }
        guard let snapDir = snapshotDirectory else { return }
        try? fm.createDirectory(at: snapDir, withIntermediateDirectories: true)
        for (id, image) in snapshots {
            guard let data = image.jpegData(compressionQuality: 0.6) else { continue }
            try? data.write(to: snapDir.appendingPathComponent("\(id.uuidString).jpg"), options: [.atomic])
        }
        // Previews of tabs that are gone (closed, or never saved) are deleted.
        guard let files = try? fm.contentsOfDirectory(at: snapDir, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            if let id = UUID(uuidString: name), keep.contains(id) { continue }
            try? fm.removeItem(at: file)
        }
    }
}
