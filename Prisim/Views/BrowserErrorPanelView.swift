import SwiftUI

extension BrowserTab {
    /// Loads the address that failed again (error panel's button, and automatically when the device reconnects).
    func retryFailedLoad() {
        guard let error = pageError else { return }
        if let url = error.failingURL {
            navigate(to: url.absoluteString)
        } else if let live = liveWebView, live.url != nil {
            live.reload()
        } else if !urlString.isEmpty {
            // No live page to reload (tab slept, or the very first load failed): `reload()` on an empty web view
            // is a no-op, which left the panel stuck on "Try Again".
            navigate(to: urlString)
        }
    }
}

/// Shown over the visible tab when its last main-frame load failed (offline, host not found, not responding,
/// insecure connection). Offline pages reload by themselves once the connection is back (`BrowserFeatureHost`).
struct BrowserErrorPanelView: View {
    @ObservedObject var tab: BrowserTab
    var topInset: CGFloat = 0
    var leadingInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    @ObservedObject private var network = NetworkMonitor.shared

    var body: some View {
        if let error = tab.pageError {
            ZStack {
                Color(.systemBackground).ignoresSafeArea()
                VStack(spacing: 14) {
                    Image(systemName: error.systemImage)
                        .font(.system(size: 46, weight: .regular))
                        .foregroundColor(.secondary)
                        .padding(.bottom, 4)
                    Text(error.title)
                        .font(.title3.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(error.message)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    if error.isOffline && !network.isOnline {
                        Label("Waiting for a connection…", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Button {
                        tab.retryFailedLoad()
                    } label: {
                        HStack(spacing: 8) {
                            if tab.isLoading {
                                ProgressView().controlSize(.small)
                            }
                            Text(tab.isLoading ? "Retrying…" : "Try Again")
                        }
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(tab.isLoading)
                    .padding(.top, 6)

                    secondaryButton(for: error)
                }
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
                .padding(.leading, leadingInset + 32)
                .padding(.trailing, trailingInset + 32)
                .frame(maxWidth: 440)
            }
            .transition(.opacity)
        }
    }

    /// The failed load never replaced the page underneath: show that page again. Otherwise go back, if possible.
    @ViewBuilder
    private func secondaryButton(for error: BrowserPageError) -> some View {
        // `liveWebView`, not `webView`: reading `webView` during body evaluation would build a WKWebView (and mutate
        // tab state) for a slept tab that still carries its error.
        if let current = tab.liveWebView?.url, current != error.failingURL {
            Button("Show Previous Page") { tab.pageError = nil }
                .font(.subheadline.weight(.semibold))
        } else if tab.canGoBack {
            Button("Go Back") {
                tab.pageError = nil
                tab.goBack()
            }
            .font(.subheadline.weight(.semibold))
        }
    }
}
