import Foundation
import Network
import SwiftUI
import WebKit

// MARK: - Model

/// Where the relay sends traffic.
enum ProxyRelayPreset: String, CaseIterable, Identifiable {
    /// Orbot's local Tor SOCKS5 port.
    case orbot
    case customSOCKS5
    case customHTTPConnect

    var id: String { rawValue }

    var title: String {
        switch self {
        case .orbot: return String(localized: "Orbot / Tor")
        case .customSOCKS5: return String(localized: "Custom SOCKS5")
        case .customHTTPConnect: return String(localized: "Custom HTTP CONNECT")
        }
    }

    /// Fixed endpoint for presets that have one.
    var fixedEndpoint: (host: String, port: Int)? {
        switch self {
        case .orbot: return ("127.0.0.1", 9050)
        case .customSOCKS5, .customHTTPConnect: return nil
        }
    }
}

/// Which tabs go through the relay.
enum ProxyRelayScope: String, CaseIterable, Identifiable {
    case privateTabsOnly
    case allTabs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .privateTabsOnly: return String(localized: "Private Tabs Only")
        case .allTabs: return String(localized: "All Tabs")
        }
    }
}

/// Weak reference to a per-tab dedicated data store, so proxy changes can reach Disappearing Tabs while they live.
private final class WeakWebsiteDataStore {
    weak var store: WKWebsiteDataStore?
    init(_ store: WKWebsiteDataStore) { self.store = store }
}

// MARK: - Manager

/// Optional SOCKS5 / HTTP CONNECT relay (e.g. Orbot's Tor port) for web content, using
/// `WKWebsiteDataStore.proxyConfigurations` (iOS 17+). No VPN or Network Extension entitlement is involved:
/// only Prisim's web views use the relay. Credentials live in the Keychain, never in UserDefaults.
@MainActor
final class ProxyRelayManager: ObservableObject {
    static let shared = ProxyRelayManager()

    static let enabledKey = "ag_proxyRelayEnabled"
    static let presetKey = "ag_proxyRelayPreset"
    static let hostKey = "ag_proxyRelayHost"
    static let portKey = "ag_proxyRelayPort"
    static let scopeKey = "ag_proxyRelayScope"
    private static let usernameKeychainKey = "proxyRelayUsername"
    private static let passwordKeychainKey = "proxyRelayPassword"

    /// `WKWebsiteDataStore.proxyConfigurations` needs iOS 17.
    static var isSupported: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    @Published var isEnabled: Bool {
        didSet { persistAndApply { $0.set(isEnabled, forKey: Self.enabledKey) } }
    }
    @Published var preset: ProxyRelayPreset {
        didSet { persistAndApply { $0.set(preset.rawValue, forKey: Self.presetKey) } }
    }
    /// Custom host / port (ignored by presets with a fixed endpoint).
    @Published var host: String {
        didSet {
            guard !isUpdatingEndpoint else { return }
            persistAndApply { $0.set(host, forKey: Self.hostKey) }
        }
    }
    @Published var port: String {
        didSet {
            guard !isUpdatingEndpoint else { return }
            persistAndApply { $0.set(port, forKey: Self.portKey) }
        }
    }
    /// Set while `updateEndpoint(host:port:)` writes both fields, so their `didSet`s don't persist twice.
    private var isUpdatingEndpoint = false
    @Published var scope: ProxyRelayScope {
        didSet { persistAndApply { $0.set(scope.rawValue, forKey: Self.scopeKey) } }
    }
    @Published private(set) var username: String
    @Published private(set) var password: String

    /// Saves the relay credentials to the Keychain and re-applies the relay once. The settings screen edits local
    /// draft fields and calls this on submit / leave, instead of writing the Keychain on every keystroke.
    func updateCredentials(username newUsername: String, password newPassword: String) {
        let trimmed = newUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != username || newPassword != password else { return }
        if trimmed != username {
            username = trimmed
            KeychainHelper.set(trimmed, forKey: Self.usernameKeychainKey)
        }
        if newPassword != password {
            password = newPassword
            KeychainHelper.set(newPassword, forKey: Self.passwordKeychainKey)
        }
        apply()
    }

    /// Updates the custom host and port together, saving and re-applying the relay once.
    func updateEndpoint(host newHost: String, port newPort: String) {
        guard newHost != host || newPort != port else { return }
        isUpdatingEndpoint = true
        if newHost != host { host = newHost }
        if newPort != port { port = newPort }
        isUpdatingEndpoint = false
        persistAndApply {
            $0.set(host, forKey: Self.hostKey)
            $0.set(port, forKey: Self.portKey)
        }
    }

    private var dedicatedStores: [WeakWebsiteDataStore] = []

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        preset = ProxyRelayPreset(rawValue: defaults.string(forKey: Self.presetKey) ?? "") ?? .orbot
        host = defaults.string(forKey: Self.hostKey) ?? ""
        port = defaults.string(forKey: Self.portKey) ?? ""
        scope = ProxyRelayScope(rawValue: defaults.string(forKey: Self.scopeKey) ?? "") ?? .privateTabsOnly
        username = KeychainHelper.string(forKey: Self.usernameKeychainKey) ?? ""
        password = KeychainHelper.string(forKey: Self.passwordKeychainKey) ?? ""
    }

    // MARK: Endpoint

    /// The relay host as typed, minus surrounding whitespace and the brackets of an IPv6 literal (`[::1]`).
    var effectiveHost: String {
        var value = (preset.fixedEndpoint?.host ?? host).trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("["), value.hasSuffix("]"), value.count > 2 { value = String(value.dropFirst().dropLast()) }
        return value
    }

    /// A bare host name or IP address: no scheme, path, port, user info or whitespace (`NWEndpoint.Host` would take
    /// "socks5://1.2.3.4:9050" as a name and every page would then fail to load).
    private var isHostValid: Bool {
        let value = effectiveHost
        guard !value.isEmpty, value.count <= 253 else { return false }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/@?#\\"))
        guard value.rangeOfCharacter(from: forbidden) == nil else { return false }
        // A colon is only valid inside an IPv6 literal (two or more colons); "host:port" belongs in the Port field.
        return value.filter { $0 == ":" }.count != 1
    }

    var effectivePort: Int? {
        if let fixed = preset.fixedEndpoint { return fixed.port }
        guard let value = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(value) else { return nil }
        return value
    }

    /// Why the current settings can't be applied (nil when they can).
    var validationError: String? {
        if effectiveHost.isEmpty { return String(localized: "Enter the proxy host.") }
        if !isHostValid { return String(localized: "Enter only the host name or IP address (no scheme, path or port).") }
        if effectivePort == nil { return String(localized: "Enter a port between 1 and 65535.") }
        return nil
    }

    /// True when traffic is actually being relayed.
    var isActive: Bool {
        Self.isSupported && isEnabled && validationError == nil
    }

    /// True when a tab of this kind (Private / Disappearing, or regular) has its web traffic relayed, so native
    /// fetches made on its behalf must not go out directly.
    func covers(isPrivate: Bool) -> Bool {
        isActive && (isPrivate || scope == .allTabs)
    }

    // MARK: Applying

    /// Pushes the current settings to the default store, the shared Private store and every live dedicated store
    /// (Disappearing Tabs) if they exist.
    func apply() {
        guard #available(iOS 17.0, *) else { return }
        apply(to: .default(), isPrivate: false)
        if let privateStore = BrowserTab.existingSharedPrivateDataStore {
            apply(to: privateStore, isPrivate: true)
        }
        dedicatedStores.removeAll { $0.store == nil }
        for holder in dedicatedStores {
            if let store = holder.store { apply(to: store, isPrivate: true) }
        }
    }

    /// Configures one store. Called by `BrowserTab` when it creates a web view configuration.
    func configure(_ store: WKWebsiteDataStore, isPrivate: Bool) {
        guard #available(iOS 17.0, *) else { return }
        apply(to: store, isPrivate: isPrivate)
    }

    /// Keeps a Disappearing Tab's dedicated store reachable for proxy changes while the tab lives.
    func registerDedicatedStore(_ store: WKWebsiteDataStore) {
        dedicatedStores.removeAll { $0.store == nil }
        if !dedicatedStores.contains(where: { $0.store === store }) {
            dedicatedStores.append(WeakWebsiteDataStore(store))
        }
        configure(store, isPrivate: true)
    }

    /// Drops a Disappearing Tab's store once its web view is released.
    func unregisterDedicatedStore(_ store: WKWebsiteDataStore) {
        dedicatedStores.removeAll { $0.store == nil || $0.store === store }
    }

    @available(iOS 17.0, *)
    private func apply(to store: WKWebsiteDataStore, isPrivate: Bool) {
        guard covers(isPrivate: isPrivate), let config = makeConfiguration() else {
            if !store.proxyConfigurations.isEmpty { store.proxyConfigurations = [] }
            return
        }
        store.proxyConfigurations = [config]
    }

    @available(iOS 17.0, *)
    private func makeConfiguration() -> ProxyConfiguration? {
        guard let portValue = effectivePort, let nwPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(effectiveHost), port: nwPort)
        var config: ProxyConfiguration
        switch preset {
        case .orbot, .customSOCKS5:
            config = ProxyConfiguration(socksv5Proxy: endpoint)
        case .customHTTPConnect:
            config = ProxyConfiguration(httpCONNECTProxy: endpoint)
        }
        // Never fall back to a direct connection when the relay is down: that would silently leak the real IP.
        config.allowFailover = false
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset != .orbot, !user.isEmpty {
            config.applyCredential(username: user, password: password)
        }
        return config
    }

    private func persistAndApply(_ write: (UserDefaults) -> Void) {
        write(UserDefaults.standard)
        apply()
    }
}

// MARK: - Settings

/// Settings → Privacy → Proxy / Tor Relay.
struct ProxyRelaySettingsView: View {
    @ObservedObject private var relay = ProxyRelayManager.shared
    /// Local drafts: the TextFields edit these, and credentials/endpoint are written on submit or when leaving
    /// the screen (binding straight to the manager wrote the Keychain/UserDefaults and re-applied on every keystroke).
    @State private var hostDraft = ""
    @State private var portDraft = ""
    @State private var usernameDraft = ""
    @State private var passwordDraft = ""
    @State private var endpointCommitTask: Task<Void, Never>?

    var body: some View {
        Form {
            if ProxyRelayManager.isSupported {
                supportedSections
            } else {
                Section {
                    Label("Proxy / Tor Relay requires iOS 17 or later.", systemImage: "exclamationmark.triangle")
                } footer: {
                    Text("iOS 15 and 16 don't let apps route web pages through a proxy without a VPN entitlement.")
                }
            }
        }
        .navigationTitle("Proxy / Tor Relay")
        .onAppear {
            hostDraft = relay.host
            portDraft = relay.port
            usernameDraft = relay.username
            passwordDraft = relay.password
        }
        .onDisappear {
            endpointCommitTask?.cancel()
            endpointCommitTask = nil
            commitEndpoint()
            saveCredentials()
        }
    }

    private func saveCredentials() {
        relay.updateCredentials(username: usernameDraft, password: passwordDraft)
    }

    /// Commits the host/port drafts after a short typing pause (each keystroke used to persist and re-apply).
    private func scheduleEndpointCommit() {
        endpointCommitTask?.cancel()
        endpointCommitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            endpointCommitTask = nil
            commitEndpoint()
        }
    }

    private func flushEndpoint() {
        endpointCommitTask?.cancel()
        endpointCommitTask = nil
        commitEndpoint()
    }

    private func commitEndpoint() {
        relay.updateEndpoint(host: hostDraft, port: portDraft)
    }

    @ViewBuilder
    private var supportedSections: some View {
        Section {
            Toggle("Use Proxy Relay", isOn: $relay.isEnabled)
            Picker("Apply To", selection: $relay.scope) {
                ForEach(ProxyRelayScope.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        } footer: {
            Text(relay.scope == .privateTabsOnly
                 ? "Only Private tabs use the relay. Regular tabs connect directly."
                 : "Every tab uses the relay.")
        }

        Section {
            Picker("Type", selection: $relay.preset) {
                ForEach(ProxyRelayPreset.allCases) { Text($0.title).tag($0) }
            }
            if let fixed = relay.preset.fixedEndpoint {
                LabeledValueRow(title: "Host", value: fixed.host)
                LabeledValueRow(title: "Port", value: String(fixed.port))
            } else {
                TextField("Host (e.g. 192.168.1.10)", text: $hostDraft)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onChange(of: hostDraft) { _ in scheduleEndpointCommit() }
                    .onSubmit { flushEndpoint() }
                TextField("Port", text: $portDraft)
                    .keyboardType(.numberPad)
                    .onChange(of: portDraft) { _ in scheduleEndpointCommit() }
                    .onSubmit { flushEndpoint() }
                TextField("Username (optional)", text: $usernameDraft)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onSubmit { saveCredentials() }
                SecureField("Password (optional)", text: $passwordDraft)
                    .textContentType(.password)
                    .onSubmit { saveCredentials() }
            }
        } header: {
            Text("Relay")
        } footer: {
            relayFooter
        }
    }

    @ViewBuilder
    private var relayFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if relay.isEnabled, let error = relay.validationError {
                Text(error).foregroundColor(.red)
            }
            switch relay.preset {
            case .orbot:
                Text("Start Orbot and keep it running so its Tor SOCKS5 port (127.0.0.1:9050) is open. If the relay is unreachable, pages won't load rather than connecting directly.")
            case .customSOCKS5, .customHTTPConnect:
                Text("Credentials are stored in the Keychain on this device only. If the relay is unreachable, pages won't load rather than connecting directly.")
            }
            Text("Only web pages use the relay. Turn on Block WebRTC to stop calls and media from revealing your IP address. Reload open pages after changing these settings.")
        }
    }
}

private struct LabeledValueRow: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }
}
