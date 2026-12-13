import Foundation
import WebKit

/// Represents an installed Tampermonkey-compatible userscript.
struct UserscriptItem: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var matchPattern: String
    var runAt: String // "document-start" or "document-end"
    var code: String
    var sourceURL: String?
    var isEnabled: Bool
}

/// Manages Tampermonkey-style userscripts, Greasy Fork URL installs, and WKUserScript wrapping.
@MainActor
final class UserscriptManager: ObservableObject {
    @Published var scripts: [UserscriptItem] = [] {
        didSet {
            cachedWKUserScripts = nil
            guard !isRestoring else { return }
            saveScripts()
            scheduleChangeNotification()
        }
    }

    /// True while `loadScripts()` assigns the saved list. Launch then neither writes it back nor fires
    /// `onScriptsChanged` (which re-attached every tab's rule lists and scripts during the first page load).
    private var isRestoring = false

    /// `buildWKUserScripts()` result, reused until the script list changes (wrapping parses every header).
    private var cachedWKUserScripts: [WKUserScript]?

    /// Fired (debounced) after the script list changes so open tabs can re-inject.
    var onScriptsChanged: (() -> Void)?
    private var changeNotificationTask: Task<Void, Never>?

    /// Coalesces rapid edits (e.g. typing in the script editor) into a single re-injection pass.
    private func scheduleChangeNotification() {
        changeNotificationTask?.cancel()
        changeNotificationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.onScriptsChanged?()
        }
    }

    private static let storageKey = "ag_userscripts_v1"

    init() {
        loadScripts()
    }

    func buildWKUserScripts() -> [WKUserScript] {
        if let cachedWKUserScripts { return cachedWKUserScripts }
        let built: [WKUserScript] = scripts.filter(\.isEnabled).map { item in
            let wrappedSource = Self.wrapUserscript(item)
            let injectionTime: WKUserScriptInjectionTime =
                (item.runAt.lowercased() == "document-start") ? .atDocumentStart : .atDocumentEnd
            return WKUserScript(source: wrappedSource, injectionTime: injectionTime, forMainFrameOnly: false)
        }
        cachedWKUserScripts = built
        return built
    }

    func installFromURL(_ rawURL: String) async throws -> UserscriptItem {
        let resolvedURL = Self.resolveGreasyForkURL(rawURL)
        guard let url = URL(string: resolvedURL) else {
            throw NSError(domain: "Prisim", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid script URL."])
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await PrivacyNetwork.session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "Prisim", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."])
        }
        guard let code = String(data: data, encoding: .utf8), !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "Prisim", code: -2, userInfo: [NSLocalizedDescriptionKey: "Downloaded script was empty."])
        }

        let meta = Self.parseMetadata(from: code)
        let item = UserscriptItem(
            id: UUID(),
            name: meta.name ?? (url.lastPathComponent.isEmpty ? "Custom Script" : url.lastPathComponent),
            matchPattern: meta.match ?? "*://*/*",
            runAt: meta.runAt ?? "document-end",
            code: code,
            sourceURL: resolvedURL,
            isEnabled: true
        )
        scripts.append(item)
        return item
    }

    func addCustomScript(name: String, matchPattern: String, runAt: String, code: String) {
        let item = UserscriptItem(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Custom Script" : name,
            matchPattern: matchPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*://*/*" : matchPattern,
            runAt: runAt,
            code: code,
            sourceURL: nil,
            isEnabled: true
        )
        scripts.append(item)
    }

    func deleteScripts(at offsets: IndexSet) {
        scripts.remove(atOffsets: offsets)
    }

    // MARK: - Persistence & Seeding

    private func loadScripts() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([UserscriptItem].self, from: data) {
            isRestoring = true
            self.scripts = decoded
            isRestoring = false
        }
    }

    private func saveScripts() {
        if let data = try? JSONEncoder().encode(scripts) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    // MARK: - Metadata & Wrapper

    private static func resolveGreasyForkURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Convert https://greasyfork.org/en/scripts/604170-slug -> .../code/script.user.js
        if trimmed.contains("greasyfork.org") && !trimmed.hasSuffix(".user.js") {
            if let range = trimmed.range(of: #"/scripts/(\d+)"#, options: .regularExpression) {
                let idPart = trimmed[range].replacingOccurrences(of: "/scripts/", with: "")
                return "https://greasyfork.org/scripts/\(idPart)/code/script.user.js"
            }
        }
        return trimmed
    }

    private static func parseMetadata(from code: String) -> (name: String?, match: String?, runAt: String?) {
        let meta = parseFullMetadata(from: code)
        return (meta.name, meta.matches.first ?? meta.includes.first, meta.runAt)
    }

    struct ScriptMetadata {
        var name: String?
        var runAt: String?
        var matches: [String] = []
        var includes: [String] = []
        var excludes: [String] = []
    }

    /// Parses the `// ==UserScript==` header, collecting every @match / @include / @exclude line.
    static func parseFullMetadata(from code: String) -> ScriptMetadata {
        var meta = ScriptMetadata()
        for line in code.prefix(8000).components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("==/UserScript==") { break }
            guard trimmed.hasPrefix("//") else { continue }
            let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@") else { continue }
            let parts = body.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let keyPart = parts.first else { continue }
            let key = String(keyPart)
            let value = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            guard !value.isEmpty else { continue }
            switch key {
            case "@name": if meta.name == nil { meta.name = value }
            case "@run-at": if meta.runAt == nil { meta.runAt = value }
            case "@match": meta.matches.append(value)
            case "@include": meta.includes.append(value)
            case "@exclude", "@exclude-match": meta.excludes.append(value)
            default: break
            }
        }
        return meta
    }

    /// Resolves the effective include/exclude patterns for an installed script.
    /// If the user edited the match pattern in the editor, that pattern wins over the header's @match/@include list.
    static func effectivePatterns(for item: UserscriptItem) -> (includes: [String], excludes: [String]) {
        let meta = parseFullMetadata(from: item.code)
        let headerPatterns = meta.matches + meta.includes
        let userPatterns = item.matchPattern
            .components(separatedBy: CharacterSet(charactersIn: "\n,"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let includes: [String]
        if headerPatterns.isEmpty || !headerPatterns.contains(item.matchPattern.trimmingCharacters(in: .whitespaces)) {
            includes = userPatterns.isEmpty ? ["*://*/*"] : userPatterns
        } else {
            includes = headerPatterns
        }
        return (includes, meta.excludes)
    }

    private static func jsonArray(_ values: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

    /// Wraps a userscript so it only runs on URLs matching its @match/@include patterns (and not @exclude),
    /// with lightweight GM_* polyfills.
    private static func wrapUserscript(_ item: UserscriptItem) -> String {
        let patterns = effectivePatterns(for: item)
        let header = "(function() {\n"
            + "const __agIncludes = \(jsonArray(patterns.includes));\n"
            + "const __agExcludes = \(jsonArray(patterns.excludes));\n"
            + "const __agScriptName = \(jsonArray([item.name]))[0];\n"
        return header + urlMatcherJS + """

            const __agHref = window.location.href;
            if (!__agIncludes.some(function(p) { return __agMatchURL(__agHref, p); })) return;
            if (__agExcludes.some(function(p) { return __agMatchURL(__agHref, p); })) return;

            // Lightweight Tampermonkey GM_* polyfills
            const unsafeWindow = window;
            const GM_info = { script: { name: __agScriptName } };
            function GM_addStyle(css) {
                const s = document.createElement('style');
                s.textContent = css;
                (document.head || document.documentElement).appendChild(s);
                return s;
            }
            function GM_getValue(key, defVal) {
                try {
                    const raw = localStorage.getItem('__ag_gm_' + __agScriptName + '_' + key);
                    return raw !== null ? JSON.parse(raw) : defVal;
                } catch (e) { return defVal; }
            }
            function GM_setValue(key, val) {
                try { localStorage.setItem('__ag_gm_' + __agScriptName + '_' + key, JSON.stringify(val)); } catch (e) {}
            }
            function GM_deleteValue(key) {
                try { localStorage.removeItem('__ag_gm_' + __agScriptName + '_' + key); } catch (e) {}
            }

            try {

            """ + item.code + """

            } catch (err) {
                console.error('[Userscript: ' + __agScriptName + ']', err);
            }
        })();
        """
    }

    /// Implements Chrome/Tampermonkey match-pattern semantics (`scheme://host/path`, `*.domain`, `<all_urls>`),
    /// plain `*` globs for @include, and `/regex/flags` patterns.
    private static let urlMatcherJS: String = #"""
    function __agGlobToRe(g) {
        return new RegExp('^' + g.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$', 'i');
    }
    function __agMatchURL(url, p) {
        if (!p) return false;
        p = String(p).trim();
        if (p === '*' || p === '<all_urls>') return /^(https?|file|ftp):/i.test(url);
        if (p.length > 2 && p[0] === '/' && p.lastIndexOf('/') > 0) {
            try {
                const i = p.lastIndexOf('/');
                return new RegExp(p.slice(1, i), p.slice(i + 1)).test(url);
            } catch (e) { return false; }
        }
        const m = p.match(/^(\*|[a-z][a-z0-9+.\-]*):\/\/([^\/]*)(\/.*)?$/i);
        if (!m) {
            try { return __agGlobToRe(p).test(url); } catch (e) { return false; }
        }
        let u;
        try { u = new URL(url); } catch (e) { return false; }
        const scheme = m[1].toLowerCase();
        const host = m[2].toLowerCase();
        const path = m[3] || '/*';
        const us = u.protocol.slice(0, -1).toLowerCase();
        if (scheme === '*' ? !(us === 'http' || us === 'https') : scheme !== us) return false;
        const uh = (host.indexOf(':') >= 0 ? u.host : u.hostname).toLowerCase();
        if (host && host !== '*') {
            if (host.indexOf('*.') === 0) {
                const base = host.slice(2);
                if (!(uh === base || uh.endsWith('.' + base))) return false;
            } else if (host.indexOf('*') >= 0) {
                if (!__agGlobToRe(host).test(uh)) return false;
            } else if (uh !== host) {
                return false;
            }
        }
        try { return __agGlobToRe(path).test(u.pathname + u.search); } catch (e) { return false; }
    }

    """#
}
