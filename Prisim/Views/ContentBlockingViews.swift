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
                        get: { siteBlocking.isBlockingEnabled(forHost: host, isPrivate: tab.isPrivate) },
                        set: { tab.setContentBlockingForCurrentSite($0) }
                    )) {
                        Label("Block Ads & Trackers on this site", systemImage: "shield.lefthalf.filled")
                    }
                    if siteBlocking.isBlockingEnabled(forHost: host, isPrivate: tab.isPrivate) {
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
    var isPrivate: Bool = false
    @ObservedObject private var siteBlocking = SiteContentBlocking.shared

    var body: some View {
        if SiteContentBlocking.site(of: host) != nil {
            Section {
                Toggle(isOn: Binding(
                    get: { siteBlocking.isBlockingEnabled(forHost: host, isPrivate: isPrivate) },
                    set: { siteBlocking.setBlockingEnabled($0, forHost: host, isPrivate: isPrivate) }
                )) {
                    Label("Block Ads & Trackers", systemImage: "shield.lefthalf.filled")
                }
            } header: {
                Text("Ad & Tracker Blocker")
            } footer: {
                Text(isPrivate
                     ? "Private Browsing: this change applies to Private tabs only and is forgotten when they close."
                     : "Turn off for a site that doesn't work with blocking on. Applies to \(SiteContentBlocking.site(of: host) ?? host) and its subdomains; open pages reload.")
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

// MARK: - Settings > Privacy: live rule count & extra network rules

/// "52,947 rules active · Filters updated Dec 8, 2026". Recomputed from cached counts on every change of the
/// blocker's switches or the custom list (no disk reads, no compiles).
struct ActiveRulesSummaryRow: View {
    @ObservedObject var contentBlocker: ContentBlockerManager
    @ObservedObject private var customBlocklists: CustomBlocklistManager

    init(contentBlocker: ContentBlockerManager) {
        self.contentBlocker = contentBlocker
        _customBlocklists = ObservedObject(wrappedValue: contentBlocker.customBlocklists)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.title2)
                .foregroundColor(contentBlocker.activeRuleCount > 0 ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(contentBlocker.activeRuleCountSummary)
                    .font(.headline.monospacedDigit())
                Text(contentBlocker.lastUpdatedSummary)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            if customBlocklists.isCompiling {
                ProgressView()
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Block Third-Party Fonts / Block Pings & Beacons switches. Both follow the per-site Ad & Tracker Blocker switch.
struct NetworkPrivacyRuleToggles: View {
    @ObservedObject var contentBlocker: ContentBlockerManager

    var body: some View {
        Toggle(isOn: $contentBlocker.blockPingBeacons) {
            row(
                "Block Pings & Beacons",
                subtitle: "Stops link-click auditing (<a ping>) and sendBeacon analytics requests.",
                icon: "dot.radiowaves.right",
                tint: .purple
            )
        }
        Toggle(isOn: $contentBlocker.blockThirdPartyFonts) {
            row(
                "Block Third-Party Fonts",
                subtitle: "Font CDNs can't see the pages you visit. Some sites fall back to system fonts and icons may show as boxes.",
                icon: "textformat",
                tint: .brown
            )
        }
    }

    private func row(_ title: LocalizedStringKey, subtitle: LocalizedStringKey, icon: String, tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } icon: {
            Image(systemName: icon)
                .foregroundColor(tint)
        }
    }
}
