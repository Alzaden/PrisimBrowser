import ImageIO
import Combine
import SwiftUI
import UIKit

// MARK: - Liquid Glass (iOS 26) with a customizable frosted fallback (iOS 15–25, or Liquid Glass turned off)

/// Glass settings (Settings → Customization → Glass / Frosted Glass). Read live through `@AppStorage`, so the
/// chrome updates as soon as a value changes.
enum GlassSettings {
    /// iOS 26+: native Liquid Glass when on; the frosted fallback when off. Ignored before iOS 26.
    static let liquidGlassEnabledKey = "ag_liquidGlassEnabled"
    static let liquidGlassEnabledDefault = true

    /// `FrostedBlurStyle` raw value.
    static let frostedBlurKey = "ag_frostedGlassBlur"
    static let frostedBlurDefault = FrostedBlurStyle.ultraThin.rawValue
    /// 0…0.6: how much tint color is washed over the material.
    static let frostedTintOpacityKey = "ag_frostedGlassTintOpacity"
    static let frostedTintOpacityDefault = 0.0
    /// "#RRGGBB", or empty for automatic (the system background color: lighter glass in Light mode, darker in Dark).
    static let frostedTintHexKey = "ag_frostedGlassTintHex"
    static let frostedTintHexDefault = ""
    /// 0…2: multiplier on the rim highlight (1 = the original look, 0 = no rim).
    static let frostedRimKey = "ag_frostedGlassRim"
    static let frostedRimDefault = 1.0

    /// True when this OS has native Liquid Glass.
    static var supportsLiquidGlass: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    static var registeredDefaults: [String: Any] {
        [
            liquidGlassEnabledKey: liquidGlassEnabledDefault,
            frostedBlurKey: frostedBlurDefault,
            frostedTintOpacityKey: frostedTintOpacityDefault,
            frostedTintHexKey: frostedTintHexDefault,
            frostedRimKey: frostedRimDefault,
        ]
    }

    /// Settings → Frosted Glass → Reset.
    static func resetFrosted() {
        let defaults = UserDefaults.standard
        [frostedBlurKey, frostedTintOpacityKey, frostedTintHexKey, frostedRimKey].forEach(defaults.removeObject(forKey:))
    }
}

/// Blur strength of the frosted glass.
enum FrostedBlurStyle: String, CaseIterable, Identifiable {
    case ultraThin, thin, regular, thick

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ultraThin: return String(localized: "Ultra Thin")
        case .thin: return String(localized: "Thin")
        case .regular: return String(localized: "Regular")
        case .thick: return String(localized: "Thick")
        }
    }

    var material: Material {
        switch self {
        case .ultraThin: return .ultraThinMaterial
        case .thin: return .thinMaterial
        case .regular: return .regularMaterial
        case .thick: return .thickMaterial
        }
    }
}

/// Shapes the Safari-style chrome uses for its glass.
enum GlassShape {
    case capsule
    case circle
    case rounded(CGFloat)
}

extension View {
    /// iOS 26 with Liquid Glass on: `.glassEffect(.regular[.tint][.interactive()], in: shape)`. Otherwise the
    /// frosted fallback in the same shape (material + optional tint wash + rim).
    func liquidGlass(_ shape: GlassShape, interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(LiquidGlassModifier(shape: shape, interactive: interactive, tint: tint))
    }

    /// `glassEffectID` for morphing between glass shapes inside one `GlassContainer`. No-op before iOS 26 and when
    /// Liquid Glass is turned off (there is no glass to morph).
    func liquidGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        modifier(LiquidGlassIDModifier(id: id, namespace: namespace))
    }
}

private struct LiquidGlassModifier: ViewModifier {
    let shape: GlassShape
    let interactive: Bool
    let tint: Color?
    @AppStorage(GlassSettings.liquidGlassEnabledKey) private var liquidGlassEnabled = GlassSettings.liquidGlassEnabledDefault

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if liquidGlassEnabled {
                nativeGlass(content)
            } else {
                frosted(content)
            }
        } else {
            frosted(content)
        }
    }

    @available(iOS 26.0, *)
    @ViewBuilder
    private func nativeGlass(_ content: Content) -> some View {
        let glass: Glass = {
            var g = Glass.regular
            if let tint { g = g.tint(tint) }
            return interactive ? g.interactive() : g
        }()
        switch shape {
        case .capsule: content.glassEffect(glass, in: Capsule())
        case .circle: content.glassEffect(glass, in: Circle())
        case .rounded(let r): content.glassEffect(glass, in: RoundedRectangle(cornerRadius: r, style: .continuous))
        }
    }

    @ViewBuilder
    private func frosted(_ content: Content) -> some View {
        switch shape {
        case .capsule: content.modifier(MaterialGlassFallback(shape: Capsule(), tint: tint))
        case .circle: content.modifier(MaterialGlassFallback(shape: Circle(), tint: tint))
        case .rounded(let r):
            content.modifier(MaterialGlassFallback(shape: RoundedRectangle(cornerRadius: r, style: .continuous), tint: tint))
        }
    }
}

private struct LiquidGlassIDModifier: ViewModifier {
    let id: String
    let namespace: Namespace.ID
    @AppStorage(GlassSettings.liquidGlassEnabledKey) private var liquidGlassEnabled = GlassSettings.liquidGlassEnabledDefault

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if liquidGlassEnabled {
                content.glassEffectID(id, in: namespace)
            } else {
                content
            }
        } else {
            content
        }
    }
}

/// Frosted stand-in for Liquid Glass: material (Blur Style), an optional tint wash and a light rim (no shadow).
/// `tint` (e.g. the private-mode bar) is drawn nearly opaque on top, as before, and replaces the wash.
private struct MaterialGlassFallback<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(GlassSettings.frostedBlurKey) private var blurRaw = GlassSettings.frostedBlurDefault
    @AppStorage(GlassSettings.frostedTintOpacityKey) private var tintOpacity = GlassSettings.frostedTintOpacityDefault
    @AppStorage(GlassSettings.frostedTintHexKey) private var tintHex = GlassSettings.frostedTintHexDefault
    @AppStorage(GlassSettings.frostedRimKey) private var rim = GlassSettings.frostedRimDefault

    private var material: Material {
        (FrostedBlurStyle(rawValue: blurRaw) ?? .ultraThin).material
    }

    private var washColor: Color {
        Color(hex: tintHex) ?? Color(.systemBackground)
    }

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        let rimScale = min(max(rim, 0), 2)
        content
            .background {
                ZStack {
                    shape.fill(material)
                    if let tint {
                        shape.fill(tint.opacity(0.92))
                    } else if tintOpacity > 0 {
                        shape.fill(washColor.opacity(min(tintOpacity, 0.6)))
                    } else {
                        // Default: a light see-through tint matching the native Liquid Glass (dark / white).
                        shape.fill(dark ? Color.black.opacity(0.18) : Color.white.opacity(0.22))
                    }
                }
                // No `.shadow` here: a blurred shadow behind a live material forces an extra offscreen render
                // pass for every glass button / pill on every frame while scrolling or swiping the tab bar.
                // The rim below gives the edge definition instead.
            }
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(min((dark ? 0.22 : 0.7) * rimScale, 1)),
                                 Color.white.opacity(min((dark ? 0.06 : 0.15) * rimScale, 1))],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: rimScale > 1 ? 0.6 + 0.4 * (rimScale - 1) : 0.6
                )
                .opacity(rimScale > 0 ? 1 : 0)
            )
            .contentShape(shape)
    }
}

/// Live sample for Settings → Frosted Glass: always the frosted style (whatever the Liquid Glass switch says),
/// over a colorful backdrop so the blur, tint and rim are visible.
struct FrostedGlassPreview: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [.pink, .orange, .yellow, .green, .blue, .purple],
                           startPoint: .leading, endPoint: .trailing)
            HStack(spacing: 14) {
                ForEach(0..<6, id: \.self) { i in
                    Image(systemName: ["star.fill", "heart.fill", "bolt.fill", "leaf.fill", "moon.fill", "flame.fill"][i])
                        .font(.title2)
                        .foregroundColor(.white)
                }
            }
            HStack(spacing: 10) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .modifier(MaterialGlassFallback(shape: Circle(), tint: nil))
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill").font(.caption)
                    Text(verbatim: "example.com").font(.subheadline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .modifier(MaterialGlassFallback(shape: Capsule(), tint: nil))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 14)
        }
        .frame(height: 76)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityHidden(true)
    }
}

extension View {
    /// iOS 26 draws a hard scroll-edge line under the status bar for scroll views that run edge-to-edge; the
    /// Start Page and Tab Overview don't want it (Safari shows none there).
    @ViewBuilder
    func hidesTopScrollEdgeEffect() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }
}

/// `GlassEffectContainer` on iOS 26 with Liquid Glass on (lets nearby glass blend and morph); a plain wrapper
/// otherwise, so frosted pieces never get merged into one glass layer.
struct GlassContainer<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content
    @AppStorage(GlassSettings.liquidGlassEnabledKey) private var liquidGlassEnabled = GlassSettings.liquidGlassEnabledDefault

    var body: some View {
        if #available(iOS 26.0, *) {
            if liquidGlassEnabled {
                GlassEffectContainer(spacing: spacing) { content() }
            } else {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Favicons

/// Small site icons for tab cards and Start Page favorites. Prefers the site's `apple-touch-icon` (an app-like
/// square tile), then `favicon.ico`. Fetched with an ephemeral session (no cookies), kept in memory, and cached
/// on disk only for regular (non-private) browsing.
@MainActor
final class FaviconStore: ObservableObject {
    static let shared = FaviconStore()

    @Published private(set) var icons: [String: UIImage] = [:]
    /// Insertion order of `icons`, oldest first (the memory cache is capped at `maxCachedIcons`).
    private var iconOrder: [String] = []
    private var inFlight = Set<String>()
    private var failed = Set<String>()
    private var memoryWarningObserver: NSObjectProtocol?
    /// Bumped by Clear Browsing Data / Forget This Site, so a load already in flight doesn't store its icon back.
    private var clearGeneration = 0

    /// ~130 KB per decoded 180px icon: 120 icons stay well under 16 MB. Evicted icons reload from the disk cache.
    private static let maxCachedIcons = 120


    private nonisolated static var diskDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Favicons", isDirectory: true)
    }

    private init() {
        // Memory warning: drop the decoded icons (they're on disk and reload as tiles reappear).
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.icons = [:]
                self?.iconOrder = []
            }
        }
    }

    private func store(_ image: UIImage, for key: String) {
        if icons[key] == nil { iconOrder.append(key) }
        icons[key] = image
        if iconOrder.count > Self.maxCachedIcons {
            let evicted = iconOrder.prefix(iconOrder.count - Self.maxCachedIcons)
            for old in evicted { icons.removeValue(forKey: old) }
            iconOrder.removeFirst(evicted.count)
        }
    }

    static func key(for urlString: String) -> String? {
        guard let host = URL(string: urlString)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func icon(for urlString: String) -> UIImage? {
        guard let key = Self.key(for: urlString) else { return nil }
        return icons[key]
    }

    /// Starts loading the icon for this page's site once; `persist` false keeps it out of the disk cache.
    func load(for urlString: String, persist: Bool = true) {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, let key = Self.key(for: urlString),
              icons[key] == nil, !inFlight.contains(key), !failed.contains(key) else { return }
        inFlight.insert(key)
        let fileURL = Self.diskDirectory?.appendingPathComponent(Self.fileName(for: key))
        let generation = clearGeneration
        Task { @MainActor in
            defer { inFlight.remove(key) }
            // Disk read, decode, downscale and PNG encode all run off the main thread (a Start Page or tab overview
            // full of tiles used to read and decode every cached icon synchronously on the main actor).
            if let fileURL, let cached = await Self.offMain({ Self.readCached(fileURL) }) {
                if generation == clearGeneration { store(cached, for: key) }
                return
            }
            let candidates = ["https://\(host)/apple-touch-icon.png", "https://\(host)/favicon.ico"]
            for candidate in candidates {
                // The shared ephemeral session: no cookies at all (an ephemeral session of its own still kept an
                // in-memory cookie jar) and no extra connection pool.
                guard let request = Self.iconRequest(candidate),
                      let data = try? await Self.downloadIcon(request),
                      let image = await Self.offMain({ Self.decoded(data) }) else { continue }
                // Browsing data was cleared while this icon loaded: it isn't stored (or written) again.
                guard generation == clearGeneration else { return }
                store(image, for: key)
                if persist, let fileURL {
                    Task.detached(priority: .utility) {
                        guard let png = image.pngData() else { return }
                        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                                 withIntermediateDirectories: true)
                        try? png.write(to: fileURL, options: .atomic)
                    }
                }
                return
            }
            guard generation == clearGeneration else { return }
            if failed.count >= 256 { failed.removeAll() }
            failed.insert(key)
        }
    }

    private nonisolated static func fileName(for key: String) -> String {
        key.replacingOccurrences(of: "/", with: "_") + ".png"
    }

    /// Clear Browsing Data (All Time): every icon in memory and on disk. Visible tiles show their monogram until
    /// they reappear and load again.
    func removeAll() {
        clearGeneration += 1
        icons = [:]
        iconOrder = []
        failed.removeAll()
        guard let dir = Self.diskDirectory else { return }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: dir) }
    }

    /// Clear Browsing Data for a time range: icons cached on disk since `cutoff`, plus in-memory icons that have no
    /// disk copy (Private / unsaved, so their age is unknown). Older cached icons are kept.
    func removeAll(since cutoff: Date) {
        clearGeneration += 1
        failed.removeAll()
        guard let dir = Self.diskDirectory else {
            icons = [:]
            iconOrder = []
            return
        }
        Task { @MainActor in
            let kept: Set<String> = await Self.offMain {
                let fm = FileManager.default
                guard let files = try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
                var kept = Set<String>()
                for file in files {
                    let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    if let modified, modified < cutoff {
                        kept.insert(file.lastPathComponent)
                    } else {
                        try? fm.removeItem(at: file)
                    }
                }
                return kept
            }
            dropIcons { !kept.contains(Self.fileName(for: $0)) }
        }
    }

    /// Forget This Site: the icons of `site` and its subdomains, in memory and on disk.
    func removeIcons(belongingTo site: String) {
        clearGeneration += 1
        failed = failed.filter { !SiteDataForgetter.domain($0, belongsTo: site) }
        dropIcons { SiteDataForgetter.domain($0, belongsTo: site) }
        guard let dir = Self.diskDirectory else { return }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for file in files where SiteDataForgetter.domain(file.deletingPathExtension().lastPathComponent, belongsTo: site) {
                try? fm.removeItem(at: file)
            }
        }
    }

    private func dropIcons(where shouldDrop: (String) -> Bool) {
        let dropped = Set(icons.keys.filter(shouldDrop))
        guard !dropped.isEmpty else { return }
        for key in dropped { icons.removeValue(forKey: key) }
        iconOrder.removeAll { dropped.contains($0) }
    }

    /// Icons are drawn at most 62pt; anything bigger (512px touch icons are common) is redrawn at 180px so the
    /// in-memory cache holds small, already-decoded bitmaps.
    private nonisolated static let maxPixelSize: CGFloat = 180

    private nonisolated static func iconRequest(_ string: String) -> URLRequest? {
        guard let url = URL(string: string) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        return request
    }

    private nonisolated static func readCached(_ fileURL: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return decoded(data)
    }

    /// Decodes `data` (rejecting icons under 16px), downscaled to `maxPixelSize` and ready for display.
    private nonisolated static func decoded(_ data: Data) -> UIImage? {
        guard data.count <= maxIconBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize)
              ] as CFDictionary), min(image.width, image.height) >= 16 else { return nil }
        return UIImage(cgImage: image)
    }

    private nonisolated static let maxIconBytes = 2_097_152

    /// Collects the body in the chunks URLSession delivers (the old `AsyncBytes` loop appended one byte per
    /// iteration). Refused as soon as the status isn't 200, the declared length or the bytes received pass the cap.
    private nonisolated static func downloadIcon(_ request: URLRequest) async throws -> Data? {
        let loader = CappedDataLoader(cap: maxIconBytes)
        let task = PrivacyNetwork.session.dataTask(with: request)
        task.delegate = loader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Per-task delegate for `downloadIcon` (callbacks arrive on the session's serial delegate queue).
    private final class CappedDataLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let cap: Int
        private let lock = NSLock()
        private var data = Data()
        private var refused = false
        private var continuation: CheckedContinuation<Data?, Error>?

        init(cap: Int) { self.cap = cap }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data?, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= Int64(cap) else {
                refuse(dataTask)
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > 0 {
                lock.lock()
                data.reserveCapacity(Int(response.expectedContentLength))
                lock.unlock()
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            lock.lock()
            let overCap = data.count + chunk.count > cap
            if !overCap { data.append(chunk) }
            lock.unlock()
            if overCap { refuse(dataTask) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            let wasRefused = refused
            let result = wasRefused ? nil : data
            lock.unlock()
            if let error, !wasRefused {
                continuation?.resume(throwing: error)
            } else {
                continuation?.resume(returning: result)
            }
        }

        private func refuse(_ task: URLSessionTask) {
            lock.lock()
            refused = true
            data = Data()
            lock.unlock()
            task.cancel()
        }
    }

    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated, operation: work).value
    }
}

/// A site icon (favicon) or, until one loads, a monogram tile in a colour derived from the site's name.
struct SiteIconView: View {
    let urlString: String
    var title: String = ""
    var size: CGFloat = 16
    var cornerRadius: CGFloat? = nil
    var isPrivate: Bool = false
    var isDisappearing: Bool = false
    /// This tile's own icon. The view subscribes to the store's `$icons` but only re-renders when *its* icon
    /// changes: observing the whole store re-rendered every visible tile for every icon that finished loading
    /// (O(tiles × loads) on a Start Page or tab overview full of sites).
    @State private var icon: UIImage?
    private var store: FaviconStore { FaviconStore.shared }

    private var key: String { FaviconStore.key(for: urlString) ?? title.lowercased() }

    /// Read from the store for the *current* `urlString` (never a stale icon after the URL changes). `icon` is read
    /// too, so the body depends on it: its change is what re-renders this tile.
    private var displayedIcon: UIImage? {
        _ = icon
        return store.icon(for: urlString)
    }

    /// Emits only when this site's icon changes (loaded, evicted, or dropped on a memory warning).
    private var iconPublisher: AnyPublisher<UIImage?, Never> {
        let siteKey = FaviconStore.key(for: urlString)
        return FaviconStore.shared.$icons
            .map { icons in siteKey.flatMap { icons[$0] } }
            .removeDuplicates { $0 === $1 }
            .eraseToAnyPublisher()
    }

    private var monogram: String {
        let source = FaviconStore.key(for: urlString) ?? title
        return String(source.prefix(1)).uppercased()
    }

    /// Stable, pleasant colour per site.
    private var tileColor: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .teal, .green, .cyan, .mint]
        let hash = key.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }

    var body: some View {
        let radius = cornerRadius ?? size * 0.22
        ZStack {
            if let image = displayedIcon {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white)
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(image.size.width >= 120 ? 0 : size * 0.14)
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(LinearGradient(colors: [tileColor.opacity(0.85), tileColor],
                                         startPoint: .top, endPoint: .bottom))
                Text(monogram.isEmpty ? "•" : monogram)
                    .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .onReceive(iconPublisher) { newIcon in
            if newIcon !== icon { icon = newIcon }
        }
        .onAppear { store.load(for: urlString, persist: !isPrivate && !isDisappearing) }
        .onChange(of: urlString) { store.load(for: $0, persist: !isPrivate && !isDisappearing) }
        .accessibilityHidden(true)
    }
}

// MARK: - Privacy Report

/// Running tally of trackers the content blocker stopped, per day (kept 30 days), for the Start Page's Privacy
/// Report card ("In the last seven days, Prisim has prevented N trackers from profiling you."). Private tabs add
/// to the count only; tracker hosts are remembered for regular browsing alone.
@MainActor
final class PrivacyReportStore: ObservableObject {
    static let shared = PrivacyReportStore()
    private nonisolated static let storageKey = "ag_privacyReport_v1"
    /// Serial queue for loading and saving, so writes land in the order they were scheduled.
    private nonisolated static let persistenceQueue = DispatchQueue(label: "com.alzaden.prisim.privacy-report", qos: .utility)

    struct Day: Codable {
        var count: Int = 0
        var hosts: [String: Int] = [:]
    }

    @Published private(set) var days: [String: Day] = [:]
    private var saveWork: DispatchWorkItem?
    private var isLoaded = false
    private var resetBeforeLoad = false
    private var cutoffBeforeLoad: String?

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private init() {
        let cutoffKey = Self.cutoffKey(daysAgo: 30)
        let storageKey = Self.storageKey
        Self.persistenceQueue.async { [weak self] in
            var loaded: [String: Day] = [:]
            if let data = UserDefaults.standard.data(forKey: storageKey),
               let decoded = try? JSONDecoder().decode([String: Day].self, from: data) {
                loaded = decoded.filter { $0.key >= cutoffKey }
            }
            Task { @MainActor [weak self] in self?.mergeLoaded(loaded) }
        }
    }

    /// Publishes the disk copy, merging anything recorded while it was loading (never drops new counts or hosts).
    private func mergeLoaded(_ loaded: [String: Day]) {
        isLoaded = true
        var merged = loaded
        if resetBeforeLoad {
            merged = [:]
        } else if let cutoffKey = cutoffBeforeLoad {
            merged = merged.filter { $0.key < cutoffKey }
        }
        let hadLocalChanges = !days.isEmpty || resetBeforeLoad || cutoffBeforeLoad != nil
        for (key, local) in days {
            var day = merged[key] ?? Day()
            day.count += local.count
            local.hosts.forEach { day.hosts[$0.key, default: 0] += $0.value }
            merged[key] = day
        }
        days = merged
        resetBeforeLoad = false
        cutoffBeforeLoad = nil
        if hadLocalChanges { scheduleSave() }
    }

    func record(count: Int, hosts: [String], isPrivate: Bool) {
        guard count > 0 else { return }
        let key = Self.formatter.string(from: Date())
        var day = days[key] ?? Day()
        day.count += count
        if !isPrivate {
            for host in hosts { day.hosts[host, default: 0] += 1 }
        }
        days[key] = day
        scheduleSave()
    }

    private var lastSevenDayKeys: [String] {
        let cal = Calendar(identifier: .gregorian)
        return (0..<7).compactMap { cal.date(byAdding: .day, value: -$0, to: Date()) }.map(Self.formatter.string(from:))
    }

    /// Trackers prevented in the last seven days.
    var weeklyCount: Int {
        lastSevenDayKeys.reduce(0) { $0 + (days[$1]?.count ?? 0) }
    }

    /// The tracker host seen on the most sites/pages this week.
    var mostContactedTracker: String? {
        var totals: [String: Int] = [:]
        for key in lastSevenDayKeys { days[key]?.hosts.forEach { totals[$0.key, default: 0] += $0.value } }
        return totals.max { $0.value < $1.value }?.key
    }

    func reset() {
        if !isLoaded {
            resetBeforeLoad = true
            cutoffBeforeLoad = nil
        }
        days = [:]
        scheduleSave()
    }

    /// Clear Browsing Data: drops the days that overlap the cleared range (whole days, so "Last Hour" drops today).
    /// The tracker hosts tallied per day hint at the sites visited, so they go with the history.
    func removeData(since cutoff: Date) {
        let cutoffKey = Self.formatter.string(from: cutoff)
        if !isLoaded {
            cutoffBeforeLoad = min(cutoffBeforeLoad ?? cutoffKey, cutoffKey)
        }
        let kept = days.filter { $0.key < cutoffKey }
        guard kept.count != days.count else { return }
        days = kept
        scheduleSave()
    }

    private static func cutoffKey(daysAgo: Int) -> String {
        let cal = Calendar(identifier: .gregorian)
        guard let cutoff = cal.date(byAdding: .day, value: -daysAgo, to: Date()) else { return "" }
        return formatter.string(from: cutoff)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Snapshot on main; encode + write run in order on the serial queue so the newest snapshot wins.
            let snapshot = self.days
            Self.persistenceQueue.async {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                UserDefaults.standard.set(data, forKey: Self.storageKey)
            }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }
}

// MARK: - Haptics

/// Native, Safari-like haptic feedback with cached UIKit generators (iOS 15+; never `.sensoryFeedback`).
/// Generators are built once on first use. They aren't re-`prepare()`d after each fire (that kept the Taptic Engine
/// powered for seconds after every tap); a drag that is about to commit warms it with `prepareImpact()`. A short coalescing window drops a second haptic that lands within 50 ms of the
/// previous one (e.g. a tap that both selects and dismisses), so nothing ever buzzes twice for one action.
/// Call only on committed state changes / threshold crossings, never per drag or scroll frame. UIKit generators
/// already honour Settings → Sounds & Haptics → System Haptics.
@MainActor
enum Haptics {
    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private static let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    private static var lastFire: CFTimeInterval = 0
    private static let coalesceInterval: CFTimeInterval = 0.05

    /// Light tap: navigation buttons, opening sheets/menus, selecting a tab or favorite, sending a prompt.
    static func light() { fire { lightImpact.impactOccurred() } }
    /// Medium thump: a gesture commits (pull-up to Tabs, new tab past the last one), stopping a run, a destructive confirm.
    static func medium() { fire { mediumImpact.impactOccurred() } }
    /// Crisp click: closing a tab (X or swipe past the close threshold).
    static func rigid() { fire { rigidImpact.impactOccurred() } }
    /// Detent tick: switching spaces/segments, toggles and picker chips.
    static func selection() { fire { selectionGenerator.selectionChanged() } }
    /// Outcome: success / warning / error.
    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        fire { notificationGenerator.notificationOccurred(type) }
    }
    static func success() { notify(.success) }
    static func warning() { notify(.warning) }
    static func error() { notify(.error) }

    /// Warm the engine ahead of a likely haptic (e.g. as a drag begins) so the commit fires with zero latency.
    static func prepareImpact() { mediumImpact.prepare(); selectionGenerator.prepare() }

    private static func fire(_ body: () -> Void) {
        let now = CACurrentMediaTime()
        guard now - lastFire >= coalesceInterval else { return }
        lastFire = now
        body()
    }
}
