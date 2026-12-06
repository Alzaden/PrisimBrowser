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
                BrowserChromeState.shared.attach(to: activeTab.webView)
            }
            .onChange(of: hideBarOnScroll) { enabled in
                BrowserChromeState.shared.hideOnScrollEnabled = enabled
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
                BrowserChromeState.shared.expandBars()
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

    /// Future pages get the new user script; pages already open change at once, without a reload.
    private func applyDarkModeChange() {
        contentBlocker.invalidateAll()
        contentBlocker.onSettingsChanged?()
        for tab in tabManager.tabs {
            WebsiteDarkMode.shared.applyLive(to: tab.webView)
        }
    }
}
