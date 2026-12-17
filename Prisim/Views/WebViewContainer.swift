import SwiftUI
import UIKit.UIGestureRecognizerSubclass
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
/// - iOS 15.5–25: the web view stays full height. `setMinimumViewportInset(_:maximumViewportInset:)` tells WebKit
///   the collapsed (minimum) and expanded (maximum) chrome sizes, so `svh` / `lvh` / `100vh` stay fixed while the
///   bars shrink and grow (scroll-to-minimize), and the bottom chrome is a `scrollView.contentInset`. Resizing the
///   frame instead re-laid out every `100dvh` page on each collapse / expand.
/// - iOS 15.0–15.4: the web view's frame ends above the bottom chrome; only the top inset is a content inset.
///
/// Pull to Refresh (`ag_pullToRefresh`, on by default): the host owns one `UIRefreshControl` and moves it onto
/// whichever web view it currently hosts, so a tab that wakes with a new web view keeps (or drops) it.
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    var topInset: CGFloat = 0
    var leadingInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    /// Runs when the user pulls to refresh; defaults to reloading the hosted web view.
    var onPullToRefresh: (() -> Void)? = nil
    /// Two-finger pinch in on a fully zoomed-out page (Settings → Tabs & Gestures); nil turns the gesture off.
    var onPinchToTabs: (() -> Void)? = nil
    /// Runs when a finger comes down anywhere on the page (tap, scroll, pinch); Split View uses it to focus the pane.
    var onTouchDown: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(WebViewHostView.pullToRefreshKey) private var pullToRefresh = WebViewHostView.pullToRefreshDefault

    func makeUIView(context: Context) -> WebViewHostView {
        let container = WebViewHostView()
        container.generation = WebViewHostView.nextGeneration()
        container.backgroundColor = .clear
        let desiredStyle: UIUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        if webView.overrideUserInterfaceStyle != desiredStyle {
            webView.overrideUserInterfaceStyle = desiredStyle
        }
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        container.wantedWebView = webView
        container.host(webView)
        return container
    }

    func updateUIView(_ container: WebViewHostView, context: Context) {
        let desiredStyle: UIUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        if webView.overrideUserInterfaceStyle != desiredStyle {
            webView.overrideUserInterfaceStyle = desiredStyle
        }
        container.wantedWebView = webView
        if webView.superview !== container, container.mayTake(webView) {
            container.host(webView)
        }
        container.onPullToRefresh = onPullToRefresh
        container.setPullToRefreshEnabled(pullToRefresh)
        container.setPinchHandler(onPinchToTabs)
        container.setTouchDownHandler(onTouchDown)
        container.apply(top: topInset, leading: leadingInset, bottom: bottomInset, trailing: trailingInset)
    }

    static func dismantleUIView(_ container: WebViewHostView, coordinator: ()) {
        // Only drops this container's own control: a newer container may already host the same web view.
        container.tearDownPullToRefresh()
        container.releaseWebView()
    }
}

final class WebViewHostView: UIView, UIGestureRecognizerDelegate {
    /// UserDefaults key for the Pull to Refresh setting (default on).
    static let pullToRefreshKey = "ag_pullToRefresh"
    static let pullToRefreshDefault = true

    private weak var webView: WKWebView?

    // MARK: Ownership while SwiftUI swaps layouts
    //
    // Entering / leaving fullscreen or swapping Split View panes briefly keeps the outgoing and incoming containers
    // alive together, both wanting the same web view. If each simply took it whenever it wasn't its subview, every
    // re-host would trigger a layout pass that updated the other, which took it back: a layout feedback loop
    // ("Observation tracking feedback loop detected"); and an outgoing container that took the web view back just
    // before SwiftUI removed it left the page blank (switching the address bar between top and bottom in Split View).
    // So a container only takes a web view that its current host no longer wants, or from an older container, and one
    // that lets go of a web view another container wants (or is dismantled holding it) hands it over at once.

    /// Creation order, set by `WebViewContainer.makeUIView`: when two live containers want one web view, the newer
    /// one (the layout SwiftUI is moving to) keeps it.
    var generation = 0
    private static var generationCounter = 0
    static func nextGeneration() -> Int {
        generationCounter += 1
        return generationCounter
    }

    /// The web view SwiftUI currently asks this container to show (nil once dismantled).
    weak var wantedWebView: WKWebView?
    private static let liveContainers = NSHashTable<WebViewHostView>.weakObjects()

    func mayTake(_ webView: WKWebView) -> Bool {
        guard let owner = webView.superview as? WebViewHostView, owner !== self else { return true }
        return owner.wantedWebView !== webView || generation > owner.generation
    }

    /// Dismantled: stop wanting the web view and pass it to another container that does.
    func releaseWebView() {
        wantedWebView = nil
        guard let webView, webView.superview === self else { return }
        Self.handOff(webView, from: self)
    }

    /// Gives `webView` to the newest container that wants it, if any.
    private static func handOff(_ webView: WKWebView, from previousHost: WebViewHostView) {
        let next = liveContainers.allObjects
            .filter { $0 !== previousHost && $0.wantedWebView === webView }
            .max { $0.generation < $1.generation }
        next?.host(webView)
    }

    private var top: CGFloat = 0
    private var leading: CGFloat = 0
    private var bottom: CGFloat = 0
    private var trailing: CGFloat = 0

    var onPullToRefresh: (() -> Void)?
    private var pullToRefreshEnabled = false
    private var refreshControl: UIRefreshControl?
    private var loadingObservation: NSKeyValueObservation?
    private var refreshTimeout: DispatchWorkItem?

    /// iOS 26 exposes WebKit's obscured insets publicly.
    private static var supportsObscuredInsets: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// iOS 15.5–25: full-height web view + min/max viewport insets (no frame resize while the bars collapse).
    private static var usesViewportInsets: Bool {
        if supportsObscuredInsets { return false }
        if #available(iOS 15.5, *) { return true }
        return false
    }

    /// Frame-shrinking fallback (iOS 15.0–15.4 only).
    private static var shrinksFrameAboveBottomChrome: Bool {
        !supportsObscuredInsets && !usesViewportInsets
    }

    /// Smallest / largest bottom inset seen for the current size (collapsed / expanded bars).
    private var collapsedBottom: CGFloat?
    private var expandedBottom: CGFloat?
    private var viewportInsetSize: CGSize = .zero
    private var appliedViewportInsets: (min: UIEdgeInsets, max: UIEdgeInsets)?

    func host(_ webView: WKWebView) {
        // A tab that went to sleep hands over a new web view instance; drop the old one if it's still here.
        Self.liveContainers.add(self)
        var dropped: WKWebView?
        if let previous = self.webView, previous !== webView {
            detachRefreshControl(from: previous)
            if previous.superview === self {
                previous.removeFromSuperview()
                dropped = previous
            }
        }
        webView.removeFromSuperview()
        webView.autoresizingMask = []
        // A new web view instance (a woken tab) hasn't been told the viewport range yet.
        if self.webView !== webView { appliedViewportInsets = nil }
        self.webView = webView
        addSubview(webView)
        syncRefreshControl()
        setNeedsLayout()
        // Split View swap: the web view this container just let go of goes straight to the pane that wants it now.
        if let dropped { Self.handOff(dropped, from: self) }
    }

    // MARK: - Touch down (Split View pane focus)

    private var touchDownRecognizer: TouchDownGestureRecognizer?

    func setTouchDownHandler(_ handler: (() -> Void)?) {
        if let handler {
            let recognizer = touchDownRecognizer ?? {
                let recognizer = TouchDownGestureRecognizer()
                recognizer.delegate = self
                addGestureRecognizer(recognizer)
                touchDownRecognizer = recognizer
                return recognizer
            }()
            recognizer.onTouchDown = handler
        } else if let recognizer = touchDownRecognizer {
            removeGestureRecognizer(recognizer)
            touchDownRecognizer = nil
        }
    }

    // MARK: - Pinch for Tab Overview

    private var pinchHandler: (() -> Void)?
    private var pinchRecognizer: UIPinchGestureRecognizer?
    /// True when the pinch began with the page at its smallest zoom (so it can't be a page zoom-out).
    private var pinchStartedZoomedOut = false

    func setPinchHandler(_ handler: (() -> Void)?) {
        pinchHandler = handler
        if handler != nil, pinchRecognizer == nil {
            let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesEnded = false
            addGestureRecognizer(recognizer)
            pinchRecognizer = recognizer
        } else if handler == nil, let recognizer = pinchRecognizer {
            removeGestureRecognizer(recognizer)
            pinchRecognizer = nil
        }
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            if let scrollView = webView?.scrollView {
                pinchStartedZoomedOut = scrollView.zoomScale <= scrollView.minimumZoomScale * 1.02
            } else {
                pinchStartedZoomedOut = false
            }
        case .ended:
            if pinchStartedZoomedOut, recognizer.scale < 0.6 { pinchHandler?() }
            pinchStartedZoomedOut = false
        case .cancelled, .failed:
            pinchStartedZoomedOut = false
        default:
            break
        }
    }

    /// The page keeps its own pinch-to-zoom; this one only watches.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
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
    func apply(top: CGFloat, leading: CGFloat = 0, bottom: CGFloat, trailing: CGFloat = 0) {
        if abs(top - self.top) > 0.5
            || abs(leading - self.leading) > 0.5
            || abs(bottom - self.bottom) > 0.5
            || abs(trailing - self.trailing) > 0.5 {
            self.top = top
            self.leading = leading
            self.bottom = bottom
            self.trailing = trailing
            setNeedsLayout()
        }
        layoutIfNeeded()
        applyInsets()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let webView, webView.superview === self else { return }
        var frame = bounds
        if Self.shrinksFrameAboveBottomChrome {
            frame.size.height = max(0, frame.height - bottom)
        }
        if webView.frame != frame { webView.frame = frame }
        if Self.usesViewportInsets { applyViewportInsets() }
    }

    /// iOS 15.5–25: tells WebKit the range the chrome moves through, so viewport units don't change while it does.
    /// The range widens as new collapsed / expanded sizes are seen and resets when the view's size changes
    /// (rotation, split view). Skipped while the web view has no size: WebKit rejects insets larger than its frame.
    private func applyViewportInsets() {
        guard #available(iOS 15.5, *), let webView, webView.superview === self else { return }
        let size = webView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if size != viewportInsetSize {
            viewportInsetSize = size
            collapsedBottom = nil
            expandedBottom = nil
        }
        collapsedBottom = min(collapsedBottom ?? bottom, bottom)
        expandedBottom = max(expandedBottom ?? bottom, bottom)
        let minimum = UIEdgeInsets(top: top, left: 0, bottom: collapsedBottom ?? bottom, right: 0)
        let maximum = UIEdgeInsets(top: top, left: 0, bottom: expandedBottom ?? bottom, right: 0)
        guard minimum.top >= 0, minimum.bottom >= 0, maximum.bottom >= minimum.bottom,
              maximum.top + maximum.bottom < size.height else { return }
        if let applied = appliedViewportInsets, applied.min == minimum, applied.max == maximum { return }
        appliedViewportInsets = (minimum, maximum)
        webView.setMinimumViewportInset(minimum, maximumViewportInset: maximum)
    }

    private func applyInsets() {
        guard let webView, webView.superview === self else { return }
        let fitsAboveBottom = Self.shrinksFrameAboveBottomChrome
        if Self.usesViewportInsets { applyViewportInsets() }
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

/// Reports the first finger of every touch sequence, then fails at once: it never claims, delays or cancels a touch,
/// so the page's own taps, scrolling and zooming behave exactly as without it.
final class TouchDownGestureRecognizer: UIGestureRecognizer {
    var onTouchDown: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    convenience init() {
        self.init(target: nil, action: nil)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if numberOfTouches == touches.count { onTouchDown?() }
        state = .failed
    }
}
