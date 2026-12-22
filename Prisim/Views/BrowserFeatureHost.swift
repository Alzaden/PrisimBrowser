import Combine
import SwiftUI
import WebKit

/// Invisible helper behind `BrowserView` that runs the page features which don't own any chrome themselves:
/// - Website Dark Mode: re-attaches scripts and applies the change live to open tabs when a setting changes.
/// - Hide Toolbar on Scroll: keeps `BrowserChromeState` watching the visible tab's (current) web view.
/// - Offline error panel: retries an offline page once the connection comes back.
/// - Geolocation pre-prompt: presents "<site> wants to use your location".
struct BrowserFeatureHost: View {
    @ObservedObject var tabManager: BrowserTabManager
    let contentBlocker: ContentBlockerManager

    @ObservedObject private var geolocation = GeolocationPrePrompt.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @AppStorage(WebsiteDarkMode.globalKey) private var websiteDarkMode = WebsiteDarkMode.defaultEnabled
    @AppStorage(BrowserChromeState.hideOnScrollKey) private var hideBarOnScroll = true
    @AppStorage(BrowsingPrefs.focusModeKey) private var focusMode = false

    var body: some View {
        let activeTab = tabManager.activeTab
        Color.clear
            .alert(
                geolocation.request.map { "“\($0.host)” wants to use your location" } ?? "",
                isPresented: Binding(
                    get: { geolocation.request != nil && geolocation.request?.tabID == tabManager.activeTabID },
                    set: { if !$0 { geolocation.answer(.dismissed) } }
                ),
                presenting: geolocation.request
            ) { _ in
                Button("Allow Once") { geolocation.answer(.allowOnce) }
                Button("Always Allow on This Site") { geolocation.answer(.alwaysAllow) }
                Button("Don't Allow", role: .cancel) { geolocation.answer(.deny) }
            } message: { _ in
                Text("If you allow it, iOS may also ask whether Prisim can use your location. You can change this later in Website Settings.")
            }
            .onAppear {
                BrowserChromeState.shared.hideOnScrollEnabled = hideBarOnScroll
                BrowserChromeState.shared.focusModeEnabled = focusMode
                BrowserChromeState.shared.attach(to: activeTab.webView)
            }
            .onChange(of: hideBarOnScroll) { enabled in
                BrowserChromeState.shared.hideOnScrollEnabled = enabled
            }
            .onChange(of: focusMode) { enabled in
                BrowserChromeState.shared.focusModeEnabled = enabled
            }
            .onChange(of: websiteDarkMode) { _ in
                WebsiteDarkMode.shared.globalSettingChanged()
            }
            .onReceive(WebsiteDarkMode.shared.changes) { _ in
                applyDarkModeChange()
            }
            // The visible tab changed: a question for another tab is answered "no" this time.
            .onReceive(tabManager.$activeTabID) { newID in
                if let request = geolocation.request, request.tabID != newID {
                    geolocation.answer(.dismissed)
                }
                // A Website Dark Mode change made while this tab was in the background reaches it now.
                if let tab = tabManager.tabs.first(where: { $0.id == newID }) {
                    WebsiteDarkMode.shared.applyPendingLiveUpdate(to: tab, isPrivate: tab.isPrivate)
                }
                BrowserChromeState.shared.expandBars()
                // Follow the new tab's scroll view; attach invalidates the previous tab's KVO observation.
                reattachScrollObserver()
            }
            // Re-subscribed for whichever tab is active. A sleeping tab swaps its web view on wake, so the scroll
            // observer follows the tab's *current* web view (attach is a no-op when nothing changed).
            .onReceive(activeTab.$isSleeping) { _ in
                reattachScrollObserver()
            }
            .onReceive(activeTab.$urlString) { _ in
                reattachScrollObserver()
            }
            .onReceive(network.$isOnline.removeDuplicates()) { online in
                guard online else { return }
                let tab = tabManager.activeTab
                guard tab.pageError?.isOffline == true, !tab.isLoading else { return }
                tab.retryFailedLoad()
            }
            .allowsHitTesting(false)
    }

    private func reattachScrollObserver() {
        // After the current update, so a web view swapped in alongside the published change is already in place.
        let manager = tabManager
        Task { @MainActor in
            BrowserChromeState.shared.attach(to: manager.activeTab.webView)
        }
    }

    /// Future pages get the new user script; the visible page changes at once, without a reload. Background tabs
    /// are only marked and change when they're shown (see the `$activeTabID` handler), so a change doesn't run
    /// Dark Reader in every open tab at the same time.
    private func applyDarkModeChange() {
        contentBlocker.invalidateAll()
        contentBlocker.onSettingsChanged?()
        let active = tabManager.activeTab
        // Split View: the other pane is on screen too, so it changes now instead of when it gets focus.
        let visible = tabManager.tabs.filter { $0.id == active.id || tabManager.isInSplitPair($0.id) }
        for tab in visible {
            WebsiteDarkMode.shared.applyLive(to: tab, isPrivate: tab.isPrivate)
        }
        let visibleIDs = Set(visible.map(\.id))
        WebsiteDarkMode.shared.markNeedsLiveUpdate(tabManager.tabs.filter { !visibleIDs.contains($0.id) }.map(\.id))
    }
}
