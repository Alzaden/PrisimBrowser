import SwiftUI

/// Split View (Duo): two tabs on screen at once. Top / bottom in portrait (the iPhone layout), left / right once the
/// area is wider than tall (landscape, iPad). A draggable divider sets the share of each pane; tapping its handle
/// offers Swap Panes, Reset 50/50 and Close Split View. The focused pane (the one the address bar and toolbar
/// control) gets a soft accent ring; the handle is a Liquid Glass pill.
///
/// While the divider is dragged the ratio lives in this view's own state, so only this view re-renders; the final
/// value is written back to `BrowserTabManager` once, when the finger lifts.
struct SplitDuoView<Pane: View>: View {
    let primary: BrowserTab
    let secondary: BrowserTab
    let focusedPane: BrowserTabManager.SplitPane
    let ratio: CGFloat
    /// Chrome drawn over the page area (status bar / top address bar, bottom Safari bar, Duo side column).
    let topInset: CGFloat
    var leadingInset: CGFloat = 0
    let bottomInset: CGFloat
    var trailingInset: CGFloat = 0
    /// Builds one pane's page (web view, error panel, start page) for the insets that pane should honour.
    let pane: (BrowserTab, BrowserTabManager.SplitPane, _ top: CGFloat, _ leading: CGFloat, _ bottom: CGFloat, _ trailing: CGFloat) -> Pane
    let onFocus: (BrowserTabManager.SplitPane) -> Void
    let onRatioChange: (CGFloat) -> Void
    let onSwap: () -> Void
    let onReset: () -> Void
    let onClose: () -> Void

    @AppStorage(BrowsingPrefs.splitViewOutlineKey) private var showFocusOutline = true
    /// `@GestureState` (not `@State`): a drag the system cancels (incoming call, Control Center, Menu taking over)
    /// never reaches `onEnded`, and a stuck `@State` value would override `ratio` (Swap / Reset) until the next drag.
    @GestureState private var dragRatio: CGFloat?

    static var dividerThickness: CGFloat { 12 }

    var body: some View {
        GeometryReader { geometry in
            let sideBySide = geometry.size.width > geometry.size.height
            let current = dragRatio ?? ratio
            if sideBySide {
                let usable = max(1, geometry.size.width - leadingInset - trailingInset - Self.dividerThickness)
                let primaryWidth = (leadingInset + usable * current).rounded()
                HStack(spacing: 0) {
                    paneView(primary, .primary, top: topInset, leading: leadingInset, bottom: bottomInset, trailing: 0)
                        .frame(width: primaryWidth)
                    divider(sideBySide: true, usable: usable, leading: leadingInset)
                    paneView(secondary, .secondary, top: topInset, leading: 0, bottom: bottomInset, trailing: trailingInset)
                        .frame(maxWidth: .infinity)
                }
            } else {
                // The ratio splits the page area between the chrome, so 50/50 shows two equally tall pages.
                let usable = max(1, geometry.size.height - topInset - bottomInset - Self.dividerThickness)
                let primaryHeight = (topInset + usable * current).rounded()
                VStack(spacing: 0) {
                    paneView(primary, .primary, top: topInset, leading: leadingInset, bottom: 0, trailing: trailingInset)
                        .frame(height: primaryHeight)
                    divider(sideBySide: false, usable: usable, leading: topInset)
                    paneView(secondary, .secondary, top: 0, leading: leadingInset, bottom: bottomInset, trailing: trailingInset)
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
    }

    private func paneView(_ tab: BrowserTab, _ which: BrowserTabManager.SplitPane,
                          top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat) -> some View {
        pane(tab, which, top, leading, bottom, trailing)
            // Rectangular clip only (plain `masksToBounds`): a rounded clip over a live web view would make it a
            // masked layer and cost an offscreen pass on every scrolled frame.
            .clipped()
            .overlay {
                if showFocusOutline, focusedPane == which {
                    focusRing(top: top, leading: leading, bottom: bottom, trailing: trailing)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(focusedPane == which ? "\(paneName(which)), focused" : paneName(which))
    }

    /// The focused pane's outline: a continuous-corner accent ring with a hairline inner highlight, the same soft
    /// corners as the glass chrome. Two plain strokes, no blur or shadow, so it never adds an offscreen pass.
    private func focusRing(top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.focusCornerRadius, style: .continuous)
        return ZStack {
            shape.strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 2)
            shape.inset(by: 2).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
        .padding(.top, top + 1.5)
        .padding(.bottom, bottom + 1.5)
        .padding(.leading, leading + 1.5)
        .padding(.trailing, trailing + 1.5)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    static var focusCornerRadius: CGFloat { 14 }

    private func paneName(_ which: BrowserTabManager.SplitPane) -> String {
        which == .primary ? "First pane" : "Second pane"
    }

    /// The bar between the panes: drag anywhere on it to resize, tap the handle for quick actions.
    private func divider(sideBySide: Bool, usable: CGFloat, leading: CGFloat) -> some View {
        // The bar keeps its own thickness; the glass pill is an overlay so its larger touch frame overhangs the panes
        // without growing the bar itself.
        Rectangle()
            .fill(Color(.systemBackground))
            .frame(width: sideBySide ? Self.dividerThickness : nil, height: sideBySide ? nil : Self.dividerThickness)
            .overlay {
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
                    handlePill(sideBySide: sideBySide)
                }
                .accessibilityLabel("Split View Options")
            }
        // A wider invisible grip than the visible bar, so the divider is easy to catch.
        .contentShape(Rectangle().inset(by: -8))
        .simultaneousGesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.coordinateSpace))
                .updating($dragRatio) { value, state, _ in
                    let clamped = proposedRatio(for: value, sideBySide: sideBySide, usable: usable, leading: leading)
                    if abs(clamped - (state ?? ratio)) > 0.002 { state = clamped }
                }
                .onEnded { value in
                    let final = proposedRatio(for: value, sideBySide: sideBySide, usable: usable, leading: leading)
                    if abs(final - ratio) > 0.0005 { onRatioChange(final) }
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

    private func proposedRatio(for value: DragGesture.Value, sideBySide: Bool, usable: CGFloat, leading: CGFloat) -> CGFloat {
        let position = sideBySide ? value.location.x : value.location.y
        return BrowserTabManager.clampSplitRatio((position - leading - Self.dividerThickness / 2) / usable)
    }

    /// The grab handle: a small Liquid Glass pill (frosted glass on iOS 15–25 or with Liquid Glass off) that sits
    /// on the divider and overhangs it a little onto both panes, with a grabber line inside. One small glass
    /// shape, so it stays cheap while the panes scroll underneath.
    private func handlePill(sideBySide: Bool) -> some View {
        let long: CGFloat = 46, short: CGFloat = 18
        return Capsule()
            .fill(Color.primary.opacity(0.45))
            .frame(width: sideBySide ? 4 : 24, height: sideBySide ? 24 : 4)
            .frame(width: sideBySide ? short : long, height: sideBySide ? long : short)
            .liquidGlass(.capsule)
            // Generous touch target around the pill.
            .frame(width: sideBySide ? 36 : 72, height: sideBySide ? 72 : 36)
            .contentShape(Rectangle())
    }

    static var coordinateSpace: String { "SplitDuoView" }
}
