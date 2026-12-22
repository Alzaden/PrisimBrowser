import ImageIO
import SwiftUI
import UIKit

/// Built-in and custom themes for the Spark AI drawer: quiet, low-saturation glass tints in the spirit of iOS
/// (Slate, Frost, Deep Ocean, Sage, Warm Sand) plus Advanced. The raw values are the original preset names
/// (`midnight`, `winter`, `iridescent`, `forest`, `sunset`, `custom`) so a saved choice carries over.
enum MayoThemePreset: String, CaseIterable, Identifiable {
    case midnight    // Slate (Default)
    case winter      // Frost
    case iridescent  // Deep Ocean
    case forest      // Sage
    case sunset      // Warm Sand
    case custom      // Advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .midnight: return String(localized: "Slate (Default)")
        case .winter: return String(localized: "Frost")
        case .iridescent: return String(localized: "Deep Ocean")
        case .forest: return String(localized: "Sage")
        case .sunset: return String(localized: "Warm Sand")
        case .custom: return String(localized: "Advanced")
        }
    }

    var systemImage: String {
        switch self {
        case .midnight: return "circle.lefthalf.filled"
        case .winter: return "cloud.fill"
        case .iridescent: return "water.waves"
        case .forest: return "leaf.fill"
        case .sunset: return "sun.dust.fill"
        case .custom: return "slider.horizontal.3"
        }
    }

    /// Preview swatch color shown in Settings -> Customization.
    var swatchColor: Color {
        palette.accent
    }

    /// Muted accent / base colors for the preset (unused for `.custom`, which reads the user's colors).
    var palette: (accent: Color, deep: Color, darkBase: Color, lightBase: Color) {
        switch self {
        case .midnight:
            return (Color(red: 0.47, green: 0.55, blue: 0.66), Color(red: 0.33, green: 0.39, blue: 0.48),
                    Color(red: 0.11, green: 0.12, blue: 0.14), Color(red: 0.95, green: 0.95, blue: 0.96))
        case .winter:
            return (Color(red: 0.52, green: 0.66, blue: 0.78), Color(red: 0.40, green: 0.52, blue: 0.64),
                    Color(red: 0.10, green: 0.13, blue: 0.16), Color(red: 0.94, green: 0.96, blue: 0.98))
        case .iridescent:
            return (Color(red: 0.30, green: 0.55, blue: 0.64), Color(red: 0.18, green: 0.36, blue: 0.48),
                    Color(red: 0.05, green: 0.10, blue: 0.14), Color(red: 0.91, green: 0.95, blue: 0.96))
        case .forest:
            return (Color(red: 0.48, green: 0.60, blue: 0.50), Color(red: 0.34, green: 0.45, blue: 0.37),
                    Color(red: 0.09, green: 0.12, blue: 0.10), Color(red: 0.94, green: 0.96, blue: 0.93))
        case .sunset:
            return (Color(red: 0.70, green: 0.58, blue: 0.45), Color(red: 0.54, green: 0.43, blue: 0.33),
                    Color(red: 0.14, green: 0.12, blue: 0.10), Color(red: 0.97, green: 0.95, blue: 0.91))
        case .custom:
            return (Color(red: 0.42, green: 0.42, blue: 0.98), Color(red: 0.30, green: 0.30, blue: 0.80),
                    Color(red: 0.10, green: 0.12, blue: 0.18), Color(red: 0.95, green: 0.95, blue: 0.97))
        }
    }
}

/// AppStorage keys for Spark drawer theming. The `mayo_` key names are kept so saved themes carry over.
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

    static let defaultBgHex = "#1C1F24"
    static let defaultBgOpacity = 0.78
    static let defaultTextHex = "#FFFFFF"
    static let defaultAccentHex = "#7A8CA6"
    static let defaultBubbleHex = "#3A4250"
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
    /// Strength of the soft blurred glow behind the rim hairline (presets keep it faint for clean glass contrast).
    var rimGlow: Double = 1

    var rimGradient: AngularGradient {
        AngularGradient(colors: rimColors, center: .center)
    }

    /// A built-in preset: a neutral glass panel with a faint wash of the preset's muted accent, a hairline rim
    /// (light edge + a touch of accent) and system text colors, adapting to Light and Dark mode.
    private static func natural(_ preset: MayoThemePreset, colorScheme: ColorScheme) -> MayoThemeResolved {
        let palette = preset.palette
        let dark = colorScheme == .dark
        let edge = Color.white.opacity(dark ? 0.22 : 0.85)
        let rim = [edge, palette.accent.opacity(dark ? 0.45 : 0.35), Color.white.opacity(dark ? 0.10 : 0.55),
                   palette.accent.opacity(dark ? 0.30 : 0.25), edge]
        return MayoThemeResolved(
            preset: preset,
            tint: palette.accent,
            badgeGradient: LinearGradient(colors: [palette.accent, palette.deep],
                                          startPoint: .topLeading, endPoint: .bottomTrailing),
            rimColors: rim,
            tintWashColors: [palette.accent.opacity(dark ? 0.12 : 0.08), palette.accent.opacity(dark ? 0.04 : 0.03), .clear],
            panelBaseColor: dark ? palette.darkBase : palette.lightBase,
            panelBaseOpacity: dark ? 0.56 : 0.58,
            textColor: .primary,
            secondaryTextColor: .secondary,
            userBubbleColor: palette.accent.opacity(dark ? 0.22 : 0.13),
            showSnowflakes: false,
            usesCustomColors: false,
            backgroundImage: nil,
            imageDimming: 0,
            rimGlow: 0.25
        )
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
        backgroundImage: UIImage?
    ) -> MayoThemeResolved {
        let preset = MayoThemePreset(rawValue: presetRaw) ?? MayoThemeKeys.defaultPreset

        switch preset {
        case .midnight, .winter, .iridescent, .forest, .sunset:
            return natural(preset, colorScheme: colorScheme)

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
                // Loaded off the main actor by the drawer's task, never while resolving view tokens.
                backgroundImage: backgroundImage,
                imageDimming: imageDimming
            )
        }
    }
}

/// Disk persistence for an optional custom Spark drawer background image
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

    /// Whether a background image is saved (no read or decode).
    static var hasStoredImage: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: fileURL.path) || fm.fileExists(atPath: legacyFileURL.path)
    }

    /// File access, thumbnail decoding and JPEG encoding run in action order on one worker queue.
    private static let ioQueue = DispatchQueue(label: "com.alzaden.prisim.drawer-background", qos: .userInitiated)
    @MainActor private static var generation = 0
    private static let maxPixelSize = 1600

    private static func load() -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options)
                ?? CGImageSourceCreateWithURL(legacyFileURL as CFURL, options) else { return nil }
        return thumbnail(from: source)
    }

    /// Decode only the pixels we display, including legacy files saved at the screen's 2x/3x scale.
    /// ImageIO applies EXIF orientation before returning a scale-1, bounded bitmap.
    private static func thumbnail(from source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Evictable decoded cache; the saved version also caches a missing file without repeated reads.
    private static let cache: NSCache<NSNumber, UIImage> = {
        let cache = NSCache<NSNumber, UIImage>()
        cache.countLimit = 1
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()
    // Accessed only on ioQueue.
    private static var missingVersion: Int?

    static func cachedImage(version: Int) async -> UIImage? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let key = NSNumber(value: version)
                if let image = cache.object(forKey: key) {
                    continuation.resume(returning: image)
                    return
                }
                guard missingVersion != version else {
                    continuation.resume(returning: nil)
                    return
                }
                let image = autoreleasepool { load() }
                if let image, let cg = image.cgImage {
                    cache.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
                } else {
                    missingVersion = version
                }
                continuation.resume(returning: image)
            }
        }
    }

    @MainActor
    static func save(imageData: Data) async -> Bool {
        generation &+= 1
        let request = generation
        let saved = await withCheckedContinuation { continuation in
            ioQueue.async {
                let success = autoreleasepool { () -> Bool in
                    guard let source = CGImageSourceCreateWithData(imageData as CFData,
                              [kCGImageSourceShouldCache: false] as CFDictionary),
                          let resized = thumbnail(from: source),
                          let jpeg = resized.jpegData(compressionQuality: 0.85) else { return false }
                    do {
                        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try jpeg.write(to: fileURL, options: [.atomic])
                        cache.removeAllObjects()
                        missingVersion = nil
                        return true
                    } catch {
                        return false
                    }
                }
                continuation.resume(returning: success)
            }
        }
        // A newer pick or Remove must also win over a late UI completion.
        return saved && request == generation
    }

    @MainActor
    static func remove() {
        generation &+= 1
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: legacyFileURL)
            cache.removeAllObjects()
            missingVersion = nil
        }
    }
}

/// Gentle animated snowflakes overlay for the Winter Snowflakes theme (or Advanced + Snowflakes).
/// Runs at ~20fps and freezes (still drawn, not animating) under Low Power Mode, Reduce Motion, while the app
/// isn't active, or when the caller asks (e.g. while the prompt field is focused and the keyboard animates).
struct MayoSnowflakeOverlay: View {
    /// Extra pause condition from the host view (the Spark prompt field being focused).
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
        // Posted on a background queue; the @State write must happen on main.
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                    .receive(on: DispatchQueue.main)) { _ in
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
        // Extended-range (Display P3) colors report components outside 0…1; clamp so the hex stays 6 digits.
        func byte(_ c: CGFloat) -> Int { Int(round(min(max(c, 0), 1) * 255)) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }
}
