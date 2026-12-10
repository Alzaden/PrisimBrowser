import Foundation

// MARK: - Private Browsing search engine

extension SearchEngine {
    /// Settings → Search & Autocomplete → Private Search Engine (`ag_privateSearchEngine`). Empty means "same as
    /// the regular engine"; never set means DuckDuckGo.
    static let privateStorageKey = "ag_privateSearchEngine"
    static let privateDefaultEngine: SearchEngine = .duckDuckGo

    static var currentPrivate: SearchEngine {
        guard let raw = UserDefaults.standard.string(forKey: privateStorageKey) else { return privateDefaultEngine }
        return SearchEngine(rawValue: raw) ?? current
    }

    static func current(isPrivate: Bool) -> SearchEngine {
        isPrivate ? currentPrivate : current
    }
}

// MARK: - Custom search engines & !bangs

/// A search shortcut: built-in `!bang` or a user-defined engine (`urlTemplate` contains `%s`).
struct CustomSearchEngine: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    /// Typed before the query, with or without `!` (`yt cats`, `!yt cats`).
    var trigger: String
    var urlTemplate: String

    var normalizedTrigger: String {
        var t = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while t.hasPrefix("!") { t.removeFirst() }
        return t
    }

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !normalizedTrigger.isEmpty && !normalizedTrigger.contains(" ")
            && SearchShortcuts.isValidTemplate(urlTemplate)
    }
}

/// Built-in bangs plus the user's custom engines, and the address-bar resolution that uses them.
@MainActor
final class SearchShortcuts: ObservableObject {
    static let shared = SearchShortcuts()
    private static let storageKey = "ag_customSearchEngines"

    static let builtInBangs: [CustomSearchEngine] = [
        CustomSearchEngine(name: "Google", trigger: "g", urlTemplate: "https://www.google.com/search?q=%s"),
        CustomSearchEngine(name: "Wikipedia", trigger: "w", urlTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s"),
        CustomSearchEngine(name: "GitHub", trigger: "gh", urlTemplate: "https://github.com/search?q=%s"),
        CustomSearchEngine(name: "Reddit", trigger: "r", urlTemplate: "https://www.reddit.com/search/?q=%s"),
        CustomSearchEngine(name: "YouTube", trigger: "yt", urlTemplate: "https://www.youtube.com/results?search_query=%s"),
        CustomSearchEngine(name: "DuckDuckGo", trigger: "ddg", urlTemplate: "https://duckduckgo.com/?q=%s"),
        CustomSearchEngine(name: "Amazon", trigger: "a", urlTemplate: "https://www.amazon.com/s?k=%s"),
        CustomSearchEngine(name: "Kagi", trigger: "k", urlTemplate: "https://kagi.com/search?q=%s"),
        CustomSearchEngine(name: "Stack Overflow", trigger: "so", urlTemplate: "https://stackoverflow.com/search?q=%s"),
        CustomSearchEngine(name: "MDN Web Docs", trigger: "mdn", urlTemplate: "https://developer.mozilla.org/en-US/search?q=%s"),
    ]

    @Published private(set) var customEngines: [CustomSearchEngine] {
        didSet {
            if let data = try? JSONEncoder().encode(customEngines) {
                UserDefaults.standard.set(data, forKey: Self.storageKey)
            }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([CustomSearchEngine].self, from: data) {
            customEngines = decoded
        } else {
            customEngines = []
        }
    }

    func add(_ engine: CustomSearchEngine) {
        guard engine.isValid else { return }
        customEngines.removeAll { $0.normalizedTrigger == engine.normalizedTrigger }
        customEngines.append(engine)
    }

    func update(_ engine: CustomSearchEngine) {
        guard engine.isValid, let index = customEngines.firstIndex(where: { $0.id == engine.id }) else { return }
        customEngines[index] = engine
    }

    func delete(at offsets: IndexSet) {
        customEngines.remove(atOffsets: offsets)
    }

    nonisolated static func isValidTemplate(_ template: String) -> Bool {
        let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.contains("%s"),
              let url = URL(string: t.replacingOccurrences(of: "%s", with: "test")),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return false }
        return true
    }

    /// Custom engines first, so a user's trigger overrides a built-in bang with the same name.
    private func engine(forTrigger trigger: String) -> CustomSearchEngine? {
        let t = trigger.lowercased()
        return customEngines.first { $0.normalizedTrigger == t } ?? Self.builtInBangs.first { $0.normalizedTrigger == t }
    }

    /// The URL for an address-bar entry that uses a shortcut, or nil for a plain search / address.
    /// - `!w swift`, `swift !w` (bang anywhere as the first or last word) → that engine.
    /// - `yt cats` → a custom engine whose trigger is `yt` (custom engines only, so plain words never turn into bangs).
    /// - `!gh` alone → the engine's home page.
    func resolve(_ input: String) -> URL? {
        let words = input.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return nil }

        var bangEngine: CustomSearchEngine?
        var queryWords = words
        if first.hasPrefix("!"), first.count > 1, let engine = engine(forTrigger: String(first.dropFirst())) {
            bangEngine = engine
            queryWords.removeFirst()
        } else if words.count > 1, let last = words.last, last.hasPrefix("!"), last.count > 1,
                  let engine = engine(forTrigger: String(last.dropFirst())) {
            bangEngine = engine
            queryWords.removeLast()
        } else if words.count > 1,
                  let engine = customEngines.first(where: { $0.normalizedTrigger == first.lowercased() }) {
            bangEngine = engine
            queryWords.removeFirst()
        }
        guard let engine = bangEngine else { return nil }
        let query = queryWords.joined(separator: " ")
        if query.isEmpty { return Self.homePage(of: engine.urlTemplate) }
        return Self.url(from: engine.urlTemplate, query: query)
    }

    nonisolated static func url(from template: String, query: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#/")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        return URL(string: template.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%s", with: encoded))
    }

    nonisolated private static func homePage(of template: String) -> URL? {
        guard let sample = URL(string: template.replacingOccurrences(of: "%s", with: "")),
              let scheme = sample.scheme, let host = sample.host else { return nil }
        return URL(string: "\(scheme)://\(host)/")
    }
}

// MARK: - Address-bar autocomplete

/// Granular autocomplete switches (Settings → Search & Autocomplete).
enum AutocompletePrefs {
    static let topHitsKey = "ag_autocompleteTopHits"
    static let searchSuggestionsKey = "ag_autocompleteSearchSuggestions"
    static let bookmarksHistoryKey = "ag_autocompleteBookmarksHistory"
    static let openTabsKey = "ag_autocompleteOpenTabs"

    static let topHitsDefault = true
    /// Off by default: suggestions send each keystroke to the search provider.
    static let searchSuggestionsDefault = false
    static let bookmarksHistoryDefault = true
    static let openTabsDefault = true
}

/// Live search suggestions, fetched on `PrivacyNetwork.session` (no cookies, no cache) from the provider that matches
/// the search engine: Google, Kagi or DuckDuckGo (the fallback for every other engine).
enum SearchSuggestionService {
    enum Provider {
        case google, duckDuckGo, kagi

        init(engine: SearchEngine) {
            switch engine {
            case .google: self = .google
            case .kagi: self = .kagi
            default: self = .duckDuckGo
            }
        }

        var title: String {
            switch self {
            case .google: return "Google"
            case .duckDuckGo: return "DuckDuckGo"
            case .kagi: return "Kagi"
            }
        }

        func requestURL(for query: String) -> URL? {
            var components: URLComponents?
            switch self {
            case .google:
                components = URLComponents(string: "https://www.google.com/complete/search")
                components?.queryItems = [URLQueryItem(name: "client", value: "firefox"), URLQueryItem(name: "q", value: query)]
            case .duckDuckGo:
                components = URLComponents(string: "https://duckduckgo.com/ac/")
                components?.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "type", value: "list")]
            case .kagi:
                components = URLComponents(string: "https://kagi.com/api/autosuggest")
                components?.queryItems = [URLQueryItem(name: "q", value: query)]
            }
            // `queryItems` leaves "+" as is, which servers read as a space: suggestions for "c++" were for "c".
            let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            components?.percentEncodedQuery = query
            return components?.url
        }
    }

    static let debounceNanoseconds: UInt64 = 180_000_000
    static let maxResults = 5

    /// Throws `CancellationError` when the calling task is cancelled (a newer keystroke).
    static func fetch(_ query: String, engine: SearchEngine) async throws -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200,
              let url = Provider(engine: engine).requestURL(for: trimmed) else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await PrivacyNetwork.session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return [] }
        return parse(data, query: trimmed)
    }

    /// OpenSearch `["q", ["a", "b"]]` (Google, Kagi, DuckDuckGo `type=list`) or DuckDuckGo's `[{"phrase": "a"}]`.
    static func parse(_ data: Data, query: String) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var results: [String] = []
        if let array = json as? [Any] {
            if array.count > 1, let list = array[1] as? [Any] {
                results = list.compactMap { $0 as? String }
            } else {
                results = array.compactMap { ($0 as? [String: Any])?["phrase"] as? String }
            }
        }
        var seen = Set<String>()
        return results
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.lowercased() != query.lowercased() && seen.insert($0.lowercased()).inserted }
            .prefix(maxResults)
            .map { $0 }
    }
}
