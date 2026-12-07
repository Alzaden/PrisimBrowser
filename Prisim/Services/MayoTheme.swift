import SwiftUI
import UIKit

/// Built-in and custom themes for the Sparkle AI drawer.
enum MayoThemePreset: String, CaseIterable, Identifiable {
    case iridescent
    case winter
    case midnight
    case forest
    case sunset
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iridescent: return "Iridescent"
        case .winter: return "Winter Snowflakes"
        case .midnight: return "Midnight (Default)"
        case .forest: return "Forest"
        case .sunset: return "Sunset"
        case .custom: return "Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .iridescent: return "sparkles"
        case .winter: return "snowflake"
        case .midnight: return "moon.stars.fill"
        case .forest: return "leaf.fill"
        case .sunset: return "sun.horizon.fill"
        case .custom: return "slider.horizontal.3"
        }
    }

    /// Preview swatch color shown in Settings -> Customization.
    var swatchColor: Color {
        switch self {
        case .iridescent: return Color(red: 0.42, green: 0.42, blue: 0.98)
        case .winter: return Color(red: 0.45, green: 0.78, blue: 1.00)
        case .midnight: return Color(red: 0.16, green: 0.22, blue: 0.45)
        case .forest: return Color(red: 0.14, green: 0.62, blue: 0.45)
        case .sunset: return Color(red: 0.98, green: 0.48, blue: 0.36)
        case .custom: return Color(red: 0.55, green: 0.45, blue: 0.92)
        }
    }
}

/// AppStorage keys for Sparkle drawer theming. The `mayo_` key names are kept so saved themes carry over.
enum MayoThemeKeys {
    static let preset = "mayo_themePreset"
    static let bgHex = "mayo_customBgHex"
    static let bgOpacity = "mayo_customBgOpacity"
    static let textHex = "mayo_customTextHex"
    static let accentHex = "mayo_customAccentHex"
    static let bubbleHex = "mayo_customBubbleHex"
    static let snowflakes = "mayo_customSnowflakes"
    static let imageDimming = "mayo_customImageDimming"
    static let imageVersion = "mayo_customImageVersion"

    /// Drawer theme for a fresh install.
    static let defaultPreset = MayoThemePreset.midnight

    static let defaultBgHex = "#1A1E2E"
    static let defaultBgOpacity = 0.78
    static let defaultTextHex = "#FFFFFF"
    static let defaultAccentHex = "#6B6BFA"
    static let defaultBubbleHex = "#3A4266"
    static let defaultImageDimming = 0.38
}

/// Resolved visual tokens consumed by `AgentDrawerView`.
struct MayoThemeResolved {
    let preset: MayoThemePreset
    let tint: Color
    let badgeGradient: LinearGradient
    let rimColors: [Color]
    let tintWashColors: [Color]
    let panelBaseColor: Color
    let panelBaseOpacity: Double
    let textColor: Color
    let secondaryTextColor: Color
    let userBubbleColor: Color
    let showSnowflakes: Bool
    let usesCustomColors: Bool
    let backgroundImage: UIImage?
    let imageDimming: Double

    var rimGradient: AngularGradient {
        AngularGradient(colors: rimColors, center: .center)
    }

    static func resolve(
        presetRaw: String,
        colorScheme: ColorScheme,
        bgHex: String,
        bgOpacity: Double,
        textHex: String,
        accentHex: String,
        bubbleHex: String,
        customSnowflakes: Bool,
        imageDimming: Double,
        imageVersion: Int
    ) -> MayoThemeResolved {
        let preset = MayoThemePreset(rawValue: presetRaw) ?? MayoThemeKeys.defaultPreset
        _ = imageVersion // Ensures SwiftUI invalidates when the saved image changes.

        switch preset {
        case .iridescent:
            let rim = MayoStyle.siriColors
            return MayoThemeResolved(
                preset: preset,
                tint: MayoStyle.tint,
                badgeGradient: MayoStyle.gradient,
                rimColors: rim,
                tintWashColors: [rim[3].opacity(0.10), rim[1].opacity(0.06), .clear],
                panelBaseColor: colorScheme == .dark ? .black : .white,
                panelBaseOpacity: colorScheme == .dark ? 0.22 : 0.42,
                textColor: .primary,
                secondaryTextColor: .secondary,
                userBubbleColor: Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07),
                showSnowflakes: false,
                usesCustomColors: false,
                backgroundImage: nil,
                imageDimming: 0
            )

        case .winter:
            let ice = Color(red: 0.36, green: 0.74, blue: 1.00)
            let frost = Color(red: 0.76, green: 0.92, blue: 1.00)
            let deepIce = Color(red: 0.22, green: 0.50, blue: 0.94)
            let rim = [frost, ice, deepIce, Color.white.opacity(0.9), ice, frost]
            return MayoThemeResolved(
                preset: preset,
                tint: ice,
                badgeGradient: LinearGradient(colors: [ice, deepIce], startPoint: .topLeading, endPoint: .bottomTrailing),
                rimColors: rim,
                tintWashColors: [
                    Color(red: 0.42, green: 0.78, blue: 1.00).opacity(colorScheme == .dark ? 0.22 : 0.18),
                    Color(red: 0.78, green: 0.93, blue: 1.00).opacity(colorScheme == .dark ? 0.12 : 0.20),
                    .clear
                ],
                panelBaseColor: colorScheme == .dark ? Color(red: 0.06, green: 0.11, blue: 0.20) : Color(red: 0.92, green: 0.97, blue: 1.00),
                panelBaseOpacity: colorScheme == .dark ? 0.48 : 0.56,
                textColor: .primary,
                secondaryTextColor: .secondary,
                userBubbleColor: ice.opacity(colorScheme == .dark ? 0.22 : 0.14),
                showSnowflakes: true,
                usesCustomColors: false,
                backgroundImage: nil,
                imageDimming: 0
            )

        case .midnight:
            let accent = Color(red: 0.46, green: 0.68, blue: 1.00)
            let indigo = Color(red: 0.32, green: 0.36, blue: 0.88)
            let rim = [accent, indigo, Color(red: 0.58, green: 0.48, blue: 1.00), accent]
            return MayoThemeResolved(
                preset: preset,
                tint: accent,
                badgeGradient: LinearGradient(colors: [indigo, accent], startPoint: .topLeading, endPoint: .bottomTrailing),
                rimColors: rim,
                tintWashColors: [indigo.opacity(0.24), accent.opacity(0.10), .clear],
                panelBaseColor: Color(red: 0.07, green: 0.09, blue: 0.16),
                panelBaseOpacity: 0.78,
                textColor: .white,
                secondaryTextColor: Color.white.opacity(0.72),
                userBubbleColor: Color.white.opacity(0.14),
                showSnowflakes: false,
                usesCustomColors: true,
                backgroundImage: nil,
                imageDimming: 0
            )

        case .forest:
            let mint = Color(red: 0.22, green: 0.76, blue: 0.55)
            let pine = Color(red: 0.10, green: 0.52, blue: 0.42)
            let rim = [mint, pine, Color(red: 0.42, green: 0.88, blue: 0.68), mint]
            return MayoThemeResolved(
                preset: preset,
                tint: mint,
                badgeGradient: LinearGradient(colors: [mint, pine], startPoint: .topLeading, endPoint: .bottomTrailing),
                rimColors: rim,
                tintWashColors: [mint.opacity(0.14), pine.opacity(0.08), .clear],
                panelBaseColor: colorScheme == .dark ? Color(red: 0.05, green: 0.14, blue: 0.11) : Color(red: 0.92, green: 0.98, blue: 0.95),
                panelBaseOpacity: colorScheme == .dark ? 0.48 : 0.55,
                textColor: .primary,
                secondaryTextColor: .secondary,
                userBubbleColor: mint.opacity(colorScheme == .dark ? 0.22 : 0.14),
                showSnowflakes: false,
                usesCustomColors: false,
                backgroundImage: nil,
                imageDimming: 0
            )

        case .sunset:
            let coral = Color(red: 1.00, green: 0.46, blue: 0.38)
            let amber = Color(red: 1.00, green: 0.70, blue: 0.28)
            let rose = Color(red: 0.92, green: 0.34, blue: 0.62)
            let rim = [amber, coral, rose, amber]
            return MayoThemeResolved(
                preset: preset,
                tint: coral,
                badgeGradient: LinearGradient(colors: [amber, rose], startPoint: .topLeading, endPoint: .bottomTrailing),
                rimColors: rim,
                tintWashColors: [amber.opacity(0.14), rose.opacity(0.08), .clear],
                panelBaseColor: colorScheme == .dark ? Color(red: 0.16, green: 0.08, blue: 0.11) : Color(red: 1.00, green: 0.95, blue: 0.92),
                panelBaseOpacity: colorScheme == .dark ? 0.45 : 0.52,
                textColor: .primary,
                secondaryTextColor: .secondary,
                userBubbleColor: coral.opacity(colorScheme == .dark ? 0.22 : 0.13),
                showSnowflakes: false,
                usesCustomColors: false,
                backgroundImage: nil,
                imageDimming: 0
            )

        case .custom:
            let bg = Color(hex: bgHex) ?? Color(red: 0.10, green: 0.12, blue: 0.18)
            let text = Color(hex: textHex) ?? .white
            let accent = Color(hex: accentHex) ?? MayoStyle.tint
            let bubble = Color(hex: bubbleHex) ?? accent.opacity(0.25)
            let rim = [accent, accent.opacity(0.65), .white.opacity(0.75), accent]
            return MayoThemeResolved(
                preset: preset,
                tint: accent,
                badgeGradient: LinearGradient(colors: [accent, accent.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing),
                rimColors: rim,
                tintWashColors: [accent.opacity(0.14), .clear],
                panelBaseColor: bg,
                panelBaseOpacity: bgOpacity,
                textColor: text,
                secondaryTextColor: text.opacity(0.72),
                userBubbleColor: bubble.opacity(0.78),
                showSnowflakes: customSnowflakes,
                usesCustomColors: true,
                // Decoded once per saved image (keyed by `imageVersion`), not on every drawer re-render.
                backgroundImage: MayoDrawerBackgroundImageStore.cachedImage(version: imageVersion),
                imageDimming: imageDimming
            )
        }
    }
}

/// Disk persistence for an optional custom Sparkle drawer background image
/// (`Application Support/Sparkle/drawer_bg.jpg`; an image saved under the old Mayo folder is still used).
enum MayoDrawerBackgroundImageStore {
    static var fileURL: URL {
        imageURL(folder: "Sparkle")
    }

    /// Image saved while the assistant was named Mayo.
    private static var legacyFileURL: URL {
        imageURL(folder: "Mayo")
    }

    private static func imageURL(folder: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("drawer_bg.jpg")
    }

    static func load() -> UIImage? {
        guard let data = (try? Data(contentsOf: fileURL)) ?? (try? Data(contentsOf: legacyFileURL)) else { return nil }
        // Force-decode now so drawing the image later doesn't decode the JPEG on the render path.
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    /// Decoded image cache keyed by `imageVersion` (bumped by Settings whenever the image is saved or removed).
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var version: Int?
        private var image: UIImage?

        func image(for version: Int, loader: () -> UIImage?) -> UIImage? {
            lock.lock()
            defer { lock.unlock() }
            if self.version == version { return image }
            image = loader()
            self.version = version
            return image
        }

        func invalidate() {
            lock.lock()
            version = nil
            image = nil
            lock.unlock()
        }
    }

    private static let cache = Cache()

    /// The saved image, decoded from disk only when `version` changes.
    static func cachedImage(version: Int) -> UIImage? {
        cache.image(for: version) { load() }
    }

    static func save(imageData: Data) -> Bool {
        guard let original = UIImage(data: imageData) else { return false }
        let resized = downscale(original, maxDimension: 1600)
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try jpeg.write(to: fileURL, options: [.atomic])
            cache.invalidate()
            return true
        } catch {
            return false
        }
    }

    static func remove() {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: legacyFileURL)
        cache.invalidate()
    }

    private static func downscale(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// Gentle animated snowflakes overlay for the Winter Snowflakes theme (or Advanced + Snowflakes).
/// Runs at ~20fps and freezes (still drawn, not animating) under Low Power Mode, Reduce Motion, while the app
/// isn't active, or when the caller asks (e.g. while the prompt field is focused and the keyboard animates).
struct MayoSnowflakeOverlay: View {
    /// Extra pause condition from the host view (the Sparkle prompt field being focused).
    var isPaused: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var animationPaused: Bool {
        isPaused || reduceMotion || isLowPowerMode || scenePhase != .active
    }

    private struct Flake {
        let xFraction: Double
        let speed: Double
        let radius: Double
        let driftAmp: Double
        let driftFreq: Double
        let phase: Double
        let opacity: Double
    }

    private static let flakes: [Flake] = (0..<28).map { i in
        // Deterministic pseudo-random layout so snowflakes never jump across redraws.
        let s1 = sin(Double(i) * 12.9898) * 43758.5453
        let r1 = s1 - floor(s1)
        let s2 = sin(Double(i) * 78.233 + 1.7) * 29431.123
        let r2 = s2 - floor(s2)
        let s3 = sin(Double(i) * 39.425 + 4.1) * 17329.871
        let r3 = s3 - floor(s3)
        return Flake(
            xFraction: r1,
            speed: 0.045 + r2 * 0.055,
            radius: 1.6 + r3 * 2.6,
            driftAmp: 6 + r1 * 12,
            driftFreq: 0.8 + r2 * 1.1,
            phase: r3 * 10.0,
            opacity: 0.35 + r2 * 0.45
        )
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: animationPaused)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                guard size.width > 0, size.height > 0 else { return }
                for flake in Self.flakes {
                    let progress = (t * flake.speed + flake.phase).truncatingRemainder(dividingBy: 1.0)
                    let y = progress * (size.height + 24) - 12
                    let x = flake.xFraction * size.width + sin(t * flake.driftFreq + flake.phase) * flake.driftAmp
                    let rect = CGRect(
                        x: x - flake.radius,
                        y: y - flake.radius,
                        width: flake.radius * 2,
                        height: flake.radius * 2
                    )
                    ctx.fill(Path(ellipseIn: rect), with: .color(.white.opacity(flake.opacity)))
                }
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}

extension Color {
    init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }

    func toHex() -> String {
        let uiColor = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#FFFFFF" }
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
}
