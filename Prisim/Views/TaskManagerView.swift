import Darwin
import SwiftUI

/// Browser Task Manager showing live resident memory, open/sleeping tabs, loaded WebExtensions,
/// active downloads, and background services with quick Sleep/Wake/Close/Stop actions.
struct TaskManagerView: View {
    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var downloadManager: DownloadManager
    @ObservedObject var contentBlocker: ContentBlockerManager
    @ObservedObject var agentController: AgentTakeoverController
    @ObservedObject private var extensionManager = WebExtensionManager.shared
    let hidePrivateContent: Bool
    /// True when pushed inside another `NavigationStack` (e.g. Settings), so it doesn't wrap itself in one.
    let embedded: Bool
    /// Called for Done and after switching to a tab; defaults to dismissing this view.
    /// Settings passes its own dismiss so the whole sheet closes, not just this page.
    let onClose: (() -> Void)?

    @AppStorage("ag_backgroundPlayback") private var backgroundPlayback = true
    @Environment(\.dismiss) private var dismiss
    /// Bumped after Sleep / Wake so the memory row re-reads right away instead of waiting for its next poll.
    @State private var memoryRefreshToken = 0

    init(
        tabManager: BrowserTabManager,
        downloadManager: DownloadManager,
        contentBlocker: ContentBlockerManager,
        agentController: AgentTakeoverController,
        hidePrivateContent: Bool,
        embedded: Bool = false,
        onClose: (() -> Void)? = nil
    ) {
        self.tabManager = tabManager
        self.downloadManager = downloadManager
        self.contentBlocker = contentBlocker
        self.agentController = agentController
        self.hidePrivateContent = hidePrivateContent
        self.embedded = embedded
        self.onClose = onClose
    }

    var body: some View {
        if embedded {
            content
        } else {
            CompatNavigationStack { content }
        }
    }

    private var content: some View {
        List {
            overviewSection
            tabsSection
            if WebExtensionManager.isSupported {
                extensionsSection
            }
            downloadsSection
            servicesSection
        }
        .navigationTitle("Task Manager")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { close() }
                    .compatFontWeight(.semibold)
            }
        }
    }

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    // MARK: - Overview

    private var liveTabCount: Int {
        tabManager.tabs.filter { !$0.isSleeping }.count
    }

    private var sleepingTabCount: Int {
        tabManager.tabs.filter(\.isSleeping).count
    }

    private var activeDownloadsCount: Int {
        downloadManager.downloads.filter { $0.isActive && !$0.isPaused }.count
    }

    private var loadedExtensionsCount: Int {
        extensionManager.extensions.filter { extensionManager.isLoaded($0.id) }.count
    }

    private var keptActiveTabCount: Int {
        tabManager.tabs.filter(\.keepActiveInBackground).count
    }

    private var sleepableTabs: [BrowserTab] {
        // On-screen tabs (the active tab and both Split View panes) and Keep Active tabs never auto-sleep.
        tabManager.tabs.filter { !$0.isSleeping && !isOnScreen($0) && !$0.keepActiveInBackground }
    }

    private func isOnScreen(_ tab: BrowserTab) -> Bool {
        tab.id == tabManager.activeTabID || tabManager.isInSplitPair(tab.id)
    }

    private var overviewSection: some View {
        Section {
            // Polls on its own, so only this row re-renders every few seconds.
            MemoryUsageRow(refreshToken: memoryRefreshToken)
            let tabsSummary = keptActiveTabCount > 0
                ? "\(liveTabCount) live · \(sleepingTabCount) sleeping · \(keptActiveTabCount) kept active"
                : "\(liveTabCount) live · \(sleepingTabCount) sleeping"
            metricRow("Tabs", value: tabsSummary, icon: "square.on.square", tint: .indigo)
            if WebExtensionManager.isSupported {
                metricRow("Extensions", value: "\(loadedExtensionsCount) loaded", icon: "puzzlepiece.extension", tint: .orange)
            }
            metricRow("Active Downloads", value: "\(activeDownloadsCount)", icon: "arrow.down.circle", tint: .teal)

            if !sleepableTabs.isEmpty {
                Button {
                    for tab in sleepableTabs {
                        tab.sleep()
                    }
                    memoryRefreshToken &+= 1
                } label: {
                    Label("Sleep \(sleepableTabs.count) Inactive \(sleepableTabs.count == 1 ? "Tab" : "Tabs")", systemImage: "moon.zzz")
                }
            }
        } header: {
            Text("Overview")
        }
    }

    private func metricRow(_ title: String, value: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 24)
            Text(title)
            Spacer()
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Tabs

    private var tabsSection: some View {
        Section {
            ForEach(tabManager.tabs) { tab in
                tabRow(tab)
            }
        } header: {
            Text("Tabs (\(tabManager.tabs.count))")
        }
    }

    private func tabRow(_ tab: BrowserTab) -> some View {
        let isActive = tab.id == tabManager.activeTabID
        // Sleep / Wake isn't offered for a tab on screen (the active tab or a Split View pane) or kept active.
        let canSleep = !isOnScreen(tab) && (tab.isSleeping || !tab.keepActiveInBackground)
        let masked = tab.isPrivate && hidePrivateContent
        let titleText = masked ? "Private Tab" : (tab.title.isEmpty ? "New Tab" : tab.title)
        let detailText = masked ? "Locked" : (URL(string: tab.urlString)?.host ?? tab.urlString)

        return HStack(spacing: 10) {
            Button {
                tabManager.selectTab(tab)
                close()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(titleText)
                            .font(.subheadline.weight(isActive ? .semibold : .regular))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if isActive {
                            badge("Active", color: .blue)
                        }
                        if tab.isPrivate {
                            badge("Private", color: .purple)
                        }
                        if tab.isEssential {
                            badge("Essential", color: .orange)
                        }
                        if tab.keepActiveInBackground {
                            badge("Keep Active", icon: "bolt.circle.fill", color: .cyan)
                        }
                        if tab.isLoading {
                            badge("Loading", color: .teal)
                        } else if tab.isSleeping {
                            badge("Sleeping", color: .gray)
                        } else {
                            badge("Live", color: .green)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(detailText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if !masked && tab.blockedCount > 0 {
                            Text("· \(tab.blockedCount) blocked")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if canSleep {
                Button {
                    if tab.isSleeping {
                        tab.wake()
                    } else {
                        tab.sleep()
                    }
                    memoryRefreshToken &+= 1
                } label: {
                    Image(systemName: tab.isSleeping ? "bolt.fill" : "moon.zzz.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(tab.isSleeping ? .orange : .indigo)
                        .frame(width: 30, height: 30)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.isSleeping ? "Wake tab" : "Sleep tab")
            }

            if tabManager.tabs.count > 1 {
                Button(role: .destructive) {
                    tabManager.closeTab(tab)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close tab")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if tabManager.tabs.count > 1 {
                Button("Close", role: .destructive) {
                    tabManager.closeTab(tab)
                }
            }
        }
        .contextMenu {
            Button {
                tabManager.selectTab(tab)
                close()
            } label: {
                Label("Switch to Tab", systemImage: "arrow.right.circle")
            }
            Toggle(isOn: Binding(
                get: { tab.keepActiveInBackground },
                set: {
                    tabManager.setKeepActiveInBackground($0, for: tab)
                    memoryRefreshToken &+= 1
                }
            )) {
                Label("Keep Active in Background", systemImage: "bolt.circle")
            }
            if canSleep {
                Button {
                    if tab.isSleeping { tab.wake() } else { tab.sleep() }
                    memoryRefreshToken &+= 1
                } label: {
                    Label(tab.isSleeping ? "Wake Tab" : "Sleep Tab", systemImage: tab.isSleeping ? "bolt" : "moon.zzz")
                }
            }
            if !tab.isSleeping {
                Button {
                    if tab.isLoading { tab.webView.stopLoading() } else { tab.webView.reload() }
                } label: {
                    Label(tab.isLoading ? "Stop Loading" : "Reload", systemImage: tab.isLoading ? "xmark" : "arrow.clockwise")
                }
            }
            if tabManager.tabs.count > 1 {
                Button(role: .destructive) {
                    tabManager.closeTab(tab)
                } label: {
                    Label("Close Tab", systemImage: "trash")
                }
            }
        }
    }

    private func badge(_ text: String, icon: String? = nil, color: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundColor(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.15), in: Capsule())
    }

    // MARK: - Extensions

    private var extensionsSection: some View {
        Section {
            if extensionManager.extensions.isEmpty {
                Text("No extensions installed.")
                    .foregroundColor(.secondary)
            } else {
                ForEach(extensionManager.extensions) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.subheadline)
                            Text("v\(item.version) · \(extensionManager.isLoaded(item.id) ? "Loaded" : "Disabled")")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { item.isEnabled },
                            set: { extensionManager.setEnabled($0, for: item.id) }
                        ))
                        .labelsHidden()
                    }
                }
            }
        } header: {
            Text("Extensions (\(extensionManager.extensions.count))")
        }
    }

    // MARK: - Downloads

    private var downloadsSection: some View {
        Section {
            if downloadManager.downloads.isEmpty {
                Text("No active or recent downloads.")
                    .foregroundColor(.secondary)
            } else {
                ForEach(downloadManager.downloads) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            // Locked Private Browsing: don't reveal what a Private tab downloaded.
                            Text(item.isPrivate && hidePrivateContent ? "Private Download" : item.filename)
                                .font(.subheadline)
                                .lineLimit(1)
                            if let error = item.errorMessage {
                                Text(error)
                                    .font(.caption)
                                    .foregroundColor(.red)
                                    .lineLimit(1)
                            } else if item.isCompleted {
                                Text(item.isPrivate ? "Completed (Private)" : "Completed")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            } else if item.isCancelled {
                                Text("Cancelled")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                ProgressView(value: item.progress)
                                    .tint(item.isPaused ? .orange : .accentColor)
                                if item.isPaused {
                                    Text("Paused")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                        Spacer()
                        downloadControls(for: item)
                    }
                }
            }
        } header: {
            Text("Downloads (\(downloadManager.downloads.count))")
        }
    }

    /// Pause / Resume (URLSession transfers) and Stop for active downloads; Retry for failed or cancelled ones;
    /// Remove for the rest. Borderless, so each button in the row takes its own tap.
    @ViewBuilder
    private func downloadControls(for item: DownloadItem) -> some View {
        HStack(spacing: 12) {
            if item.isActive {
                if item.isPaused {
                    rowIconButton("play.fill", label: "Resume", tint: .accentColor) { downloadManager.resumeDownload(item) }
                } else if downloadManager.canPause(item) {
                    rowIconButton("pause.fill", label: "Pause", tint: .accentColor) { downloadManager.pauseDownload(item) }
                }
                rowIconButton("stop.fill", label: "Stop", tint: .red) { downloadManager.stopDownload(item) }
            } else {
                if item.isFailedOrCancelled && item.canRetry {
                    rowIconButton("arrow.clockwise", label: "Retry", tint: .accentColor) { downloadManager.retryDownload(item) }
                }
                rowIconButton("xmark.circle.fill", label: "Remove", tint: .secondary) { downloadManager.removeDownload(item) }
            }
        }
    }

    private func rowIconButton(_ systemImage: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }

    // MARK: - Background Services

    private var totalBlockedCount: Int {
        tabManager.tabs.reduce(0) { $0 + $1.blockedCount }
    }

    private var servicesSection: some View {
        Section {
            HStack {
                Label("Spark AI", systemImage: "sparkles")
                Spacer()
                if agentController.isRunning {
                    Text("Running")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.purple)
                    Button("Stop", role: .destructive) {
                        agentController.stopTakeover()
                    }
                    .font(.caption.weight(.semibold))
                } else {
                    Text("Idle")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Label("Ad & Tracker Blocker", systemImage: "shield.lefthalf.filled")
                Spacer()
                Text(contentBlocker.ubolEnabled
                     ? "\(contentBlocker.ubolMode.title) · \(totalBlockedCount) blocked"
                     : "Disabled")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            HStack {
                Label("Background Audio", systemImage: "play.circle")
                Spacer()
                Text(backgroundPlayback ? "Enabled" : "Disabled")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Background Services")
        }
    }

}

// MARK: - Memory row

/// "App Memory" row of the Task Manager. It owns its polling (every 3 s), so the reading changing re-renders only
/// this row, not the tab / download / extension lists. Shows the app's physical footprint (`phys_footprint`, the
/// figure iOS uses for memory limits and Xcode's memory gauge).
private struct MemoryUsageRow: View {
    /// Changed by the parent after Sleep / Wake to force an immediate re-read.
    let refreshToken: Int

    @State private var memoryBytes: UInt64 = MemoryUsageRow.currentFootprint()

    private static let pollInterval: UInt64 = 3_000_000_000 // 3 s

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "memorychip")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.blue)
                .frame(width: 24)
            Text("App Memory")
            Spacer()
            Text(Self.formatBytes(memoryBytes))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
        }
        .task(id: refreshToken) {
            while !Task.isCancelled {
                let bytes = Self.currentFootprint()
                if bytes != memoryBytes { memoryBytes = bytes }
                try? await Task.sleep(nanoseconds: Self.pollInterval)
            }
        }
    }

    /// The task's physical footprint from `TASK_VM_INFO` (0 if unavailable).
    static func currentFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }
}
