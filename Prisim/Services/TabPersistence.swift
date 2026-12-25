import Combine
import Foundation
import ImageIO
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
    /// Reads previews for what's on screen (Tab Switcher cards, tab swipes), apart from the low-priority writes.
    private nonisolated static let previewReadQueue = DispatchQueue(label: "com.alzaden.prisim.tab-preview-read",
                                                                    qos: .userInitiated)

    private var saveTask: Task<Void, Never>?
    private var observers: [UUID: AnyCancellable] = [:]
    private var lastSaved: PersistedTabSession?
    /// `BrowserTab.snapshotVersion` of the preview last written (or restored) per tab, so unchanged previews aren't
    /// encoded again. A version number instead of the image itself, so no second reference keeps a decoded image alive.
    private var writtenSnapshots: [UUID: Int] = [:]
    /// Hash of the interaction-state file last written per tab, so unchanged states aren't rewritten.
    /// Only read and written on `ioQueue`.
    private nonisolated(unsafe) static var writtenStates: [UUID: Int] = [:]
    /// Main-side mirror of the tab IDs whose interaction state was queued for writing (for the sleeping-tab skip).
    private var writtenStateIDs = Set<UUID>()
    /// The state last read per tab (see `stateKey`), so ordinary saves only read a live tab again after its address,
    /// title or history changed, and a sleeping one after its saved state was replaced (sleep / wake / clear).
    private var checkedStates: [UUID: String] = [:]
    /// Pending `protectedDataDidBecomeAvailable` observer (`saveAfterUnlock`).
    private var unlockObserver: NSObjectProtocol?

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
                // Same tab, but on the start page (the app's new-tab page), not the saved page (no website loads).
                // The saved address and title stay attached so saving the session still keeps this tab in place.
                let tab = BrowserTab(initialURL: nil, isPrivate: false, deferInitialLoad: true, id: saved.id)
                tab.showsFavoritesPage = true
                tab.startPageFallbackURL = url
                let title = saved.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { tab.title = title }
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

    /// Reads and downscales (off the main thread) small card thumbnails of the saved previews of `ids`.
    /// Uses ImageIO thumbnailing so cold cards decode fast and stay small in `TabCardThumbnailCache`.
    /// Runs on `previewReadQueue`, so visible cards never wait for queued writes.
    nonisolated static func loadCardThumbnails(for ids: [UUID], maxPixelSize: CGFloat,
                                               completion: @escaping @MainActor ([UUID: UIImage]) -> Void) {
        previewReadQueue.async {
            guard let dir = snapshotDirectory else {
                Task { @MainActor in completion([:]) }
                return
            }
            var images: [UUID: UIImage] = [:]
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            for id in ids {
                let url = dir.appendingPathComponent("\(id.uuidString).jpg") as CFURL
                if let source = CGImageSourceCreateWithURL(url, nil),
                   let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    images[id] = UIImage(cgImage: cgImage)
                }
            }
            Task { @MainActor in completion(images) }
        }
    }

    /// Reads (and decodes, off the main thread) the saved previews of `ids`, then hands the ones found to
    /// `completion` on the main actor. An in-memory preview is only dropped once its file is written
    /// (`dropWrittenSnapshots`), so the file read here is never an older one.
    nonisolated static func loadSnapshots(for ids: [UUID], completion: @escaping @MainActor ([UUID: UIImage]) -> Void) {
        previewReadQueue.async {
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
        dropWrittenSnapshots(of: tabs)
    }

    /// Off-screen regular tabs that keep their decoded full-size preview (about 5 MB each) in memory, most recently
    /// shown first. Older ones are read back from disk, downsampled, when their card is shown.
    static let recentPreviewLimit = BrowserTabManager.isLowMemoryDevice ? 2 : 6

    /// Drops the previews beyond `recentPreviewLimit` that are on disk. Private tabs' previews are never written, so
    /// older ones are only shrunk in memory; Disappearing tabs close once off screen.
    private func trimPreviews(for manager: BrowserTabManager) {
        let older = manager.tabs
            .filter { !$0.isPrivate && !$0.isDisappearing && !$0.isFrontmost && $0.snapshot != nil }
            .sorted { $0.lastSelectedAt > $1.lastSelectedAt }
            .dropFirst(Self.recentPreviewLimit)
        if !older.isEmpty { dropWrittenSnapshots(of: Array(older)) }
        manager.tabs
            .filter { $0.isPrivate && !$0.isDisappearing && !$0.isFrontmost && $0.snapshot != nil }
            .sorted { $0.lastSelectedAt > $1.lastSelectedAt }
            .dropFirst(Self.recentPreviewLimit)
            .forEach { $0.compactPrivatePreview() }
    }

    /// Drops the in-memory previews of `tabs` once every queued write has finished, skipping any that failed to reach
    /// disk, was captured again, or whose tab is back on screen.
    private func dropWrittenSnapshots(of tabs: [BrowserTab]) {
        let written = tabs.filter {
            !$0.isPrivate && !$0.isDisappearing && $0.snapshot != nil && writtenSnapshots[$0.id] == $0.snapshotVersion
        }.map { (tab: $0, version: $0.snapshotVersion) }
        guard !written.isEmpty else { return }
        Self.afterPendingWrites { [weak self] in
            guard let self else { return }
            for (tab, version) in written
            where !tab.isFrontmost && tab.snapshotVersion == version && self.writtenSnapshots[tab.id] == version {
                tab.snapshot = nil
            }
        }
    }

    private nonisolated static func isRestorable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    // MARK: Save

    /// Watches the regular tabs' title, address, pin and preview, saving (debounced) when one changes.
    func observe(_ tabs: [BrowserTab], manager: BrowserTabManager) {
        let regular = tabs.filter { !$0.isPrivate && !$0.isDisappearing }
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
            self.trimPreviews(for: manager)
        }
    }

    /// Identifies a tab's current interaction state without reading it. Scrolling alone doesn't change a live tab's key:
    /// its position is saved when the app leaves the foreground, which reads every live tab.
    private static func stateKey(of tab: BrowserTab, url: String?) -> String {
        tab.hasLiveInteractionState
            ? "live|\(tab.liveInteractionStateVersion)|\(url ?? "")"
            : "saved|\(tab.savedInteractionStateVersion)|\(url ?? "")"
    }

    /// Writes the current regular tabs (skipped when nothing changed since the last write). With
    /// `includingInteractionStates` (app leaving the foreground) each tab's back/forward + scroll state is saved too.
    func saveNow(for manager: BrowserTabManager, includingInteractionStates: Bool = false) {
        saveTask?.cancel()
        saveTask = nil
        // Locked device: writes may fail (and a session restored unreadable must not be overwritten). Nothing is
        // marked as written, so the next save after unlocking writes everything that changed.
        guard UIApplication.shared.isProtectedDataAvailable else {
            saveAfterUnlock(for: manager)
            return
        }

        let regular = manager.tabs.filter { !$0.isPrivate && !$0.isDisappearing }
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
        // Marked as written right away (so a memory warning can drop the image); rolled back if the write fails.
        var snapshotWrites: [(UUID, UIImage)] = []
        var snapshotVersions: [UUID: Int] = [:]
        for tab in regular where keep.contains(tab.id) {
            guard let image = tab.snapshot, writtenSnapshots[tab.id] != tab.snapshotVersion else { continue }
            writtenSnapshots[tab.id] = tab.snapshotVersion
            snapshotVersions[tab.id] = tab.snapshotVersion
            snapshotWrites.append((tab.id, image))
        }
        writtenSnapshots = writtenSnapshots.filter { keep.contains($0.key) }

        // Capture back/forward + scroll state of every changed tab on main (a few KB each). Plist wrapping and
        // hashing run on `ioQueue`, off the main thread; only changed states are written. Written on each save,
        // not just on suspension, so a force-quit or crash still restores history.
        var stateCandidates: [(id: UUID, url: String, state: Data)] = []
        let urls = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.url) })
        for tab in regular {
            // Reading a live tab's state is a synchronous serialization on the main thread: skip every unchanged tab
            // on each debounced save.
            let key = Self.stateKey(of: tab, url: urls[tab.id])
            if !includingInteractionStates, checkedStates[tab.id] == key, writtenStateIDs.contains(tab.id) {
                continue
            }
            guard let url = urls[tab.id], let state = tab.currentInteractionState as? Data else { continue }
            checkedStates[tab.id] = key
            writtenStateIDs.insert(tab.id)
            stateCandidates.append((tab.id, url, state))
        }
        let staleStates = writtenStateIDs.contains { !keep.contains($0) }
        writtenStateIDs.formIntersection(keep)
        checkedStates = checkedStates.filter { keep.contains($0.key) }
        if !stateCandidates.isEmpty || staleStates {
            let candidates = stateCandidates
            let force = includingInteractionStates
            Self.ioQueue.async { [weak self] in
                var states: [(id: UUID, data: Data, hash: Int)] = []
                for candidate in candidates {
                    guard let data = try? PropertyListSerialization.data(
                        fromPropertyList: ["url": candidate.url, "state": candidate.state], format: .binary, options: 0)
                    else { continue }
                    // `Data.hashValue` only hashes the length + first 80 bytes, so a same-size state change
                    // (scroll position, same-URL history) looked unchanged and was never written. Hash every byte.
                    var hasher = Hasher()
                    data.withUnsafeBytes { hasher.combine(bytes: $0) }
                    let hash = hasher.finalize()
                    if !force, Self.writtenStates[candidate.id] == hash { continue }
                    states.append((candidate.id, data, hash))
                }
                let staleHashes = Self.writtenStates.keys.contains { !keep.contains($0) }
                Self.writtenStates = Self.writtenStates.filter { keep.contains($0.key) }
                guard !states.isEmpty || staleHashes else { return }
                let written = Self.writeStates(states.map { ($0.id, $0.data) }, keeping: keep)
                // Only states that reached disk count as written; the rest are retried by the next save.
                var failed = Set<UUID>()
                for state in states {
                    if written.contains(state.id) {
                        Self.writtenStates[state.id] = state.hash
                    } else {
                        Self.writtenStates.removeValue(forKey: state.id)
                        failed.insert(state.id)
                    }
                }
                guard !failed.isEmpty else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.writtenStateIDs.subtract(failed)
                        for id in failed { self?.checkedStates.removeValue(forKey: id) }
                    }
                }
            }
        }

        let session = PersistedTabSession(selectedID: selectedID, tabs: entries,
                                          groups: manager.tabGroups.isEmpty ? nil : manager.tabGroups)
        let sessionChanged = session != lastSaved
        guard sessionChanged || !snapshotWrites.isEmpty else { return }
        lastSaved = session
        let pendingSnapshots = snapshotWrites
        Self.ioQueue.async { [weak self] in
            let sessionData = sessionChanged ? try? JSONEncoder().encode(session) : nil
            let result = Self.write(sessionData: sessionData, snapshots: pendingSnapshots, keeping: keep)
            let sessionFailed = sessionChanged && !result.sessionWritten
            guard sessionFailed || !result.failedSnapshots.isEmpty else { return }
            // Roll back what didn't reach disk (unless a newer save replaced it), so the next save retries it.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if sessionFailed, self.lastSaved == session { self.lastSaved = nil }
                    for id in result.failedSnapshots where self.writtenSnapshots[id] == snapshotVersions[id] {
                        self.writtenSnapshots.removeValue(forKey: id)
                    }
                }
            }
        }
    }

    /// One debounced save once the device is unlocked again, for a save skipped while it was locked.
    private func saveAfterUnlock(for manager: BrowserTabManager) {
        guard unlockObserver == nil else { return }
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self, weak manager] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let observer = self.unlockObserver { NotificationCenter.default.removeObserver(observer) }
                self.unlockObserver = nil
                if let manager { self.scheduleSave(for: manager) }
            }
        }
    }

    /// Runs `body` on the main thread once every write queued so far has finished.
    nonisolated static func afterPendingWrites(_ body: @escaping @MainActor () -> Void) {
        ioQueue.async {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }

    nonisolated static func removeAllInteractionStates() {
        ioQueue.async {
            guard let dir = stateDirectory else { return }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Writes `states` (returning the IDs that reached disk) and deletes the files of tabs not in `keep`.
    /// Protection `UntilFirstUserAuthentication`, like Userscripts / Chats, so a write made while the device is locked
    /// (audio playing in the background) doesn't fail.
    @discardableResult
    private nonisolated static func writeStates(_ states: [(UUID, Data)], keeping keep: Set<UUID>) -> Set<UUID> {
        let fm = FileManager.default
        guard let dir = stateDirectory else { return [] }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var written = Set<UUID>()
        for (id, data) in states {
            let file = dir.appendingPathComponent("\(id.uuidString).plist")
            if (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                written.insert(id)
            }
        }
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return written }
        for file in files {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), keep.contains(id) { continue }
            try? fm.removeItem(at: file)
        }
        return written
    }

    /// Writes the session file (when given) and previews; reports whether the session file and which previews
    /// failed to reach disk.
    private nonisolated static func write(
        sessionData: Data?, snapshots: [(UUID, UIImage)], keeping keep: Set<UUID>
    ) -> (sessionWritten: Bool, failedSnapshots: [UUID]) {
        let fm = FileManager.default
        let allSnapshots = snapshots.map(\.0)
        guard let dir = directory else { return (false, allSnapshots) }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var sessionWritten = sessionData == nil
        if let sessionData, let file = fileURL {
            sessionWritten = (try? sessionData.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        }
        guard let snapDir = snapshotDirectory else { return (sessionWritten, allSnapshots) }
        try? fm.createDirectory(at: snapDir, withIntermediateDirectories: true)
        var failed: [UUID] = []
        for (id, image) in snapshots {
            guard let data = image.jpegData(compressionQuality: 0.6),
                  (try? data.write(to: snapDir.appendingPathComponent("\(id.uuidString).jpg"),
                                   options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
            else {
                failed.append(id)
                continue
            }
        }
        // Previews of tabs that are gone (closed, or never saved) are deleted.
        if let files = try? fm.contentsOfDirectory(at: snapDir, includingPropertiesForKeys: nil) {
            for file in files {
                let name = file.deletingPathExtension().lastPathComponent
                if let id = UUID(uuidString: name), keep.contains(id) { continue }
                try? fm.removeItem(at: file)
            }
        }
        return (sessionWritten, failed)
    }
}
