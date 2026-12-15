import SwiftUI

/// Split View (Duo): two tabs on screen at once. Top / bottom in portrait (the iPhone layout), left / right once the
/// area is wider than tall (landscape, iPad). A draggable divider sets the share of each pane; tapping its handle
/// offers Swap Panes, Reset 50/50 and Close Split View. The focused pane (the one the address bar and toolbar
/// control) gets a thin accent outline.
///
/// While the divider is dragged the ratio lives in this view's own state, so only this view re-renders; the final
/// value is written back to `BrowserTabManager` once, when the finger lifts.
struct SplitDuoView<Pane: View>: View {
    let primary: BrowserTab
    let secondary: BrowserTab
    let focusedPane: BrowserTabManager.SplitPane
    let ratio: CGFloat
    /// Chrome drawn over the page area (status bar / top address bar, bottom Safari bar).
    let topInset: CGFloat
    let bottomInset: CGFloat
    /// Builds one pane's page (web view, error panel, start page) for the insets that pane should honour.
    let pane: (BrowserTab, BrowserTabManager.SplitPane, _ top: CGFloat, _ bottom: CGFloat) -> Pane
    let onFocus: (BrowserTabManager.SplitPane) -> Void
    let onRatioChange: (CGFloat) -> Void
    let onSwap: () -> Void
    let onReset: () -> Void
    let onClose: () -> Void

    @AppStorage(BrowsingPrefs.splitViewOutlineKey) private var showFocusOutline = true
    @State private var dragRatio: CGFloat?

    static var dividerThickness: CGFloat { 12 }

    var body: some View {
        GeometryReader { geometry in
            let sideBySide = geometry.size.width > geometry.size.height
            let current = dragRatio ?? ratio
            if sideBySide {
                let usable = max(1, geometry.size.width - Self.dividerThickness)
                let primaryWidth = (usable * current).rounded()
                HStack(spacing: 0) {
                    paneView(primary, .primary, top: topInset, bottom: bottomInset)
                        .frame(width: primaryWidth)
                    divider(sideBySide: true, usable: usable, leading: 0)
                    paneView(secondary, .secondary, top: topInset, bottom: bottomInset)
                        .frame(maxWidth: .infinity)
                }
            } else {
                // The ratio splits the page area between the chrome, so 50/50 shows two equally tall pages.
                let usable = max(1, geometry.size.height - topInset - bottomInset - Self.dividerThickness)
                let primaryHeight = (topInset + usable * current).rounded()
                VStack(spacing: 0) {
                    paneView(primary, .primary, top: topInset, bottom: 0)
                        .frame(height: primaryHeight)
                    divider(sideBySide: false, usable: usable, leading: topInset)
                    paneView(secondary, .secondary, top: 0, bottom: bottomInset)
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
    }

    private func paneView(_ tab: BrowserTab, _ which: BrowserTabManager.SplitPane,
                          top: CGFloat, bottom: CGFloat) -> some View {
        pane(tab, which, top, bottom)
            .clipped()
            .overlay {
                if showFocusOutline, focusedPane == which {
                    Rectangle()
                        .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 2)
                        .padding(.top, top)
                        .padding(.bottom, bottom)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(focusedPane == which ? "\(paneName(which)), focused" : paneName(which))
    }

    private func paneName(_ which: BrowserTabManager.SplitPane) -> String {
        which == .primary ? "First pane" : "Second pane"
    }

    /// The bar between the panes: drag anywhere on it to resize, tap the handle for quick actions.
    private func divider(sideBySide: Bool, usable: CGFloat, leading: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color(.secondarySystemBackground))
            Menu {
                Button(action: onSwap) {
                    Label(sideBySide ? "Swap Left and Right" : "Swap Top and Bottom",
                          systemImage: sideBySide ? "arrow.left.arrow.right" : "arrow.up.arrow.down")
                }
                Button(action: onReset) {
                    Label("Reset 50/50", systemImage: "equal.square")
                }
                .disabled(abs(ratio - 0.5) < 0.001)
                Divider()
                Button(action: onClose) {
                    Label("Close Split View", systemImage: "xmark.rectangle")
                }
            } label: {
                Capsule()
                    .fill(Color.secondary.opacity(0.55))
                    .frame(width: sideBySide ? 5 : 40, height: sideBySide ? 40 : 5)
                    .frame(width: sideBySide ? Self.dividerThickness : 64,
                           height: sideBySide ? 64 : Self.dividerThickness)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Split View Options")
        }
        .frame(width: sideBySide ? Self.dividerThickness : nil, height: sideBySide ? nil : Self.dividerThickness)
        // A wider invisible grip than the visible bar, so the divider is easy to catch.
        .contentShape(Rectangle().inset(by: -8))
        .simultaneousGesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.coordinateSpace))
                .onChanged { value in
                    let position = sideBySide ? value.location.x : value.location.y
                    let proposed = (position - leading - Self.dividerThickness / 2) / usable
                    let clamped = BrowserTabManager.clampSplitRatio(proposed)
                    if abs(clamped - (dragRatio ?? ratio)) > 0.002 { dragRatio = clamped }
                }
                .onEnded { _ in
                    if let dragRatio { onRatioChange(dragRatio) }
                    dragRatio = nil
                }
        )
        .zIndex(1)
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onRatioChange(BrowserTabManager.clampSplitRatio(ratio + 0.05))
            case .decrement: onRatioChange(BrowserTabManager.clampSplitRatio(ratio - 0.05))
            @unknown default: break
            }
        }
    }

    static var coordinateSpace: String { "SplitDuoView" }
}
