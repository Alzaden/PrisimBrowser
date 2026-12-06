import Foundation
import Network

/// Why a tab shows the error panel instead of its page (after Z-Browser's `BrowserPageError`).
struct BrowserPageError: Equatable {
    enum Kind: Equatable {
        case offline
        case hostNotFound
        case notResponding
        case insecure
    }

    let kind: Kind
    /// The address that failed to load (retried by the panel's button and on reconnect).
    let failingURL: URL?

    var isOffline: Bool { kind == .offline }

    var host: String {
        guard let host = failingURL?.host, !host.isEmpty else { return "the site" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    var title: String {
        switch kind {
        case .offline: return "You're Offline"
        case .hostNotFound: return "Can't Find the Server"
        case .notResponding: return "The Site Isn't Responding"
        case .insecure: return "Can't Connect Securely"
        }
    }

    var message: String {
        switch kind {
        case .offline:
            return "Prisim can't open \(host) because your device isn't connected to the internet. The page will load again once you're back online."
        case .hostNotFound:
            return "Prisim can't find the server at \(host). Check the address for typos, or try again later."
        case .notResponding:
            return "\(host) took too long to respond or the connection was lost."
        case .insecure:
            return "A secure connection to \(host) couldn't be established. The site's certificate may be invalid."
        }
    }

    var systemImage: String {
        switch kind {
        case .offline: return "wifi.slash"
        case .hostNotFound: return "questionmark.circle"
        case .notResponding: return "clock.badge.exclamationmark"
        case .insecure: return "lock.slash"
        }
    }

    /// The panel for a failed main-frame load, or nil when none is needed: a cancelled load, WebKit's own errors
    /// ("frame load interrupted" from a download or app link, plug-in handled), or anything not network-related.
    static func forLoadFailure(_ error: Error) -> BrowserPageError? {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return nil }
        let failing = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap { URL(string: $0) }
        let kind: Kind
        switch nsError.code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCallIsActive:
            kind = .offline
        case NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed:
            kind = .hostNotFound
        case NSURLErrorTimedOut,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost:
            kind = .notResponding
        case NSURLErrorSecureConnectionFailed,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            kind = .insecure
        default:
            return nil
        }
        // A host that can't be found or reached while the device is offline is really "offline".
        let offlineNow = !NetworkMonitor.currentlyOnline && kind != .insecure
        return BrowserPageError(kind: offlineNow ? .offline : kind, failingURL: failing)
    }
}

/// App-wide connectivity (shared `NWPathMonitor`), used to retry a page that failed while offline.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    @Published private(set) var isOnline: Bool = true

    /// Last known state, readable from anywhere (updated on the monitor's queue).
    nonisolated static var currentlyOnline: Bool {
        state.withLock { $0 }
    }

    private nonisolated static let state = LockedFlag(true)
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.alzaden.prisim.network-monitor", qos: .utility)

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            NetworkMonitor.state.set(online)
            Task { @MainActor in
                let monitor = NetworkMonitor.shared
                if monitor.isOnline != online { monitor.isOnline = online }
            }
        }
        monitor.start(queue: queue)
    }
}

/// A tiny lock-protected Bool shared between the monitor's queue and any reader (`Mutex` needs iOS 18).
final class LockedFlag: @unchecked Sendable {
    private var value: Bool
    private let lock = NSLock()

    init(_ value: Bool) {
        self.value = value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func withLock(_ body: (Bool) -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return body(value)
    }
}
