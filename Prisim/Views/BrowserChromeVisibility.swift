import SwiftUI
import UIKit
import WebKit

/// Browser chrome visibility: Fullscreen (every bar hidden, page menu → "Fullscreen") and Hide Toolbar on Scroll
/// (`ag_hideBarOnScroll`, on by default: the bars shrink to a compact address strip while scrolling down and come back
/// when scrolling up, at the top of the page, or on a tap of the strip).
///
/// The visible tab's scroll view is watched with KVO on `contentOffset` (the web view's scroll-view delegate is left
/// alone). Only the user's own scrolling counts, so layout changes and script scrolls never toggle the bars.
@MainActor
final class BrowserChromeState: ObservableObject {
    static let shared = BrowserChromeState()
    nonisolated static let hideOnScrollKey = "ag_hideBarOnScroll"

    @Published private(set) var isFullscreen = false
    @Published private(set) var barsCollapsed = false

    /// Mirrors the `ag_hideBarOnScroll` setting (kept current by `BrowserFeatureHost`).
    var hideOnScrollEnabled = true {
        didSet { if !collapsesOnScroll { expandBars() } }
    }

    /// Focus Mode (`ag_focusModeEnabled`, kept current by `BrowserFeatureHost`): the bars hide after a short scroll
    /// down (even with Hide Toolbar on Scroll off), the compact address strip goes too, and only a deliberate scroll
    /// up, the top of the page or a new tab brings them back.
    var focusModeEnabled = false {
        didSet { if !collapsesOnScroll { expandBars() } }
    }

    private var collapsesOnScroll: Bool { hideOnScrollEnabled || focusModeEnabled }

    private weak var observedScrollView: UIScrollView?
    private var observation: NSKeyValueObservation?
    private var lastOffsetY: CGFloat = 0
    /// Distance scrolled in the current direction since the last change of direction.
    private var travel: CGFloat = 0
    /// Scrolling this far in one direction hides / shows the bars (Focus Mode: hides sooner, shows later).
    private var hideThreshold: CGFloat { focusModeEnabled ? 12 : 36 }
    private var showThreshold: CGFloat { focusModeEnabled ? 80 : 36 }

    private init() {}

    // MARK: Fullscreen

    func enterFullscreen() {
        guard !isFullscreen else { return }
        withAnimation(.easeInOut(duration: 0.22)) { isFullscreen = true }
    }

    func exitFullscreen() {
        guard isFullscreen else { return }
        withAnimation(.easeInOut(duration: 0.22)) { isFullscreen = false }
        expandBars()
    }

    // MARK: Hide on scroll

    /// Spring shared by collapse / expand, so the floating glass bar morphs into (and out of) Safari's compact
    /// domain pill instead of cross-fading.
    static let morphAnimation = Animation.spring(response: 0.42, dampingFraction: 0.82)

    func expandBars() {
        travel = 0
        guard barsCollapsed else { return }
        withAnimation(Self.morphAnimation) { barsCollapsed = false }
    }

    private func collapseBars() {
        guard !barsCollapsed else { return }
        withAnimation(Self.morphAnimation) { barsCollapsed = true }
    }

    /// Launch argument `-AGCollapseBars YES` (screenshots): shows the minimised bar without a real scroll.
    func collapseForScreenshot() {
        guard hideOnScrollEnabled, !isFullscreen else { return }
        collapseBars()
    }

    /// Follows the visible tab's scroll view (call whenever the active tab, or its web view, changes).
    func attach(to webView: WKWebView) {
        let scrollView = webView.scrollView
        guard scrollView !== observedScrollView else { return }
        observation?.invalidate()
        observedScrollView = scrollView
        lastOffsetY = scrollView.contentOffset.y
        observation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            // UIKit reports scrolling on the main thread.
            MainActor.assumeIsolated {
                self?.scrolled(scrollView)
            }
        }
        expandBars()
    }

    private func scrolled(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        let delta = y - lastOffsetY
        lastOffsetY = y
        guard collapsesOnScroll, !isFullscreen else { return }

        // At (or above) the top of the page the bars are always shown.
        let top = -scrollView.adjustedContentInset.top
        if y <= top + 4 {
            expandBars()
            return
        }
        // Only the user's own scrolling (a drag or its momentum).
        guard scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else { return }
        // A page that barely scrolls keeps its bars.
        guard scrollView.contentSize.height > scrollView.bounds.height + 120 else { return }
        // Rubber-banding past the end isn't a change of direction.
        let maxY = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        guard y < maxY else { return }

        if delta == 0 { return }
        if (delta > 0) != (travel > 0) { travel = 0 }
        travel += delta
        if travel > hideThreshold {
            collapseBars()
        } else if travel < -showThreshold {
            expandBars()
        }
    }
}

/// Top layout only: the address bar shrunk while scrolling, the site's name only. Tapping it brings the full bars
/// back. (The bottom layout's minimised state is the glass domain pill in `TopBarView`.)
struct CompactAddressBar: View {
    @ObservedObject var tab: BrowserTab
    let onExpand: () -> Void

    @AppStorage(BrowsingPrefs.showUnicodeDomainsKey) private var showUnicodeDomains = false

    /// Always the site name here (the strip is too small for a full address); Unicode domains follow the setting.
    private var displayHost: String {
        AddressDisplay.text(for: tab.urlString, fullURL: false, unicode: showUnicodeDomains)
    }

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 4) {
                if tab.isPrivate {
                    Image(systemName: "hand.raised.fill")
                } else if tab.urlString.lowercased().hasPrefix("https://") {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(displayHost)
                    .lineLimit(1)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.primary.opacity(0.75))
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottomLeading) {
            if tab.isLoading {
                CompactProgressBar(progressState: tab.progressState)
            }
        }
        .background(.bar)
        .accessibilityLabel("Show Toolbar, \(displayHost)")
    }
}

/// The compact strip's 2pt loading bar; the only view observing `TabProgressState`, so progress ticks re-render
/// just this bar.
private struct CompactProgressBar: View {
    @ObservedObject var progressState: TabProgressState

    var body: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: geo.size.width * max(0.05, progressState.progress), height: 2)
        }
        .frame(height: 2)
    }
}

/// Fullscreen exit controls: a small translucent pill (fades after a moment) and thin edge strips at the top and
/// bottom; swiping down from the top strip or up from the bottom strip leaves fullscreen too.
struct FullscreenExitControls: View {
    let onExit: () -> Void
    @State private var dimmed = false

    var body: some View {
        ZStack {
            // Edge strips sit flush against the physical screen edges (inside the status-bar / home-indicator
            // areas), so they never overlap the exit pill, which stays within the safe area.
            VStack(spacing: 0) {
                edgeStrip(height: 22) { $0 > 28 }
                Spacer(minLength: 0)
                    .allowsHitTesting(false)
                edgeStrip(height: 18) { $0 < -28 }
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                    .allowsHitTesting(false)
                Button(action: onExit) {
                    Label("Exit Fullscreen", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(minHeight: 38)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())
                .opacity(dimmed ? 0.72 : 1)
                .padding(.bottom, 16)
            }
        }
        .task {
            // `try?` alone would swallow the cancellation of a dismissed overlay and still animate its state.
            guard (try? await Task.sleep(nanoseconds: 2_500_000_000)) != nil else { return }
            withAnimation(.easeOut(duration: 0.4)) { dimmed = true }
        }
    }

    /// A thin transparent band that reacts to a vertical swipe (`shouldExit` gets the vertical translation).
    private func edgeStrip(height: CGFloat, shouldExit: @escaping (CGFloat) -> Bool) -> some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onEnded { value in
                        if shouldExit(value.translation.height) { onExit() }
                    }
            )
            .accessibilityHidden(true)
    }
}
