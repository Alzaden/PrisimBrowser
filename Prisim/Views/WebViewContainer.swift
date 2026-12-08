import SwiftUI
import WebKit

/// Hosts an existing WKWebView instance inside SwiftUI without recreating it on view updates.
///
/// The web view lives inside a plain container view that this representable owns. When the layout changes
/// (e.g. toggling the bottom address bar), SwiftUI builds a new container before tearing down the old one;
/// hosting the shared WKWebView directly would let the old host's teardown pull it out of the new hierarchy,
/// leaving a blank page. `updateUIView` re-parents the web view if another container took it.
///
/// `topInset` / `bottomInset` describe browser chrome drawn over the page (status bar, bottom Safari bar).
/// A plain `scrollView.contentInset` only pads scrollable overflow — the layout viewport (`100vh`/`100dvh`,
/// `position: fixed; bottom: 0`) would still extend under the chrome. So:
/// - iOS 26+: `obscuredContentInsets` shrinks the layout viewport to the unobscured area (what Safari does),
///   while the page still scrolls edge-to-edge behind the translucent chrome.
/// - Earlier: the web view's frame ends above the bottom chrome; only the top inset is a content inset.
///
/// Pull to Refresh (`ag_pullToRefresh`, on by default): the host owns one `UIRefreshControl` and moves it onto
/// whichever web view it currently hosts, so a tab that wakes with a new web view keeps (or drops) it.
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// Runs when the user pulls to refresh; defaults to reloading the hosted web view.
    var onPullToRefresh: (() -> Void)? = nil

    @AppStorage(WebViewHostView.pullToRefreshKey) private var pullToRefresh = WebViewHostView.pullToRefreshDefault

    func makeUIView(context: Context) -> WebViewHostView {
        let container = WebViewHostView()
        container.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        container.host(webView)
        return container
    }

    func updateUIView(_ container: WebViewHostView, context: Context) {
        if webView.superview !== container {
            container.host(webView)
        }
        container.onPullToRefresh = onPullToRefresh
        container.setPullToRefreshEnabled(pullToRefresh)
        container.apply(top: topInset, bottom: bottomInset)
    }

    static func dismantleUIView(_ container: WebViewHostView, coordinator: ()) {
        // Only drops this container's own control: a newer container may already host the same web view.
        container.tearDownPullToRefresh()
    }
}

final class WebViewHostView: UIView {
    /// UserDefaults key for the Pull to Refresh setting (default on).
    static let pullToRefreshKey = "ag_pullToRefresh"
    static let pullToRefreshDefault = true

    private weak var webView: WKWebView?
    private var top: CGFloat = 0
    private var bottom: CGFloat = 0

    var onPullToRefresh: (() -> Void)?
    private var pullToRefreshEnabled = false
    private var refreshControl: UIRefreshControl?
    private var loadingObservation: NSKeyValueObservation?
    private var refreshTimeout: DispatchWorkItem?

    /// iOS 26 exposes WebKit's obscured insets publicly; before that the frame has to shrink instead.
    private static var supportsObscuredInsets: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    func host(_ webView: WKWebView) {
        // A tab that went to sleep hands over a new web view instance; drop the old one if it's still here.
        if let previous = self.webView, previous !== webView {
            detachRefreshControl(from: previous)
            if previous.superview === self { previous.removeFromSuperview() }
        }
        webView.removeFromSuperview()
        webView.autoresizingMask = []
        self.webView = webView
        addSubview(webView)
        syncRefreshControl()
        setNeedsLayout()
    }

    // MARK: - Pull to Refresh

    func setPullToRefreshEnabled(_ enabled: Bool) {
        guard enabled != pullToRefreshEnabled else { return }
        pullToRefreshEnabled = enabled
        syncRefreshControl()
    }

    /// Puts the refresh control on the hosted web view when enabled; otherwise removes any refresh control
    /// from its scroll view so pulling down does nothing.
    private func syncRefreshControl() {
        guard let webView else { return }
        if pullToRefreshEnabled {
            let control = refreshControl ?? makeRefreshControl()
            if webView.scrollView.refreshControl !== control {
                webView.scrollView.refreshControl = control
            }
        } else {
            detachRefreshControl(from: webView)
            webView.scrollView.refreshControl = nil
            refreshControl = nil
        }
    }

    func tearDownPullToRefresh() {
        if let webView { detachRefreshControl(from: webView) }
        refreshControl = nil
        pullToRefreshEnabled = false
    }

    private func makeRefreshControl() -> UIRefreshControl {
        let control = UIRefreshControl()
        control.addTarget(self, action: #selector(handlePullToRefresh), for: .valueChanged)
        refreshControl = control
        return control
    }

    private func detachRefreshControl(from webView: WKWebView) {
        finishRefreshing()
        if let control = refreshControl, webView.scrollView.refreshControl === control {
            webView.scrollView.refreshControl = nil
        }
    }

    @objc private func handlePullToRefresh() {
        guard let webView else {
            refreshControl?.endRefreshing()
            return
        }
        // Stop the spinner as soon as the reload starts, or after a short delay if it never does.
        loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { self?.finishRefreshing() }
        }
        let timeout = DispatchWorkItem { [weak self] in self?.finishRefreshing() }
        refreshTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeout)

        if let onPullToRefresh {
            onPullToRefresh()
        } else if webView.url != nil {
            webView.reload()
        }
    }

    private func finishRefreshing() {
        loadingObservation?.invalidate()
        loadingObservation = nil
        refreshTimeout?.cancel()
        refreshTimeout = nil
        if refreshControl?.isRefreshing == true {
            refreshControl?.endRefreshing()
        }
    }

    /// Called on every SwiftUI update; only touches the web view when something actually changed.
    func apply(top: CGFloat, bottom: CGFloat) {
        if abs(top - self.top) > 0.5 || abs(bottom - self.bottom) > 0.5 {
            self.top = top
            self.bottom = bottom
            setNeedsLayout()
        }
        layoutIfNeeded()
        applyInsets()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let webView, webView.superview === self else { return }
        var frame = bounds
        if !Self.supportsObscuredInsets {
            frame.size.height = max(0, frame.height - bottom)
        }
        if webView.frame != frame { webView.frame = frame }
    }

    private func applyInsets() {
        guard let webView, webView.superview === self else { return }
        let fitsAboveBottom = !Self.supportsObscuredInsets
        let target = UIEdgeInsets(top: top, left: 0, bottom: fitsAboveBottom ? 0 : bottom, right: 0)

        if #available(iOS 26.0, *), webView.obscuredContentInsets != target {
            webView.obscuredContentInsets = target
        }

        let scrollView = webView.scrollView
        guard scrollView.contentInset != target else { return }
        let wasAtTop = scrollView.contentOffset.y <= -scrollView.contentInset.top + 1
        scrollView.contentInset = target
        scrollView.verticalScrollIndicatorInsets = target
        if wasAtTop {
            scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: -top)
        }
    }
}
