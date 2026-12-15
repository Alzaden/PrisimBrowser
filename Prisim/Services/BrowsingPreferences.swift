import Foundation
import UIKit

// MARK: - Preference keys

/// UserDefaults keys and live accessors for the browsing, tab and address-bar preferences
/// (Settings → Customization → Browsing & Performance / Tabs & Gestures / Toolbar).
/// Views bind with `@AppStorage(BrowsingPrefs.<key>)`; model code reads the static accessors.
enum BrowsingPrefs {
    // Browsing & Performance
    static let lowPowerModeKey = "ag_lowPowerModeEnabled"
    static let showFullURLsKey = "ag_showFullURLs"
    static let showUnicodeDomainsKey = "ag_showUnicodeDomains"
    static let openBookmarksInNewTabKey = "ag_openBookmarksInNewTab"
    static let focusModeKey = "ag_focusModeEnabled"
    static let addressBarAutocorrectKey = "ag_addressBarAutocorrect"

    // Tabs
    static let autoCloseTabsKey = "ag_autoCloseTabsInterval"
    static let openLinksInBackgroundKey = "ag_openLinksInBackground"
    static let showKeyboardOnNewTabKey = "ag_showKeyboardOnNewTab"
    static let tabsStartFromBottomKey = "ag_tabsStartFromBottom"
    static let shakeToUndoCloseTabKey = "ag_shakeToUndoCloseTab"

    // Gestures
    static let toolbarSwipeKey = "ag_gestureToolbarSwipe"
    static let edgeSwipeKey = "ag_gestureEdgeSwipe"
    static let pinchForTabsKey = "ag_gesturePinchTabs"

    // Split View
    static let splitViewEnabledKey = "ag_splitViewEnabled"
    static let splitViewOutlineKey = "ag_splitViewOutlineEnabled"

    private static func bool(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }

    static var isLowPowerModeEnabled: Bool { bool(lowPowerModeKey, default: false) }
    static var showFullURLs: Bool { bool(showFullURLsKey, default: false) }
    static var showUnicodeDomains: Bool { bool(showUnicodeDomainsKey, default: false) }
    static var openBookmarksInNewTab: Bool { bool(openBookmarksInNewTabKey, default: false) }
    static var addressBarAutocorrect: Bool { bool(addressBarAutocorrectKey, default: false) }
    static var openLinksInBackground: Bool { bool(openLinksInBackgroundKey, default: false) }
    static var showKeyboardOnNewTab: Bool { bool(showKeyboardOnNewTabKey, default: false) }
    static var tabsStartFromBottom: Bool { bool(tabsStartFromBottomKey, default: false) }
    static var shakeToUndoCloseTab: Bool { bool(shakeToUndoCloseTabKey, default: true) }
    static var toolbarSwipeEnabled: Bool { bool(toolbarSwipeKey, default: true) }
    static var edgeSwipeEnabled: Bool { bool(edgeSwipeKey, default: true) }

    /// Settings → Customization → Split View: shows the Split View buttons (page / tabs / link / tab overview
    /// menus). Until the user toggles it, it is on only on iPhone Duo, whose wide inner display suits two panes.
    static var isSplitViewEnabled: Bool { bool(splitViewEnabledKey, default: defaultSplitViewEnabled) }
    static let defaultSplitViewEnabled: Bool = isIPhoneDuo

    /// iPhone Duo's model identifier (`iPhone19,4`, from the Simulator's device profile).
    private static let iPhoneDuoModelIdentifiers: Set<String> = ["iPhone19,4"]

    /// Whether this is an iPhone Duo: the hardware model identifier (on the Simulator, the simulated model's,
    /// since `utsname` reports the Mac there), or the Simulator's device name as a fallback.
    static let isIPhoneDuo: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if let simulatedModel = environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return iPhoneDuoModelIdentifiers.contains(simulatedModel)
                || (environment["SIMULATOR_DEVICE_NAME"] ?? "").localizedCaseInsensitiveContains("iPhone Duo")
        }
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return iPhoneDuoModelIdentifiers.contains(machine)
    }()

    /// Low Power Mode: background tabs untouched for this long are put to sleep (with a preview).
    static let lowPowerIdleInterval: TimeInterval = 1_800
    /// How often `BrowserTabManager` re-checks idle and expired tabs while the app is in use.
    static let maintenanceInterval: TimeInterval = 300
}

/// Settings → Tabs & Gestures → Close Tabs (`ag_autoCloseTabsInterval`).
enum AutoCloseTabsInterval: String, CaseIterable, Identifiable {
    case manually, day, week, month

    var id: String { rawValue }

    static var current: AutoCloseTabsInterval {
        UserDefaults.standard.string(forKey: BrowsingPrefs.autoCloseTabsKey).flatMap(Self.init(rawValue:)) ?? .manually
    }

    var title: String {
        switch self {
        case .manually: return "Manually"
        case .day: return "After 1 Day"
        case .week: return "After 1 Week"
        case .month: return "After 1 Month"
        }
    }

    /// Seconds a tab may go unvisited before it closes; nil for Manually.
    var seconds: TimeInterval? {
        switch self {
        case .manually: return nil
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        }
    }
}

// MARK: - Customize Toolbar

/// One button of the browser toolbar (Settings → Customization → Customize Toolbar).
enum ToolbarAction: String, CaseIterable, Identifiable {
    case back, forward, spark, bookmarks, tabs, share, newTab, reload, downloads, history, readingList, findInPage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .back: return "Back"
        case .forward: return "Forward"
        case .spark: return "Spark AI"
        case .bookmarks: return "Bookmarks"
        case .tabs: return "Tabs"
        case .share: return "Share"
        case .newTab: return "New Tab"
        case .reload: return "Reload"
        case .downloads: return "Downloads"
        case .history: return "History"
        case .readingList: return "Reading List"
        case .findInPage: return "Find on Page"
        }
    }

    var systemImage: String {
        switch self {
        case .back: return "chevron.left"
        case .forward: return "chevron.right"
        case .spark: return "sparkles"
        case .bookmarks: return "book"
        case .tabs: return "square.on.square"
        case .share: return "square.and.arrow.up"
        case .newTab: return "plus.square"
        case .reload: return "arrow.clockwise"
        case .downloads: return "arrow.down.circle"
        case .history: return "clock"
        case .readingList: return "eyeglasses"
        case .findInPage: return "doc.text.magnifyingglass"
        }
    }

    /// The tab overview is the only way back to other tabs, so its button can't be removed.
    var isRequired: Bool { self == .tabs }
}

/// The toolbar's buttons, in order, persisted as a comma-separated list (`ag_toolbarActions`).
enum ToolbarConfiguration {
    static let storageKey = "ag_toolbarActions"
    static let defaultActions: [ToolbarAction] = [.back, .forward, .spark, .reload, .tabs]
    static let defaultRawValue = encode(defaultActions)
    /// More buttons than this no longer fit comfortably on an iPhone SE-width toolbar.
    static let maxCount = 7

    static func decode(_ raw: String) -> [ToolbarAction] {
        var seen = Set<ToolbarAction>()
        var actions = raw.split(separator: ",").compactMap { ToolbarAction(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }
        if actions.isEmpty { actions = defaultActions }
        if !actions.contains(.tabs) { actions.append(.tabs) }
        return Array(actions.prefix(maxCount))
    }

    static func encode(_ actions: [ToolbarAction]) -> String {
        actions.map(\.rawValue).joined(separator: ",")
    }
}

// MARK: - Address bar display (full URL, Unicode domains)

/// What the address pill shows for a page: the host (default) or the full address, with internationalised domain
/// names decoded from punycode only when that's safe to show (see `IDNDisplay`).
enum AddressDisplay {
    static let placeholder = "Search or enter website name"

    static func text(for urlString: String) -> String {
        text(for: urlString, fullURL: BrowsingPrefs.showFullURLs, unicode: BrowsingPrefs.showUnicodeDomains)
    }

    static func text(for urlString: String, fullURL: Bool, unicode: Bool) -> String {
        guard let url = URL(string: urlString), let host = url.host, !host.isEmpty else {
            return urlString.isEmpty ? placeholder : urlString
        }
        let shownHost = unicode ? IDNDisplay.displayHost(host) : host
        if fullURL {
            guard shownHost != host, let range = urlString.range(of: host) else { return urlString }
            return urlString.replacingCharacters(in: range, with: shownHost)
        }
        return shownHost.hasPrefix("www.") ? String(shownHost.dropFirst(4)) : shownHost
    }
}

/// Decides whether an internationalised domain (`xn--…` labels) can be shown in Unicode. A label is kept in punycode
/// when it can't be decoded, contains invisible / separator look-alike characters, mixes scripts that are commonly
/// confused (Latin with Cyrillic, Greek or Armenian, or Cyrillic with Greek), or is written entirely in Cyrillic /
/// Greek letters that imitate Latin ones (`аррӏе.com`) under an ASCII top-level domain.
enum IDNDisplay {
    static func displayHost(_ host: String) -> String {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.contains(where: { $0.lowercased().hasPrefix("xn--") }) else { return host }
        let tldIsASCII = labels.last.map { !$0.lowercased().hasPrefix("xn--") } ?? true
        var decoded: [String] = []
        for label in labels {
            guard label.lowercased().hasPrefix("xn--") else {
                decoded.append(label)
                continue
            }
            guard let unicode = Punycode.decode(String(label.dropFirst(4))),
                  isSafe(label: unicode, tldIsASCII: tldIsASCII) else { return host }
            decoded.append(unicode)
        }
        return decoded.joined(separator: ".")
    }

    private enum Script: Hashable { case latin, cyrillic, greek, armenian, other(Int) }

    /// Unicode block-level script of a letter (nil for digits, hyphens and combining marks, which go with any script).
    private static func script(of scalar: Unicode.Scalar) -> Script? {
        let v = scalar.value
        switch v {
        case 0x30...0x39, 0x2D, 0x300...0x36F: return nil
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF: return .latin
        case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
        case 0x400...0x52F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F: return .cyrillic
        case 0x530...0x58F: return .armenian
        default: return .other(Int(v >> 7))
        }
    }

    /// Cyrillic, Greek and Armenian letters that look like lowercase Latin letters.
    private static let latinLookalikes: Set<Character> = Set(
        "аеорсухіјѕԁӏһԛԝъьпгѵѡыкмнтвԍҽ" + "αικνορτυχωεγ" + "ագզհոսւօ"
    )

    /// Characters that read as a dot, slash or nothing at all.
    private static let deceptivePunctuation: Set<UInt32> = [
        0x2024, 0x2027, 0x3002, 0xFF0E, 0xFF61, 0x2044, 0x2215, 0x29F8, 0xFF0F, 0x0338, 0x05C3, 0x0589,
    ]

    private static func isSafe(label: String, tldIsASCII: Bool) -> Bool {
        var scripts = Set<Script>()
        for scalar in label.unicodeScalars {
            let props = scalar.properties
            if props.isDefaultIgnorableCodePoint || props.isWhitespace
                || props.generalCategory == .format || props.generalCategory == .control
                || props.generalCategory == .otherSymbol || props.generalCategory == .mathSymbol
                || deceptivePunctuation.contains(scalar.value) {
                return false
            }
            if let s = script(of: scalar) { scripts.insert(s) }
        }
        let confusable: Set<Script> = [.cyrillic, .greek, .armenian]
        if scripts.contains(.latin) && !scripts.isDisjoint(with: confusable) { return false }
        if scripts.intersection(confusable).count > 1 { return false }
        // Whole-script look-alikes: every letter imitates a Latin one, under a Latin-script TLD.
        if tldIsASCII, scripts.count == 1, let only = scripts.first, confusable.contains(only) {
            // Lowercased first: the look-alike table is lowercase, so "АРРЕ" (capital Cyrillic) slipped through.
            let letters = label.lowercased().filter { $0.isLetter }
            if !letters.isEmpty && letters.allSatisfy({ latinLookalikes.contains($0) }) { return false }
        }
        return true
    }
}

/// RFC 3492 punycode decoding (the part after `xn--`). Returns nil for malformed input.
enum Punycode {
    private static let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
    private static let initialBias = 72, initialN = 128

    static func decode(_ input: String) -> String? {
        // A DNS label is at most 63 octets ("xn--" + 59); longer input is malformed (and the decoder is quadratic).
        guard !input.isEmpty, input.unicodeScalars.count <= 59 else { return nil }
        let scalars = Array(input.unicodeScalars)
        var output: [Unicode.Scalar] = []
        var start = 0
        if let delimiter = scalars.lastIndex(of: "-") {
            for scalar in scalars[..<delimiter] {
                guard scalar.isASCII else { return nil }
                output.append(scalar)
            }
            start = delimiter + 1
        }
        var n = initialN, i = 0, bias = initialBias
        var index = start
        while index < scalars.count {
            let oldI = i
            var w = 1
            var k = base
            while true {
                guard index < scalars.count, let digit = digitValue(scalars[index]) else { return nil }
                index += 1
                let (product, o1) = digit.multipliedReportingOverflow(by: w)
                guard !o1 else { return nil }
                let (sum, o2) = i.addingReportingOverflow(product)
                guard !o2 else { return nil }
                i = sum
                let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if digit < t { break }
                let (weight, o3) = w.multipliedReportingOverflow(by: base - t)
                guard !o3 else { return nil }
                w = weight
                k += base
            }
            let count = output.count + 1
            bias = adapt(delta: i - oldI, numPoints: count, firstTime: oldI == 0)
            // Checked: `i` can be close to `Int.max` here, and a plain `+=` would trap on a crafted label.
            let (next, o4) = n.addingReportingOverflow(i / count)
            guard !o4 else { return nil }
            n = next
            i %= count
            guard n <= 0x10FFFF, let scalar = Unicode.Scalar(UInt32(n)) else { return nil }
            output.insert(scalar, at: i)
            i += 1
        }
        // A valid A-label always encodes at least one non-ASCII character: "xn--paypal-" (→ "paypal") is not one,
        // and showing it decoded would make it look like a plain ASCII label.
        guard output.contains(where: { !$0.isASCII }) else { return nil }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: output)
        return String(view)
    }

    private static func adapt(delta: Int, numPoints: Int, firstTime: Bool) -> Int {
        var delta = firstTime ? delta / damp : delta / 2
        delta += delta / numPoints
        var k = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            k += base
        }
        return k + ((base - tMin + 1) * delta) / (delta + skew)
    }

    private static func digitValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar.value {
        case 0x30...0x39: return Int(scalar.value) - 0x30 + 26
        case 0x41...0x5A: return Int(scalar.value) - 0x41
        case 0x61...0x7A: return Int(scalar.value) - 0x61
        default: return nil
        }
    }
}

// MARK: - Shake to Undo Close Tab

extension Notification.Name {
    /// Posted by `ShakeDetectingWindow` when the device is shaken.
    static let prisimDeviceDidShake = Notification.Name("PrisimDeviceDidShake")
}

/// The app's window: reports shakes (`.motionShake`) so a closed tab can be reopened.
final class ShakeDetectingWindow: UIWindow {
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .prisimDeviceDidShake, object: self)
        }
        super.motionEnded(motion, with: event)
    }
}
