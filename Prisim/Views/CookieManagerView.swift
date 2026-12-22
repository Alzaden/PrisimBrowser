import SwiftUI
import WebKit

/// Website entry combining HTTP cookies and WebKit site data records (localStorage, cache, IndexedDB, etc.).
struct WebsiteDataGroup: Identifiable {
    let domain: String
    let cookies: [HTTPCookie]
    let records: [WKWebsiteDataRecord]
    var id: String { domain }

    /// Storage-heavy WebKit data kinds, heaviest first: databases, offline service workers and cached responses.
    static let heavyDataTypes: [(type: String, label: String)] = [
        (WKWebsiteDataTypeIndexedDBDatabases, "IndexedDB"),
        (WKWebsiteDataTypeServiceWorkerRegistrations, "Service Workers"),
        (WKWebsiteDataTypeDiskCache, "Disk Cache"),
    ]

    /// Which heavy data kinds this site stores.
    var heavyLabels: [String] {
        let types = records.reduce(into: Set<String>()) { $0.formUnion($1.dataTypes) }
        return Self.heavyDataTypes.filter { types.contains($0.type) }.map(\.label)
    }

    /// Sort weight for Heavy Storage: IndexedDB > Service Workers > Disk Cache, then other site data, then cookies.
    var storageWeight: Int {
        let types = records.reduce(into: Set<String>()) { $0.formUnion($1.dataTypes) }
        var weight = 0
        for (index, heavy) in Self.heavyDataTypes.enumerated() where types.contains(heavy.type) {
            weight += 1_000 >> index
        }
        return weight + types.count * 10 + min(cookies.count, 9)
    }

    var summaryText: String {
        var parts: [String] = []
        if !cookies.isEmpty {
            parts.append("\(cookies.count) cookie\(cookies.count == 1 ? "" : "s")")
        }
        let heavy = heavyLabels
        if !heavy.isEmpty {
            parts.append(heavy.joined(separator: ", "))
        } else if !records.isEmpty {
            parts.append("site data")
        }
        return parts.isEmpty ? "stored data" : parts.joined(separator: " • ")
    }
}

/// Cookies & Site Data order.
enum CookieSortOrder: String, CaseIterable, Identifiable {
    case heavyStorage, alphabetical

    var id: String { rawValue }

    var title: String {
        switch self {
        case .heavyStorage: return "Heavy Storage"
        case .alphabetical: return "A–Z"
        }
    }
}

/// One site name for grouping and deleting cookies / site data: no leading dot, lowercase; empty names share "unknown".
private func normalizedWebsiteDomain(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n")).lowercased()
    return trimmed.isEmpty ? "unknown" : trimmed
}

/// Manages stored cookies and website data grouped by website domain.
struct CookieManagerView: View {
    /// True when pushed inside another NavigationStack: no nested stack and no Done button.
    var embedded: Bool = false
    /// The store to list and delete: the active tab's store (shared Private store in Private tabs).
    var dataStore: WKWebsiteDataStore = WKWebsiteDataStore.default()
    var isPrivate: Bool = false
    @State private var groups: [WebsiteDataGroup] = []
    @State private var searchText: String = ""
    @State private var isLoading: Bool = true
    @AppStorage("ag_cookieSortOrder") private var sortOrder = CookieSortOrder.alphabetical.rawValue
    @Environment(\.dismiss) private var dismiss

    var filteredGroups: [WebsiteDataGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = q.isEmpty ? groups : groups.filter { $0.domain.lowercased().contains(q) }
        guard sortOrder == CookieSortOrder.heavyStorage.rawValue else { return matching }
        // `groups` is already A–Z; ties keep that order. Each weight (a set union over the site's records) is
        // computed once, not twice per comparison.
        return matching.enumerated()
            .map { (offset: $0.offset, weight: $0.element.storageWeight, group: $0.element) }
            .sorted { a, b in a.weight != b.weight ? a.weight > b.weight : a.offset < b.offset }
            .map(\.group)
    }

    var body: some View {
        // Filtered and sorted once per render (it was evaluated for the empty check and again for the list).
        let visibleGroups = filteredGroups
        return OptionalNavigationStack(embedded: embedded) {
            Group {
                if isLoading {
                    ProgressView("Loading website data...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visibleGroups.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text(searchText.isEmpty ? "No Stored Website Data" : "No Matching Websites")
                            .font(.headline)
                        Text(isPrivate
                             ? "No cookies or site data in this Private session."
                             : "Cookies and site data from regular tabs appear here. Private tabs never save data.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(visibleGroups) { group in
                            NavigationLink {
                                DomainCookiesDetailView(
                                    domain: group.domain,
                                    cookies: group.cookies,
                                    records: group.records,
                                    dataStore: dataStore,
                                    onChanged: {
                                        Task { await loadWebsiteData() }
                                    }
                                )
                            } label: {
                                HStack {
                                    Image(systemName: group.heavyLabels.isEmpty ? "globe" : "externaldrive.fill")
                                        .foregroundColor(group.heavyLabels.isEmpty ? .blue : .orange)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.domain)
                                            .font(.body.weight(.medium))
                                        Text(group.summaryText)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    Task { await deleteGroup(group) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Cookies & Site Data")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Filter websites")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await loadWebsiteData() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Menu {
                            Picker("Sort By", selection: $sortOrder) {
                                ForEach(CookieSortOrder.allCases) { order in
                                    Text(order.title).tag(order.rawValue)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down.circle")
                        }
                        .accessibilityLabel("Sort Websites")
                        if !embedded {
                            Button("Done") { dismiss() }
                        }
                    }
                }
            }
            .task {
                await loadWebsiteData()
            }
        }
    }

    private func loadWebsiteData() async {
        isLoading = true

        let allCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            dataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }

        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let allRecords: [WKWebsiteDataRecord] = await withCheckedContinuation { continuation in
            dataStore.fetchDataRecords(ofTypes: types) { records in
                continuation.resume(returning: records)
            }
        }

        var cookiesByDomain: [String: [HTTPCookie]] = [:]
        for cookie in allCookies {
            let d = normalizedWebsiteDomain(cookie.domain)
            cookiesByDomain[d, default: []].append(cookie)
        }

        var recordsByDomain: [String: [WKWebsiteDataRecord]] = [:]
        for record in allRecords {
            let d = normalizedWebsiteDomain(record.displayName)
            recordsByDomain[d, default: []].append(record)
        }

        let allDomains = Set(cookiesByDomain.keys).union(recordsByDomain.keys)
        groups = allDomains.map { domain in
            WebsiteDataGroup(
                domain: domain,
                cookies: (cookiesByDomain[domain] ?? []).sorted { $0.name < $1.name },
                records: recordsByDomain[domain] ?? []
            )
        }
        .sorted { $0.domain.localizedCaseInsensitiveCompare($1.domain) == .orderedAscending }

        isLoading = false
    }

    private func deleteGroup(_ group: WebsiteDataGroup) async {
        for cookie in group.cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                dataStore.httpCookieStore.delete(cookie) {
                    continuation.resume()
                }
            }
        }
        GoogleDarkTheme.clearCache(for: dataStore)
        if !group.records.isEmpty {
            let types = WKWebsiteDataStore.allWebsiteDataTypes()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                dataStore.removeData(ofTypes: types, for: group.records) {
                    continuation.resume()
                }
            }
        }
        await loadWebsiteData()
    }
}

/// Shows and deletes individual cookies and WebKit site data for a single website domain.
private struct DomainCookiesDetailView: View {
    let domain: String
    @State var cookies: [HTTPCookie]
    @State var records: [WKWebsiteDataRecord]
    let dataStore: WKWebsiteDataStore
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Button(role: .destructive) {
                    Task {
                        await deleteAllForDomain()
                        dismiss()
                    }
                } label: {
                    Label("Delete All Cookies & Site Data for \(domain)", systemImage: "trash.fill")
                }
            }

            if !cookies.isEmpty {
                Section("Cookies (\(cookies.count))") {
                    // Cookie names are not unique (same name on different paths/domains), so key on all three.
                    ForEach(cookies, id: \.agIdentity) { cookie in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(cookie.name)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if cookie.isSecure {
                                    badge("Secure", color: .green)
                                }
                                if cookie.isHTTPOnly {
                                    badge("HttpOnly", color: .orange)
                                }
                            }

                            Text(cookie.value)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(2)

                            HStack(spacing: 12) {
                                Text("Path: \(cookie.path)")
                                if let exp = cookie.expiresDate {
                                    Text("Expires: \(exp.formatted(date: .abbreviated, time: .shortened))")
                                } else {
                                    Text("Session")
                                }
                            }
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await deleteSingleCookie(cookie) }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            if !records.isEmpty {
                Section("Stored Data Types") {
                    ForEach(Array(records.enumerated()), id: \.offset) { _, rec in
                        Text(rec.dataTypes.map { $0.replacingOccurrences(of: "WKWebsiteDataType", with: "") }.sorted().joined(separator: ", "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle(domain)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.2))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private func deleteSingleCookie(_ cookie: HTTPCookie) async {
        let store = dataStore.httpCookieStore
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.delete(cookie) {
                continuation.resume()
            }
        }
        cookies.removeAll { $0.name == cookie.name && $0.path == cookie.path && $0.domain == cookie.domain }
        onChanged()
    }

    private func deleteAllForDomain() async {
        for cookie in cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                dataStore.httpCookieStore.delete(cookie) {
                    continuation.resume()
                }
            }
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let currentRecords: [WKWebsiteDataRecord] = await withCheckedContinuation { continuation in
            dataStore.fetchDataRecords(ofTypes: types) { recs in
                continuation.resume(returning: recs)
            }
        }
        // Delete only the records of this exact site: substring matching also wiped subdomains and look-alike sites
        // (e.g. "example.com" matched "notexample.com").
        let targetDomain = normalizedWebsiteDomain(domain)
        let matching = currentRecords.filter {
            normalizedWebsiteDomain($0.displayName) == targetDomain
        }
        if !matching.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                dataStore.removeData(ofTypes: types, for: matching) {
                    continuation.resume()
                }
            }
        }
        GoogleDarkTheme.clearCache(for: dataStore)
        cookies.removeAll()
        records.removeAll()
        onChanged()
    }
}

extension HTTPCookie {
    /// Stable identity for SwiftUI lists: a cookie is unique by name + domain + path.
    var agIdentity: String { "\(name)|\(domain)|\(path)" }
}
