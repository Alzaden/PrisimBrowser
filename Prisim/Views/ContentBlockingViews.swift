import SwiftUI

// MARK: - Page menu (gear) section

/// Page-menu items for the current site: the per-site Ad & Tracker Blocker switch, the blocked-tracker count
/// (with the blocked hosts as a sub-menu) and "Forget This Site".
struct PageShieldMenuSection: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject private var siteBlocking = SiteContentBlocking.shared
    /// Asks for confirmation before forgetting (the dialog lives on the menu's host view).
    let onForgetSite: () -> Void

    var body: some View {
        if let host = tab.currentPageHost, let site = SiteContentBlocking.site(of: host) {
            Section {
                if tab.contentBlocker?.ubolEnabled ?? true {
                    Toggle(isOn: Binding(
                        get: { siteBlocking.isBlockingEnabled(forHost: host) },
                        set: { tab.setContentBlockingForCurrentSite($0) }
                    )) {
                        Label("Block Ads & Trackers on this site", systemImage: "shield.lefthalf.filled")
                    }
                    if siteBlocking.isBlockingEnabled(forHost: host) {
                        if tab.blockedHosts.isEmpty {
                            Button {} label: {
                                Label("No trackers blocked", systemImage: "checkmark.shield")
                            }
                            .disabled(true)
                        } else {
                            Menu {
                                ForEach(tab.blockedHosts, id: \.self) { blockedHost in
                                    Button {} label: { Text(blockedHost) }
                                        .disabled(true)
                                }
                            } label: {
                                Label(Self.countLabel(tab.blockedCount), systemImage: "shield.checkered")
                            }
                        }
                    }
                }
                Button(role: .destructive, action: onForgetSite) {
                    Label("Forget \(site)", systemImage: "trash")
                }
            }
        }
    }

    static func countLabel(_ count: Int) -> String {
        count == 1 ? "1 tracker blocked" : "\(count) trackers blocked"
    }
}

/// Small count badge for the page-menu (gear) icon. Draws nothing at zero.
struct BlockedCountBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 3)
                .frame(minWidth: 15, minHeight: 15)
                .background(Capsule().fill(Color.accentColor))
                .offset(x: 4, y: 1)
                .allowsHitTesting(false)
                .accessibilityLabel(PageShieldMenuSection.countLabel(count))
        }
    }
}

// MARK: - Site Settings

/// "Ad & Tracker Blocker" switch for one site in Site Settings. Changing it reloads open tabs showing the site.
struct SiteContentBlockingToggleSection: View {
    let host: String
    @ObservedObject private var siteBlocking = SiteContentBlocking.shared

    var body: some View {
        if SiteContentBlocking.site(of: host) != nil {
            Section {
                Toggle(isOn: Binding(
                    get: { siteBlocking.isBlockingEnabled(forHost: host) },
                    set: { siteBlocking.setBlockingEnabled($0, forHost: host) }
                )) {
                    Label("Block Ads & Trackers", systemImage: "shield.lefthalf.filled")
                }
            } header: {
                Text("Ad & Tracker Blocker")
            } footer: {
                Text("Turn off for a site that doesn't work with blocking on. Applies to \(SiteContentBlocking.site(of: host) ?? host) and its subdomains; open pages reload.")
            }
        }
    }
}

/// All Site Settings: the sites where the Ad & Tracker Blocker is off, swipe to turn it back on.
struct ContentBlockingExceptionsSection: View {
    @ObservedObject private var siteBlocking = SiteContentBlocking.shared

    var body: some View {
        Section {
            if siteBlocking.disabledSites.isEmpty {
                Text("Blocking is on for every site. Turn it off for one site from the page menu or its Site Settings.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(siteBlocking.sortedSites, id: \.self) { site in
                    Text(site)
                        .swipeActions(edge: .trailing) {
                            Button {
                                siteBlocking.setBlockingEnabled(true, forHost: site)
                            } label: {
                                Label("Block", systemImage: "shield")
                            }
                            .tint(.blue)
                        }
                }
            }
        } header: {
            Text("Ad & Tracker Blocker Off")
        }
    }
}
