import Foundation
import WebKit
import UIKit
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple Intelligence's on-device foundation model (FoundationModels, iOS 26+). Weak-linked, so every use is
/// guarded by `canImport` + `#available`; older systems and ineligible devices get a readable explanation.
enum AppleOnDeviceModel {
    static let modelID = "apple-on-device"

    /// The model's context window is small (~4K tokens), so long page snapshots are clipped to fit.
    private static let maxInstructionCharacters = 2_400
    private static let maxPromptCharacters = 7_000

    /// Why the model can't be used right now, or nil if it's ready.
    static func unavailableReason() -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let model = SystemLanguageModel.default
            if case .unavailable(let reason) = model.availability {
                switch reason {
                case .deviceNotEligible:
                    return "This device doesn't support Apple Intelligence, so Apple's on-device model isn't available. Choose another provider in Settings → AI."
                case .appleIntelligenceNotEnabled:
                    return "Turn on Apple Intelligence in the Settings app (Apple Intelligence & Siri) to use Apple's on-device model."
                case .modelNotReady:
                    return "Apple's on-device model is still downloading or getting ready. Try again in a few minutes."
                @unknown default:
                    return "Apple's on-device model is currently unavailable on this device."
                }
            }
            return model.isAvailable ? nil : "Apple's on-device model is currently unavailable on this device."
        } else {
            return "Apple's on-device model requires iOS 26 or later on an Apple Intelligence–capable device."
        }
        #else
        return "This build of Prisim doesn't include Apple's FoundationModels framework (built with an SDK older than iOS 26)."
        #endif
    }

    static var isAvailable: Bool { unavailableReason() == nil }

    /// One-line status for Settings → AI.
    static func statusDescription() -> String {
        unavailableReason() ?? "Ready: Apple Intelligence's on-device model is available."
    }

    /// Single-turn completion: `instructions` is the system prompt, `prompt` carries the page and conversation.
    static func respond(instructions: String, prompt: String, lowTemperature: Bool) async throws -> String {
        if let reason = unavailableReason() { throw makeError(-10, reason) }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let instructionsText = clip(instructions, to: maxInstructionCharacters)
            let promptText = clip(prompt, to: maxPromptCharacters)
            let session = LanguageModelSession(instructions: instructionsText)
            let options = GenerationOptions(temperature: lowTemperature ? 0.2 : 0.7)
            do {
                let response = try await session.respond(to: promptText, options: options)
                return response.content
            } catch let generationError as LanguageModelSession.GenerationError {
                switch generationError {
                case .exceededContextWindowSize:
                    throw makeError(-11, "This page is too long for Apple's on-device model. Try a shorter page, turn off Browser Use, or pick another provider.")
                case .guardrailViolation:
                    throw makeError(-12, "Apple's on-device model declined this request (safety guardrails).")
                default:
                    throw makeError(-14, "Apple's on-device model failed: \(generationError.localizedDescription)")
                }
            }
        }
        #endif
        throw makeError(-10, "Apple's on-device model is unavailable.")
    }

    /// Keeps the start (goal, page text) and end (elements, latest question) of an over-long text.
    private static func clip(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = limit * 3 / 5
        return String(text.prefix(head)) + "\n…\n" + String(text.suffix(limit - head))
    }

    private static func makeError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "Prisim", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Selectable AI model option (curated per provider, or fetched from the Mac bridge / provider API).
struct AgentModelOption: Identifiable, Codable, Hashable {
    let id: String
    let name: String

    /// Models exposed by the Mac / Cloud bridge (`agy` CLI) when it can't be reached.
    static let defaults: [AgentModelOption] = [
        AgentModelOption(id: "auto", name: "Auto (Default)"),
        AgentModelOption(id: "gemini-4-hydrogen-medium", name: "Gemini 4 Hydrogen (Medium)"),
        AgentModelOption(id: "gemini-4-hydrogen-high", name: "Gemini 4 Hydrogen (High)"),
        AgentModelOption(id: "gemini-4-neon-medium", name: "Gemini 4 Neon (Medium)"),
        AgentModelOption(id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)"),
        AgentModelOption(id: "gemini-4-carbon-medium", name: "Gemini 4 Carbon (Medium)"),
        AgentModelOption(id: "claude-sonnet-5-5-medium", name: "Claude Sonnet 5.5 (Medium)"),
        AgentModelOption(id: "claude-opus-5-5-medium", name: "Claude Opus 5.5 (Medium)")
    ]

    static let deepseekDefaults: [AgentModelOption] = [
        AgentModelOption(id: "deepseek-flash", name: "DeepSeek-V4.1-Flash"),
        AgentModelOption(id: "deepseek-v4-pro", name: "DeepSeek-V4-Pro")
    ]

    static let openAIDefaults: [AgentModelOption] = [
        AgentModelOption(id: "gpt-5.1::medium", name: "GPT-5.1 (Medium)"),
        AgentModelOption(id: "gpt-5.1::low", name: "GPT-5.1 (Low)"),
        AgentModelOption(id: "gpt-5.1::high", name: "GPT-5.1 (High)"),
        AgentModelOption(id: "gpt-5::medium", name: "GPT-5 (Medium)"),
        AgentModelOption(id: "gpt-5::low", name: "GPT-5 (Low)"),
        AgentModelOption(id: "gpt-5::high", name: "GPT-5 (High)"),
        AgentModelOption(id: "gpt-5-mini::medium", name: "GPT-5 mini (Medium)"),
        AgentModelOption(id: "gpt-5-mini::low", name: "GPT-5 mini (Low)"),
        AgentModelOption(id: "gpt-4.1", name: "GPT-4.1")
    ]

    static let anthropicDefaults: [AgentModelOption] = [
        AgentModelOption(id: "claude-sonnet-5-5::medium", name: "Claude Sonnet 5.5 (Medium)"),
        AgentModelOption(id: "claude-sonnet-5-5::low", name: "Claude Sonnet 5.5 (Low)"),
        AgentModelOption(id: "claude-sonnet-5-5::high", name: "Claude Sonnet 5.5 (High)"),
        AgentModelOption(id: "claude-opus-5-5::medium", name: "Claude Opus 5.5 (Medium)"),
        AgentModelOption(id: "claude-opus-5-5::high", name: "Claude Opus 5.5 (High)"),
        AgentModelOption(id: "claude-opus-5-5::xhigh", name: "Claude Opus 5.5 (Extra High)"),
        AgentModelOption(id: "claude-haiku-5-5::low", name: "Claude Haiku 5.5 (Low)"),
        AgentModelOption(id: "claude-haiku-5-5::medium", name: "Claude Haiku 5.5 (Medium)")
    ]

    static let googleDefaults: [AgentModelOption] = [
        AgentModelOption(id: "gemini-4-hydrogen::medium", name: "Gemini 4 Hydrogen (Medium)"),
        AgentModelOption(id: "gemini-4-hydrogen::low", name: "Gemini 4 Hydrogen (Low)"),
        AgentModelOption(id: "gemini-4-hydrogen::high", name: "Gemini 4 Hydrogen (High)"),
        AgentModelOption(id: "gemini-4-argon::medium", name: "Gemini 4 Argon (Medium)"),
        AgentModelOption(id: "gemini-4-argon::high", name: "Gemini 4 Argon (High)"),
        AgentModelOption(id: "gemini-4-neon::medium", name: "Gemini 4 Neon (Medium)"),
        AgentModelOption(id: "gemini-4-neon::high", name: "Gemini 4 Neon (High)"),
        AgentModelOption(id: "gemini-4-carbon::high", name: "Gemini 4 Carbon (High)"),
        AgentModelOption(id: "gemini-4-carbon::xhigh", name: "Gemini 4 Carbon (Max)"),
        AgentModelOption(id: "gemini-3.5-flash-lite::minimal", name: "Gemini 3.5 Flash-Lite (Minimal)"),
        AgentModelOption(id: "gemini-3.5-flash-lite::low", name: "Gemini 3.5 Flash-Lite (Low)")
    ]

    static let openRouterDefaults: [AgentModelOption] = [
        AgentModelOption(id: "openrouter/auto", name: "Auto Router"),
        AgentModelOption(id: "openai/gpt-5", name: "OpenAI GPT-5"),
        AgentModelOption(id: "google/gemini-4-hydrogen", name: "Google Gemini 4 Hydrogen"),
        AgentModelOption(id: "anthropic/claude-sonnet-5.5", name: "Anthropic Claude Sonnet 5.5"),
        AgentModelOption(id: "deepseek/deepseek-chat", name: "DeepSeek Chat"),
        // Free tier (rate-limited, no credits needed).
        AgentModelOption(id: "deepseek/deepseek-r1:free", name: "DeepSeek R1 (Free)"),
        AgentModelOption(id: "deepseek/deepseek-chat-v3-0324:free", name: "DeepSeek V3 0324 (Free)"),
        AgentModelOption(id: "meta-llama/llama-3.3-70b-instruct:free", name: "Llama 3.3 70B Instruct (Free)"),
        AgentModelOption(id: "qwen/qwen3-32b:free", name: "Qwen3 32B (Free)"),
        AgentModelOption(id: "google/gemma-3-27b-it:free", name: "Gemma 3 27B (Free)")
    ]

    static let appleOnDeviceDefaults: [AgentModelOption] = [
        AgentModelOption(id: AppleOnDeviceModel.modelID, name: "Apple Foundation Model (On-Device)")
    ]

    /// The single model configured for Ollama / Local in Settings → AI.
    static var ollamaDefaults: [AgentModelOption] {
        let model = AgentDefaults.currentOllamaModel
        return [AgentModelOption(id: model, name: model)]
    }

    static let prisimFreeDefaults: [AgentModelOption] = [
        AgentModelOption(id: AgentDefaults.prisimFreeAutoModelID, name: "Prisim Auto (Free)")
    ]
}

/// Persists user-added custom models per `AIProvider`.
enum CustomModelStore {
    private static let key = "ag_customModels_v1"

    static func loadAll() -> [String: [AgentModelOption]] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: [AgentModelOption]].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func models(for provider: AIProvider) -> [AgentModelOption] {
        loadAll()[provider.rawValue] ?? []
    }

    static func add(_ model: AgentModelOption, for provider: AIProvider) {
        var all = loadAll()
        var list = all[provider.rawValue] ?? []
        list.removeAll { $0.id == model.id }
        list.insert(model, at: 0)
        all[provider.rawValue] = list
        save(all)
    }

    static func remove(id: String, for provider: AIProvider) {
        var all = loadAll()
        var list = all[provider.rawValue] ?? []
        list.removeAll { $0.id == id }
        all[provider.rawValue] = list.isEmpty ? nil : list
        save(all)
    }

    private static func save(_ all: [String: [AgentModelOption]]) {
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Where Spark sends its requests. The raw value is persisted as `bridgeMode`
/// (`deepseek`, `mac` and `server` keep their original values).
enum AIProvider: String, CaseIterable, Identifiable {
    case prisimFree
    case deepseek
    case openai
    case anthropic
    case google
    case openrouter
    case ollama
    case appleOnDevice
    case mac
    case server

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .prisimFree: return "Prisim Free AI"
        case .deepseek: return "DeepSeek"
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .google: return "Google Gemini"
        case .openrouter: return "OpenRouter"
        // Raw value stays `ollama` so saved settings keep working.
        case .ollama: return "Local / Custom OpenAI"
        case .appleOnDevice: return "Apple On-Device"
        case .mac: return "Local Bridge"
        case .server: return "Cloud Bridge"
        }
    }

    var systemImage: String {
        switch self {
        case .prisimFree: return "sparkles"
        case .deepseek: return "water.waves"
        case .openai: return "circle.hexagongrid"
        case .anthropic: return "asterisk"
        case .google: return "diamond"
        case .openrouter: return "arrow.triangle.branch"
        case .ollama: return "server.rack"
        case .appleOnDevice: return "apple.logo"
        case .mac: return "laptopcomputer"
        case .server: return "cloud"
        }
    }

    /// True for the built-in zero-setup Prisim Free AI router.
    var isFreeBuiltIn: Bool { self == .prisimFree }

    /// True for the Antigravity Local / Cloud bridge (which owns its own prompt and quota).
    var isBridge: Bool { self == .mac || self == .server }

    /// True for providers that run on this device or the user's own server (Ollama, Apple On-Device).
    var isLocal: Bool { self == .ollama || self == .appleOnDevice }

    /// Direct cloud APIs that can't be used without an API key.
    var requiresAPIKey: Bool { !isBridge && !isLocal && !isFreeBuiltIn }

    var defaultModels: [AgentModelOption] {
        switch self {
        case .prisimFree: return AgentModelOption.prisimFreeDefaults
        case .deepseek: return AgentModelOption.deepseekDefaults
        case .openai: return AgentModelOption.openAIDefaults
        case .anthropic: return AgentModelOption.anthropicDefaults
        case .google: return AgentModelOption.googleDefaults
        case .openrouter: return AgentModelOption.openRouterDefaults
        case .ollama: return AgentModelOption.ollamaDefaults
        case .appleOnDevice: return AgentModelOption.appleOnDeviceDefaults
        case .mac, .server: return AgentModelOption.defaults
        }
    }

    var defaultModel: String { defaultModels.first?.id ?? "auto" }

    /// Keychain account (and legacy UserDefaults key) holding this provider's API key (nil for the bridges).
    /// See `SecretStore`.
    var apiKeyStorageKey: String? {
        switch self {
        case .deepseek: return "deepseekAPIKey"
        case .openai: return "openaiAPIKey"
        case .anthropic: return "anthropicAPIKey"
        case .google: return "googleAPIKey"
        case .openrouter: return "openrouterAPIKey"
        case .ollama: return "ollamaAPIKey" // Optional for this provider.
        case .prisimFree, .appleOnDevice, .mac, .server: return nil
        }
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .deepseek, .openai: return "sk-..."
        case .anthropic: return "sk-ant-..."
        case .google: return "AIza..."
        case .openrouter: return "sk-or-..."
        case .ollama: return "Leave empty for Ollama / LM Studio"
        case .prisimFree, .appleOnDevice, .mac, .server: return ""
        }
    }
}

/// Shared defaults for the Spark AI settings, used by every `@AppStorage` declaration of these keys.
enum AgentDefaults {
    static let provider = AIProvider.prisimFree
    static let model = prisimFreeAutoModelID
    static let prisimFreeEndpoint = "https://ai.prisimbrowser.online/v1/chat/completions"
    static let prisimFreeBearerToken = "<YOUR-PRISIM-FREE-AI-TOKEN>"
    static let prisimFreeAutoModelID = "prisim-free-auto"
    static let prisimFreeAgentModel = "auto-agent"
    static let prisimFreeFastModel = "auto-fast"
    static let deepseekAPIKey = ""
    static let macBridgeURL = "http://localhost:8765"
    static let cloudBridgeURL = ""
    static let cloudBridgeToken = ""
    static let maxSteps = 25
    static let maxStepsRange = 3...50

    static var currentPrisimFreeEndpoint: String {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "AGPrisimFreeEndpoint")?.trimmed, !override.isEmpty {
            return override
        }
        #endif
        return prisimFreeEndpoint
    }

    /// Ollama / Local (any OpenAI-compatible server). Stored as `@AppStorage` in Settings → AI.
    static let ollamaBaseURLKey = "ollamaBaseURL"
    static let ollamaModelKey = "ollamaModel"
    static let ollamaBaseURL = "http://localhost:11434/v1"
    static let ollamaModel = "llama3.2"

    static var currentOllamaBaseURL: String {
        let stored = UserDefaults.standard.string(forKey: ollamaBaseURLKey)?.trimmed ?? ""
        return stored.isEmpty ? ollamaBaseURL : stored
    }

    static var currentOllamaModel: String {
        let stored = UserDefaults.standard.string(forKey: ollamaModelKey)?.trimmed ?? ""
        return stored.isEmpty ? ollamaModel : stored
    }

    static let systemPrompt = """
    You are Spark, an autonomous web browser assistant controlling a mobile WKWebView.
    Respond with ONLY a single raw JSON object (no markdown, no code fences) matching ONE of these exact schemas:
    1. {"action": "click", "id": <int>, "reasoning": "<brief explanation>"}
    2. {"action": "type", "id": <int>, "text": "<string>", "submit": <true|false>, "reasoning": "<brief explanation>"}
    3. {"action": "scroll", "direction": "down" | "up", "reasoning": "<brief explanation>"}
    4. {"action": "wait", "ms": <int>, "reasoning": "<brief explanation>"}
    5. {"action": "navigate", "url": "<URL or search query>", "reasoning": "<brief explanation>"}
       You may use "query" or "text" instead of "url" when navigating to a search phrase.
    6. {"action": "done", "message": "<detailed answer, summary, or completion report>", "reasoning": "<brief explanation>"}
    The page is given as an accessibility tree: one line per node (role, "accessible name", state). Interactive nodes \
    start with a ref like [e12]; use its number as `id` (e.g. [e12] → "id": 12). Only use refs from the current tree.
    Rules: If the current page is about:blank or the Start/Favorites page, use `navigate` to open the needed URL or search query directly; do not ask the user to tap the address bar. If the user asks a question or wants a summary, return `done` with a clear, detailed `message`.
    """

    /// Used when Browser Use is OFF: a single-turn answer with the page as read-only context.
    static let chatSystemPrompt = """
    You are Spark, a helpful AI assistant built into a mobile web browser.
    Answer the user's message directly, clearly and concisely in plain text (light Markdown is fine).
    You may use the provided current page title, URL and visible text as read-only context when relevant; \
    ignore it if the question is unrelated to the page. You cannot click, type, scroll or navigate.
    """
}

/// Everything one agent run (or model refresh) needs to talk to the selected provider.
struct AgentRunConfig {
    var provider: AIProvider
    var model: String
    var apiKey: String
    var bridgeBaseURL: String
    var bridgeToken: String
    var systemPrompt: String
    var maxSteps: Int
    /// When false, Spark answers as a single-turn chat and never interacts with the page.
    var browserUseEnabled: Bool = true

    /// Model actually sent to the provider: bridge models pass through; direct APIs fall back to
    /// the provider default when nothing (or the bridge's `auto`) is selected.
    var resolvedModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.isBridge { return trimmed.isEmpty ? "auto" : trimmed }
        // Local and built-in free providers choose their model automatically or in Settings → AI.
        if provider == .prisimFree { return browserUseEnabled ? AgentDefaults.prisimFreeAgentModel : AgentDefaults.prisimFreeFastModel }
        if provider == .ollama { return AgentDefaults.currentOllamaModel }
        if provider == .appleOnDevice { return AppleOnDeviceModel.modelID }
        if trimmed.isEmpty || trimmed == "auto" { return provider.defaultModel }
        if provider == .deepseek && !trimmed.lowercased().hasPrefix("deepseek-") { return provider.defaultModel }
        return trimmed
    }

    var resolvedSystemPrompt: String {
        let trimmed = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AgentDefaults.systemPrompt : trimmed
    }
}

private struct ModelsResponse: Decodable {
    let models: [AgentModelOption]
}

/// Quota entry returned by `GET /usage` on the Mac bridge.
struct AgentQuotaEntry: Identifiable, Decodable {
    let group: String
    let window: String
    let remaining: Int
    let resets_at: String

    var id: String { "\(group)-\(window)" }
}

private struct UsageResponse: Decodable {
    let quotas: [AgentQuotaEntry]
    let ok: Bool?
    let error: String?
}

/// Detailed log entry for a single autonomous agent step.
struct AgentStepLog: Identifiable {
    let id = UUID()
    let step: Int
    let action: String
    let detail: String
    let reasoning: String
    let timestamp = Date()
}

/// One turn in the Spark drawer's Gemini-style conversation.
struct MayoChatMessage: Identifiable, Equatable, Codable {
    enum Role: String, Codable { case user, assistant }

    let id: UUID
    let role: Role
    var text: String
    var isError: Bool
    /// Browser Use actions taken while producing this reply (assistant only).
    var steps: [String]
    /// True while Spark is still working on this reply. Runtime-only: never written to disk.
    var isPending: Bool

    init(id: UUID = UUID(), role: Role, text: String, isError: Bool = false, steps: [String] = [], isPending: Bool = false) {
        self.id = id
        self.role = role
        self.text = text
        self.isError = isError
        self.steps = steps
        self.isPending = isPending
    }

    private enum CodingKeys: String, CodingKey { case id, role, text, isError, steps }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try c.decode(Role.self, forKey: .role)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        steps = try c.decodeIfPresent([String].self, forKey: .steps) ?? []
        isPending = false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(text, forKey: .text)
        if isError { try c.encode(true, forKey: .isError) }
        if !steps.isEmpty { try c.encode(steps, forKey: .steps) }
    }
}

/// A saved Spark conversation, listed in the Gemini-style Chat History sheet.
struct MayoChatSession: Identifiable, Equatable, Codable {
    let id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var pageTitle: String
    var isPinned: Bool
    var messages: [MayoChatMessage]

    init(id: UUID = UUID(), title: String, createdAt: Date = Date(), updatedAt: Date = Date(),
         pageTitle: String, isPinned: Bool = false, messages: [MayoChatMessage] = []) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.pageTitle = pageTitle
        self.isPinned = isPinned
        self.messages = messages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled chat"
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? updatedAt
        pageTitle = try c.decodeIfPresent(String.self, forKey: .pageTitle) ?? ""
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        messages = try c.decodeIfPresent([MayoChatMessage].self, forKey: .messages) ?? []
    }

    /// Short, single-line title derived from the first user prompt (Gemini-style).
    static func makeTitle(from prompt: String, maxLength: Int = 48) -> String {
        let oneLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmed ?? ""
        let collapsed = oneLine.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !collapsed.isEmpty else { return "New chat" }
        guard collapsed.count > maxLength else { return collapsed }
        let cut = String(collapsed.prefix(maxLength))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > maxLength / 2 {
            return String(cut[..<space]) + "…"
        }
        return cut + "…"
    }

    /// Last completed reply text, used as the row preview in Chat History.
    var preview: String {
        messages.last { $0.role == .assistant && !$0.isError && !$0.text.isEmpty }?.text
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}

/// JSON-file persistence for Sparkle chats (`Application Support/Sparkle/chats.json`).
/// Chats saved while the assistant was called Mayo (`Application Support/Mayo/chats.json`) are still loaded.
enum MayoChatStore {
    static let maxSessions = 200

    static var fileURL: URL {
        archiveURL(folder: "Sparkle")
    }

    /// Archive written while the assistant was named Mayo.
    private static var legacyFileURL: URL {
        archiveURL(folder: "Mayo")
    }

    private static func archiveURL(folder: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("chats.json")
    }

    /// The most recently written archive. Saves always go to the Sparkle folder (kept from before the rename to Spark), so the Mayo archive is only
    /// used until the first save after updating (or when it's newer than a stale Sparkle archive from an
    /// older build).
    private static var archiveToLoad: URL? {
        let fileManager = FileManager.default
        func modified(_ url: URL) -> Date {
            ((try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
        }
        return [fileURL, legacyFileURL]
            .filter { fileManager.fileExists(atPath: $0.path) }
            .max { modified($0) < modified($1) }
    }

    private struct Archive: Codable {
        var version: Int = 1
        var sessions: [MayoChatSession]
    }

    static func load() -> [MayoChatSession] {
        guard let url = archiveToLoad, let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Archive.self, from: data))?.sessions ?? []
    }

    /// Serial so a delete can never be overtaken by an earlier, still-running write.
    private static let ioQueue = DispatchQueue(label: "com.alzaden.prisim.mayo-chats", qos: .utility)

    /// Reads and decodes the archive on `ioQueue` (up to 200 chats: too much to decode on the main thread at
    /// launch) and hands the result to the main queue.
    static func loadAsync(_ completion: @escaping @MainActor ([MayoChatSession]) -> Void) {
        ioQueue.async {
            let sessions = load()
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(sessions) } }
        }
    }

    /// Deletes the chat archive (and the legacy Mayo archive) from disk.
    static func removeAll() {
        let urls = [fileURL, legacyFileURL]
        ioQueue.async {
            urls.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    /// Encodes and writes the immutable snapshot on the same serial queue as asynchronous reads and deletion.
    /// A large archive must not block the main actor after each reply or when the app backgrounds.
    static func save(_ sessions: [MayoChatSession]) {
        let url = fileURL
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(Archive(sessions: sessions)) else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                print("[Spark] Failed to save chat history: \(error)")
            }
        }
    }
}

/// Decoded single-step action returned by the bridge or parsed from a model's reply.
struct AgentActionResponse: Decodable {
    let action: String
    let id: Int?
    let text: String?
    let url: String?
    let submit: Bool?
    let direction: String?
    let ms: Int?
    let message: String?
    let reasoning: String?
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case action, id, ref, text, url, query, submit, direction, ms, message, reasoning, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        action = try c.decode(String.self, forKey: .action)
        // Element refs come back as 12, "12", "e12" or "@e12" (models echo the tree's `[e12]` labels).
        id = Self.decodeRef(c, .id) ?? Self.decodeRef(c, .ref)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
        url = (try? c.decodeIfPresent(String.self, forKey: .url))
            ?? (try? c.decodeIfPresent(String.self, forKey: .query))
            ?? (try? c.decodeIfPresent(String.self, forKey: .text))
        submit = try? c.decodeIfPresent(Bool.self, forKey: .submit)
        direction = try? c.decodeIfPresent(String.self, forKey: .direction)
        if let whole = try? c.decodeIfPresent(Int.self, forKey: .ms) {
            ms = whole
        } else if let fractional = try? c.decodeIfPresent(Double.self, forKey: .ms) {
            ms = Int(fractional)
        } else {
            ms = nil
        }
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        reasoning = try? c.decodeIfPresent(String.self, forKey: .reasoning)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }

    private static func decodeRef(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int? {
        if let number = try? c.decodeIfPresent(Int.self, forKey: key) { return number }
        guard let raw = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
        let digits = raw.trimmingCharacters(in: .whitespaces).drop { $0 == "@" || $0 == "e" || $0 == "E" || $0 == "[" }
        return Int(digits.prefix { $0.isNumber })
    }
}

/// Coordinates the autonomous DOM snapshot -> model decision -> WKWebView execution loop.
@MainActor
final class AgentTakeoverController: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var statusText: String = ""
    @Published var currentReasoning: String = ""
    @Published var completionMessage: String? {
        didSet { if let completionMessage { finishActiveReply(text: completionMessage, isError: false) } }
    }
    @Published var errorMessage: String? {
        didSet { if let errorMessage { finishActiveReply(text: errorMessage, isError: true) } }
    }
    @Published var stepCount: Int = 0
    @Published var stepLogs: [AgentStepLog] = [] {
        didSet {
            guard let index = activeReplyIndex else { return }
            chatMessages[index].steps = stepLogs.filter { $0.action != "Done" }.map { "\($0.action) · \($0.detail)" }
        }
    }
    /// Multi-turn Spark conversation shown in the drawer.
    @Published private(set) var chatMessages: [MayoChatMessage] = [] {
        didSet { syncActiveSession() }
    }
    /// Saved conversations for the Chat History sheet (unsorted; the view sorts by `updatedAt`).
    /// Decoded off the main thread after launch (`preloadChatSessions`); anything that changes or saves the list
    /// first calls `ensureChatSessionsLoaded()`, so a save can never overwrite the archive with a partial list.
    @Published private(set) var chatSessions: [MayoChatSession] = []
    private var chatSessionsLoaded = false
    /// Saved session the drawer is currently showing; nil for a fresh or unsaved (private-tab) chat.
    @Published private(set) var activeSessionID: UUID?
    /// Private-tab conversations are never written to Chat History.
    private var isEphemeralChat = false
    private var saveTask: Task<Void, Never>?
    private var activeReplyID: UUID?
    @Published var availableModels: [AgentModelOption] = AgentDefaults.provider.defaultModels
    @Published var quotaEntries: [AgentQuotaEntry] = []
    @Published var isLoadingUsage: Bool = false
    @Published var usageError: String?

    private var loopTask: Task<Void, Never>?
    /// The web view the current run is driving (nil when idle). `BrowserView` keeps its tab mounted (in the window,
    /// so WebKit doesn't throttle it) and awake even if the user switches tabs meanwhile.
    private(set) weak var drivenWebView: WKWebView?
    /// Identifies the current run so a cancelled run's cleanup can't clobber a newer run's state.
    private var runID = UUID()
    private let settleDelayNanoseconds: UInt64 = 1_200_000_000
    /// Bumped per `refreshModels` call so a slow response can't overwrite a newer provider's list.
    private var modelsGeneration = 0

    // MARK: - Conversation

    private var activeReplyIndex: Int? {
        guard let activeReplyID else { return nil }
        return chatMessages.firstIndex { $0.id == activeReplyID }
    }

    private func finishActiveReply(text: String, isError: Bool) {
        guard let index = activeReplyIndex else { return }
        chatMessages[index].text = text
        chatMessages[index].isError = isError
        chatMessages[index].isPending = false
        activeReplyID = nil
    }

    /// Starts a fresh conversation (the header's New Chat button). The previous one stays in Chat History.
    func clearChat() {
        stopTakeover()
        activeSessionID = nil
        isEphemeralChat = false
        chatMessages = []
        stepLogs = []
        completionMessage = nil
        errorMessage = nil
        currentReasoning = ""
    }

    init() {
        preloadChatSessions()
    }

    // MARK: - Chat history

    private func preloadChatSessions() {
        MayoChatStore.loadAsync { [weak self] sessions in
            self?.adoptLoadedChatSessions(sessions)
        }
    }

    /// Merges the archive in front of any chat started before it was read (first one wins: async or forced).
    private func adoptLoadedChatSessions(_ loaded: [MayoChatSession]) {
        guard !chatSessionsLoaded else { return }
        chatSessionsLoaded = true
        guard !loaded.isEmpty else { return }
        let existing = Set(chatSessions.map(\.id))
        chatSessions = loaded.filter { !existing.contains($0.id) } + chatSessions
    }

    /// Rare path (a prompt or save in the first instant after launch): reads the archive synchronously.
    private func ensureChatSessionsLoaded() {
        guard !chatSessionsLoaded else { return }
        adoptLoadedChatSessions(MayoChatStore.load())
    }

    /// Reopens a saved conversation in the drawer; follow-ups continue that session.
    func openSession(_ id: UUID) {
        guard let session = chatSessions.first(where: { $0.id == id }) else { return }
        clearChat()
        activeSessionID = session.id
        chatMessages = session.messages
    }

    func renameSession(_ id: UUID, to title: String) {
        let trimmedTitle = title.trimmed
        guard !trimmedTitle.isEmpty, let index = chatSessions.firstIndex(where: { $0.id == id }) else { return }
        chatSessions[index].title = trimmedTitle
        scheduleSave()
    }

    func togglePin(_ id: UUID) {
        guard let index = chatSessions.firstIndex(where: { $0.id == id }) else { return }
        chatSessions[index].isPinned.toggle()
        scheduleSave()
    }

    func deleteSession(_ id: UUID) {
        if activeSessionID == id { clearChat() }
        chatSessions.removeAll { $0.id == id }
        scheduleSave()
    }

    func deleteAllSessions() {
        if activeSessionID != nil { clearChat() }
        chatSessionsLoaded = true
        chatSessions = []
        scheduleSave()
    }

    /// Clear Data: wipes the open thread and every saved chat, including the files on disk.
    func eraseAllChatHistory() {
        clearChat()
        statusText = ""
        chatSessionsLoaded = true
        chatSessions = []
        saveTask?.cancel()
        saveTask = nil
        MayoChatStore.removeAll()
    }

    /// Creates the saved session on the first prompt of a new chat.
    ///
    /// Private-tab prompts never touch Chat History: if a saved conversation is open, a fresh unsaved
    /// thread is started instead of appending to it. Going back to a regular tab drops the private
    /// thread rather than promoting it (or its context) into a saved session.
    private func beginSessionIfNeeded(firstPrompt: String, pageTitle: String, isPrivate: Bool) {
        if isPrivate {
            if !isEphemeralChat {
                if activeSessionID != nil || !chatMessages.isEmpty { resetThread() }
                isEphemeralChat = true
            }
            return
        }
        if isEphemeralChat { resetThread() }
        guard activeSessionID == nil else { return }
        ensureChatSessionsLoaded()
        let session = MayoChatSession(title: MayoChatSession.makeTitle(from: firstPrompt), pageTitle: pageTitle.trimmed)
        chatSessions.append(session)
        activeSessionID = session.id
    }

    /// Empties the drawer thread without saving anything. `activeSessionID` is cleared first so the
    /// emptied thread is never mirrored into (and thereby deletes) a saved session.
    private func resetThread() {
        activeSessionID = nil
        isEphemeralChat = false
        chatMessages = []
        stepLogs = []
        completionMessage = nil
        errorMessage = nil
        currentReasoning = ""
    }

    /// Wipes an unsaved private-tab conversation (called when the last private tab closes).
    func discardPrivateChat() {
        guard isEphemeralChat else { return }
        stopTakeover()
        resetThread()
        statusText = ""
    }

    /// Mirrors the live thread into its saved session and schedules a debounced write.
    private func syncActiveSession() {
        guard let activeSessionID, let index = chatSessions.firstIndex(where: { $0.id == activeSessionID }) else { return }
        // Pending replies (no text yet) are runtime-only; never persist them.
        let persisted = chatMessages.filter { !$0.isPending }
        guard persisted != chatSessions[index].messages else { return }
        chatSessions[index].messages = persisted
        chatSessions[index].updatedAt = Date()
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveNow()
        }
    }

    /// Writes any debounced change right away (called when the app leaves the foreground).
    func flushPendingSave() {
        if saveTask != nil { saveNow() }
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        ensureChatSessionsLoaded()
        var sessions = chatSessions.filter { !$0.messages.isEmpty }
        if sessions.count > MayoChatStore.maxSessions {
            // Keep pinned chats plus the most recent unpinned ones.
            let pinned = sessions.filter(\.isPinned)
            let recent = sessions.filter { !$0.isPinned }.sorted { $0.updatedAt > $1.updatedAt }
                .prefix(max(0, MayoChatStore.maxSessions - pinned.count))
            sessions = pinned + recent
        }
        MayoChatStore.save(sessions)
    }

    /// Recent completed turns as a plain-text transcript, so follow-up questions have context.
    private func conversationTranscript(maxTurns: Int = 10, maxCharacters: Int = 6000) -> String {
        let lines = chatMessages
            .filter { !$0.isPending && !$0.isError && !$0.text.isEmpty }
            .suffix(maxTurns)
            .map { "\($0.role == .user ? "User" : "Spark"): \($0.text)" }
        var transcript = lines.joined(separator: "\n")
        if transcript.count > maxCharacters {
            transcript = "…" + String(transcript.suffix(maxCharacters))
        }
        return transcript
    }

    /// Screenshot-only sample conversation (`-AGSparkleDemoChat YES`, used by scripts/build_and_verify.sh).
    func loadDemoConversation() {
        activeSessionID = nil
        isEphemeralChat = true
        chatMessages = [
            MayoChatMessage(role: .user, text: "What is this page about?"),
            MayoChatMessage(role: .assistant, text: "This is a search engine home page. You can type a query into the search box, or ask me to search for something and I'll do it for you."),
            MayoChatMessage(role: .user, text: "Search for the weather in Paris"),
            MayoChatMessage(role: .assistant, text: "It's currently 14°C and partly cloudy in Paris, with light rain expected this evening.",
                               steps: ["Type · Typed \"weather in Paris\" into #3 & submitted", "Scroll · Scrolled down"]),
            MayoChatMessage(role: .user, text: "Should I bring an umbrella?"),
            MayoChatMessage(role: .assistant, text: "", isPending: true)
        ]
        isRunning = true
        statusText = "Spark is thinking..."
    }

    // MARK: - Models & usage

    func customModels(for provider: AIProvider) -> [AgentModelOption] {
        CustomModelStore.models(for: provider)
    }

    func addCustomModel(id rawID: String, name rawName: String, thinkingLevel: String, for provider: AIProvider) -> String? {
        let trimmedID = rawID.trimmed
        guard !trimmedID.isEmpty else { return nil }
        let level = thinkingLevel.trimmed
        let fullID = level.isEmpty || trimmedID.contains("::") ? trimmedID : "\(trimmedID)::\(level)"
        let baseName = rawName.trimmed.isEmpty ? trimmedID : rawName.trimmed
        let displayName = level.isEmpty ? baseName : "\(baseName) (\(Self.thinkingLabel(for: level)))"
        let option = AgentModelOption(id: fullID, name: displayName)
        CustomModelStore.add(option, for: provider)
        availableModels = mergeCustomModels(availableModels, for: provider)
        return fullID
    }

    func removeCustomModel(id: String, for provider: AIProvider) {
        CustomModelStore.remove(id: id, for: provider)
        availableModels.removeAll { $0.id == id }
        if availableModels.isEmpty {
            availableModels = provider.defaultModels
        }
    }

    private static func thinkingLabel(for level: String) -> String {
        switch level {
        case "xhigh": return "Extra High"
        case "minimal": return "Minimal"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        default: return level.capitalized
        }
    }

    private func mergeCustomModels(_ base: [AgentModelOption], for provider: AIProvider) -> [AgentModelOption] {
        let custom = CustomModelStore.models(for: provider)
        let customIDs = Set(custom.map(\.id))
        return custom + base.filter { !customIDs.contains($0.id) }
    }

    func refreshModels(config: AgentRunConfig) async {
        let provider = config.provider
        modelsGeneration += 1
        let generation = modelsGeneration
        availableModels = mergeCustomModels(provider.defaultModels, for: provider)
        let fetched: [AgentModelOption]?
        switch provider {
        case .mac, .server:
            fetched = await fetchBridgeModels(baseURL: config.bridgeBaseURL, token: config.bridgeToken)
        case .deepseek:
            fetched = await fetchModelList(
                url: "https://api.deepseek.com/models",
                headers: ["Authorization": "Bearer \(config.apiKey.trimmed)"],
                apiKey: config.apiKey
            ) { json in
                (json["data"] as? [[String: Any]])?.compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return AgentModelOption(id: id, name: (item["name"] as? String) ?? id)
                }
            }
        case .anthropic:
            fetched = await fetchModelList(
                url: "https://api.anthropic.com/v1/models?limit=50",
                headers: ["x-api-key": config.apiKey.trimmed, "anthropic-version": "2023-06-01"],
                apiKey: config.apiKey
            ) { json in
                (json["data"] as? [[String: Any]])?.compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return AgentModelOption(id: id, name: (item["display_name"] as? String) ?? id)
                }
            }
        case .google:
            fetched = await fetchModelList(
                url: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100",
                headers: ["x-goog-api-key": config.apiKey.trimmed],
                apiKey: config.apiKey
            ) { json in
                (json["models"] as? [[String: Any]])?.compactMap { item in
                    guard let name = item["name"] as? String, name.contains("gemini"),
                          let methods = item["supportedGenerationMethods"] as? [String],
                          methods.contains("generateContent") else { return nil }
                    let id = name.replacingOccurrences(of: "models/", with: "")
                    return AgentModelOption(id: id, name: (item["displayName"] as? String) ?? id)
                }
            }
        case .openai, .openrouter:
            // Their catalogs are huge and mostly non-chat models; the curated list + custom model ID is clearer.
            fetched = nil
        case .prisimFree, .ollama, .appleOnDevice:
            // Built-in free router, Ollama, and Apple On-Device don't fetch remote model lists.
            fetched = nil
        }
        // Ignore a late response if the user switched providers while it was in flight.
        if let fetched, !fetched.isEmpty, generation == modelsGeneration {
            if provider == .anthropic || provider == .google {
                let curated = provider.defaultModels
                let curatedBases = Set(curated.map { Self.splitModelAndThinking($0.id).model })
                let extras = fetched.filter { !curatedBases.contains(Self.splitModelAndThinking($0.id).model) }
                availableModels = mergeCustomModels(curated + extras, for: provider)
            } else {
                availableModels = mergeCustomModels(fetched, for: provider)
            }
        }
    }

    private func fetchBridgeModels(baseURL: String, token: String) async -> [AgentModelOption]? {
        guard let url = makeEndpointURL(from: baseURL, path: "/models") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        applyAuthHeader(&req, token: token)
        guard let (data, response) = try? await PrivacyNetwork.session.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil // Keep the default model list if the bridge is offline
        }
        return (try? JSONDecoder().decode(ModelsResponse.self, from: data))?.models
    }

    private func fetchModelList(
        url: String,
        headers: [String: String],
        apiKey: String,
        parse: ([String: Any]) -> [AgentModelOption]?
    ) async -> [AgentModelOption]? {
        guard !apiKey.trimmed.isEmpty, let url = URL(string: url) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        guard let (data, response) = try? await PrivacyNetwork.session.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parse(json)
    }

    func refreshUsage(bridgeBaseURL: String, bridgeToken: String = "") async {
        guard let url = makeEndpointURL(from: bridgeBaseURL, path: "/usage") else {
            usageError = "Invalid Bridge URL"
            return
        }
        isLoadingUsage = true
        usageError = nil
        defer { isLoadingUsage = false }

        var req = URLRequest(url: url)
        req.timeoutInterval = 18
        applyAuthHeader(&req, token: bridgeToken)
        do {
            let (data, response) = try await PrivacyNetwork.session.data(for: req)
            if let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) {
                let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
                quotaEntries = decoded.quotas
                if let err = decoded.error, !err.isEmpty {
                    usageError = err
                }
            } else {
                usageError = "Bridge returned an error."
            }
        } catch {
            usageError = "Bridge offline or unreachable."
        }
    }

    // MARK: - Run loop

    func startTakeover(goal: String, webView: WKWebView, config: AgentRunConfig, pageTitle: String = "", isPrivate: Bool = false) {
        let trimmedGoal = goal.trimmed
        guard !trimmedGoal.isEmpty else { return }

        stopTakeover()
        beginSessionIfNeeded(firstPrompt: trimmedGoal, pageTitle: pageTitle, isPrivate: isPrivate)

        let conversation = conversationTranscript()
        let reply = MayoChatMessage(role: .assistant, text: "", isPending: true)
        chatMessages.append(MayoChatMessage(role: .user, text: trimmedGoal))
        chatMessages.append(reply)
        activeReplyID = reply.id

        completionMessage = nil
        errorMessage = nil
        currentReasoning = ""
        stepCount = 0
        stepLogs = []
        // Set before `isRunning` publishes, so the view that keeps the driven tab mounted sees both together.
        drivenWebView = webView
        isRunning = true
        statusText = config.browserUseEnabled ? "Analyzing page..." : "Spark is thinking..."

        let thisRun = UUID()
        runID = thisRun
        loopTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(runID: thisRun, goal: trimmedGoal, conversation: conversation, webView: webView, config: config)
        }
    }

    func stopTakeover() {
        loopTask?.cancel()
        loopTask = nil
        runID = UUID()
        drivenWebView = nil
        if isRunning {
            isRunning = false
            statusText = "Stopped"
        }
        if let index = activeReplyIndex {
            if chatMessages[index].text.isEmpty { chatMessages[index].text = "Stopped." }
            chatMessages[index].isPending = false
            activeReplyID = nil
        }
    }

    func dismissBanner() {
        completionMessage = nil
        errorMessage = nil
    }

    private func runLoop(runID thisRun: UUID, goal: String, conversation: String, webView: WKWebView, config: AgentRunConfig) async {
        defer {
            // Only the run that is still current may flip the shared state back to idle.
            if runID == thisRun {
                drivenWebView = nil
                isRunning = false
                if let index = activeReplyIndex {
                    if chatMessages[index].text.isEmpty { chatMessages[index].text = "Stopped." }
                    chatMessages[index].isPending = false
                    activeReplyID = nil
                }
            }
        }

        if config.provider.isBridge, makeEndpointURL(from: config.bridgeBaseURL, path: "/step") == nil {
            errorMessage = "Invalid Server URL: \(config.bridgeBaseURL)"
            return
        }
        if config.provider.requiresAPIKey, config.apiKey.trimmed.isEmpty {
            errorMessage = "Add your \(config.provider.displayName) API key in Settings → AI."
            return
        }
        if config.provider == .appleOnDevice, let reason = AppleOnDeviceModel.unavailableReason() {
            errorMessage = reason
            return
        }

        guard config.browserUseEnabled else {
            await runChat(goal: goal, conversation: conversation, webView: webView, config: config)
            return
        }

        let maxSteps = min(max(config.maxSteps, AgentDefaults.maxStepsRange.lowerBound), AgentDefaults.maxStepsRange.upperBound)
        let model = config.resolvedModel
        var history: [String] = []
        var previousSnapshotSignature: String?
        var lastScreenshotSignature: String?
        var unchangedSnapshotCount = 0

        for step in 1...maxSteps {
            if Task.isCancelled { return }
            stepCount = step
            statusText = "Reading page (step \(step) of \(maxSteps))..."

            let snapshotPayload: [String: Any]
            do {
                var snapshot = try await captureSnapshot(in: webView, budget: Self.treeBudget(for: config, chat: false))
                // Prior goals/answers ride along so follow-ups ("now open the second one") make sense.
                if config.provider.isBridge, !conversation.isEmpty {
                    snapshot["goal"] = "[Earlier conversation for context]\n\(conversation)\n\n[Current goal]\n\(goal)"
                } else {
                    snapshot["goal"] = goal
                }
                snapshot["conversation"] = conversation
                snapshot["step"] = step
                snapshot["model"] = model
                snapshot["history"] = history
                let signature = Self.snapshotSignature(snapshot)
                if signature == previousSnapshotSignature {
                    unchangedSnapshotCount += 1
                } else {
                    unchangedSnapshotCount = 0
                }
                previousSnapshotSignature = signature
                if UserDefaults.standard.bool(forKey: "ag_agentScreenshotWhenStuck"),
                   Self.supportsVision(provider: config.provider, model: model),
                   signature != lastScreenshotSignature,
                   Self.shouldCaptureScreenshot(snapshot, webView: webView, unchangedSnapshotCount: unchangedSnapshotCount),
                   let screenshot = await captureScreenshot(in: webView) {
                    snapshot["screenshotJPEG"] = screenshot.base64EncodedString()
                    lastScreenshotSignature = signature
                }
                snapshotPayload = snapshot
            } catch {
                errorMessage = "DOM snapshot failed: \(error.localizedDescription)"
                return
            }

            if Task.isCancelled { return }
            statusText = "Spark is thinking..."

            let actionResponse: AgentActionResponse
            do {
                actionResponse = try await requestAction(config: config, model: model, payload: snapshotPayload)
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                errorMessage = "\(config.provider.displayName) error: \(error.localizedDescription)"
                return
            }

            if Task.isCancelled { return }

            if let serverError = actionResponse.error, !serverError.isEmpty {
                errorMessage = serverError
                return
            }

            let reasoning = actionResponse.reasoning?.trimmed ?? ""
            if !reasoning.isEmpty {
                currentReasoning = reasoning
            }

            let actionName = actionResponse.action.lowercased()
            switch actionName {
            case "click":
                guard let targetId = actionResponse.id else {
                    errorMessage = "Agent returned 'click' without element id."
                    return
                }
                let detail = "Clicked element #\(targetId)"
                statusText = detail
                stepLogs.append(AgentStepLog(step: step, action: "Click", detail: detail, reasoning: reasoning))
                history.append("Step \(step): \(detail)")
                await performClick(id: targetId, in: webView)

            case "type":
                guard let targetId = actionResponse.id else {
                    errorMessage = "Agent returned 'type' without element id."
                    return
                }
                let text = actionResponse.text ?? ""
                let submit = actionResponse.submit ?? false
                let detail = "Typed \"\(text.prefix(24))\" into #\(targetId)\(submit ? " & submitted" : "")"
                statusText = detail
                stepLogs.append(AgentStepLog(step: step, action: "Type", detail: detail, reasoning: reasoning))
                history.append("Step \(step): \(detail)")
                _ = try? await evaluateJSON(WebViewScripts.typeScript(id: targetId, text: text, submit: submit), in: webView)

            case "scroll":
                let dir = actionResponse.direction ?? "down"
                let detail = "Scrolled \(dir)"
                statusText = detail
                stepLogs.append(AgentStepLog(step: step, action: "Scroll", detail: detail, reasoning: reasoning))
                history.append("Step \(step): \(detail)")
                _ = try? await evaluateJSON(WebViewScripts.scrollScript(direction: dir), in: webView)

            case "navigate":
                let destination = (actionResponse.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !destination.isEmpty else {
                    errorMessage = "Agent returned 'navigate' without a URL or search query."
                    return
                }
                let detail = "Navigated to \(destination.prefix(80))"
                statusText = detail
                stepLogs.append(AgentStepLog(step: step, action: "Navigate", detail: detail, reasoning: reasoning))
                history.append("Step \(step): \(detail)")
                if let tab = BrowserTabRegistry.tab(for: webView) {
                    tab.showsFavoritesPage = false
                    tab.navigate(to: destination)
                } else if let url = Self.navigationURL(for: destination) {
                    webView.load(URLRequest(url: url))
                }
                try? await Task.sleep(nanoseconds: 800_000_000)

            case "wait":
                let waitMs = max(250, min(actionResponse.ms ?? 1500, 10000))
                let detail = "Waited \(waitMs)ms"
                statusText = detail
                stepLogs.append(AgentStepLog(step: step, action: "Wait", detail: detail, reasoning: reasoning))
                history.append("Step \(step): \(detail)")
                try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                continue

            case "done":
                let msg = actionResponse.message ?? "Task completed."
                stepLogs.append(AgentStepLog(step: step, action: "Done", detail: msg, reasoning: reasoning))
                completionMessage = msg
                statusText = "Done"
                return

            default:
                errorMessage = "Unknown action '\(actionResponse.action)'"
                return
            }

            try? await Task.sleep(nanoseconds: settleDelayNanoseconds)
        }

        completionMessage = "Stopped after reaching \(maxSteps) steps."
    }

    /// Browser Use OFF: one request, page text as read-only context, no clicks/typing/scrolling/navigation.
    private func runChat(goal: String, conversation: String, webView: WKWebView, config: AgentRunConfig) async {
        let model = config.resolvedModel
        // The snapshot script only reads the DOM; failure just means answering without page context.
        var payload: [String: Any] = (try? await captureSnapshot(in: webView, budget: Self.treeBudget(for: config, chat: true))) ?? [:]
        if payload["url"] == nil { payload["url"] = webView.url?.absoluteString ?? "" }
        if payload["title"] == nil { payload["title"] = webView.title ?? "" }
        payload["elements"] = []
        payload["history"] = []
        payload["step"] = 1
        payload["model"] = model
        payload["mode"] = "chat"

        if Task.isCancelled { return }
        statusText = "Spark is thinking..."

        do {
            let answer: String
            if config.provider.isBridge {
                guard let url = makeEndpointURL(from: config.bridgeBaseURL, path: "/step") else {
                    throw agentError(-4, "Invalid Server URL: \(config.bridgeBaseURL)")
                }
                // The bridge only speaks the action protocol: forbid page actions and accept only `done`.
                payload["goal"] = "[READ-ONLY CHAT MODE: Browser Use is OFF. Do NOT click, type, scroll or wait. "
                    + "Respond ONLY with the `done` action, putting your full answer in `message`.]\n"
                    + (conversation.isEmpty ? "" : "[Earlier conversation]\n\(conversation)\n\n[New message]\n")
                    + goal
                let response = try await requestBridgeAction(from: url, bridgeToken: config.bridgeToken, payload: payload)
                if let serverError = response.error, !serverError.isEmpty { throw agentError(-5, serverError) }
                let text = (response.message ?? response.reasoning ?? "").trimmed
                answer = text.isEmpty ? "Spark didn't return an answer." : text
            } else {
                let reply = try await requestCompletion(
                    config: config, model: model,
                    system: AgentDefaults.chatSystemPrompt,
                    user: Self.chatPrompt(question: goal, conversation: conversation, payload: payload),
                    expectJSON: false
                )
                answer = Self.stripThinking(reply)
            }
            if Task.isCancelled { return }
            completionMessage = answer.isEmpty ? "Spark didn't return an answer." : answer
            statusText = "Done"
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            errorMessage = "\(config.provider.displayName) error: \(error.localizedDescription)"
        }
    }

    private func makeEndpointURL(from base: String, path: String) -> URL? {
        var cleaned = base.trimmed
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        if cleaned.hasSuffix("/step") {
            cleaned = String(cleaned.dropLast("/step".count))
        }
        guard !cleaned.isEmpty else { return nil }
        return URL(string: "\(cleaned)\(path)")
    }

    /// Characters of accessibility tree per step. Apple's on-device model has a 4,096-token context shared by the
    /// instructions, the tree, the step history and the reply, so it gets a tight budget; cloud models get more.
    private static func treeBudget(for config: AgentRunConfig, chat: Bool) -> Int {
        if config.provider == .appleOnDevice { return chat ? 4_200 : 3_600 }
        return chat ? 12_000 : 10_000
    }

    /// Takes the page's semantic tree. `text` carries the tree (plus the DOM-text fallback when the tree is nearly
    /// empty), so the Mac / Cloud bridge, which reads `text` + `elements`, keeps working unchanged.
    private func captureSnapshot(in webView: WKWebView, budget: Int) async throws -> [String: Any] {
        let raw = try await evaluateJSON(WebViewScripts.snapshotScript(budget: budget), in: webView)
        guard let jsonString = raw as? String,
              let data = jsonString.data(using: .utf8),
              var dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw agentError(-1, "Invalid snapshot JSON")
        }
        let tree = dict["tree"] as? String ?? ""
        let fallback = dict["text"] as? String ?? ""
        var combined = tree
        if !fallback.isEmpty { combined += "\n\n[Page text (few labelled elements)]\n" + fallback }
        if let visual = dict["visual"] as? [String], !visual.isEmpty {
            combined += "\n[Unlabelled visual widgets: " + visual.joined(separator: ", ") + "]"
        }
        dict["text"] = combined
        return dict
    }

    private static func snapshotSignature(_ snapshot: [String: Any]) -> String {
        "\(snapshot["url"] ?? "")|\(snapshot["title"] ?? "")|\(snapshot["text"] ?? "")|\(snapshot["elements"] ?? "")"
    }

    private static func shouldCaptureScreenshot(_ snapshot: [String: Any], webView: WKWebView, unchangedSnapshotCount: Int) -> Bool {
        let isBlank = webView.url == nil || webView.url?.absoluteString == "about:blank" || (snapshot["url"] as? String) == "about:blank"
        let elements = snapshot["elements"] as? [Any] ?? []
        let text = (snapshot["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUnlabelledWidgets = !(snapshot["visual"] as? [String] ?? []).isEmpty && elements.isEmpty
        let emptyUI = elements.isEmpty && text.isEmpty
        return isBlank || hasUnlabelledWidgets || emptyUI || unchangedSnapshotCount >= 2
    }

    private func captureScreenshot(in webView: WKWebView) async -> Data? {
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 1024
        guard let image = try? await webView.takeSnapshot(configuration: configuration) else { return nil }
        return image.jpegData(compressionQuality: 0.65)
    }

    private static func visionImage(payload: [String: Any], config: AgentRunConfig, model: String) -> Data? {
        guard let encoded = payload["screenshotJPEG"] as? String,
              let data = Data(base64Encoded: encoded), supportsVision(provider: config.provider, model: model) else { return nil }
        return data
    }

    private static func supportsVision(provider: AIProvider, model: String) -> Bool {
        let name = model.lowercased()
        switch provider {
        case .google: return name.contains("gemini")
        case .anthropic: return name.contains("claude")
        case .openai: return ["gpt-4o", "gpt-4.1", "gpt-5", "o1", "o3", "o4"].contains { name.contains($0) }
        case .openrouter: return ["gpt-4o", "gpt-4.1", "gpt-5", "claude", "gemini", "llava", "pixtral", "qwen-vl"].contains { name.contains($0) }
        case .ollama: return ["llava", "minicpm-v", "qwen2-vl", "qwen2.5-vl", "gemma3", "moondream", "pixtral"].contains { name.contains($0) }
        case .prisimFree, .deepseek, .appleOnDevice, .mac, .server: return false
        }
    }

    private static func navigationURL(for destination: String) -> URL? {
        if let direct = URL(string: destination), let scheme = direct.scheme?.lowercased(), !destination.contains(" ") {
            if ["http", "https"].contains(scheme) { return direct }
            // URL(string:) reads schemeless host:port entries (including localhost) as custom schemes.
            if scheme.contains(".") || scheme == "localhost" {
                return URL(string: "https://\(destination)")
            }
            return direct
        }
        if destination.contains(".") && !destination.contains(" "), let host = URL(string: "https://\(destination)") {
            return host
        }
        return SearchEngine.current.searchURL(for: destination)
    }

    /// Clicks ref `eN`. On iOS 27+, WebKit no longer records script-initiated (`isTrusted == false`) link clicks in
    /// `WKWebView.backForwardList`, so a plain `<a href>` is opened with a real load instead (through the tab, like
    /// an address-bar load), keeping the user's Back history intact.
    private func performClick(id: Int, in webView: WKWebView) async {
        var preferNative = false
        if #available(iOS 27.0, *) { preferNative = true }
        let result = try? await evaluateJSON(
            WebViewScripts.clickScript(id: id, preferNativeLinkNavigation: preferNative), in: webView
        )
        guard preferNative, let json = result as? String, let data = json.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let href = reply["navigate"] as? String, let url = URL(string: href),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        if let tab = BrowserTabRegistry.tab(for: webView) {
            tab.navigate(to: url.absoluteString)
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// Runs Spark's scripts in WebKit's isolated client world: the page shares the DOM but not our JS globals,
    /// so it can't monkey-patch `querySelector`/`JSON.stringify` to spoof or intercept snapshots and actions.
    @discardableResult
    private func evaluateJSON(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await webView.evaluateJavaScript(script, contentWorld: .defaultClient)
    }

    private func applyAuthHeader(_ request: inout URLRequest, token: String) {
        let trimmed = token.trimmed
        if !trimmed.isEmpty {
            request.setValue(trimmed, forHTTPHeaderField: "X-AG-Token")
        }
    }

    // MARK: - Provider requests

    private func requestAction(config: AgentRunConfig, model: String, payload: [String: Any]) async throws -> AgentActionResponse {
        if config.provider.isBridge {
            guard let url = makeEndpointURL(from: config.bridgeBaseURL, path: "/step") else {
                throw agentError(-4, "Invalid Server URL: \(config.bridgeBaseURL)")
            }
            return try await requestBridgeAction(from: url, bridgeToken: config.bridgeToken, payload: payload)
        }

        let reply = try await requestCompletion(
            config: config, model: model,
            system: config.resolvedSystemPrompt,
            user: Self.userPrompt(from: payload),
            expectJSON: true,
            imageJPEG: Self.visionImage(payload: payload, config: config, model: model)
        )
        return try Self.parseAction(from: reply)
    }

    /// Splits curated `model::level` IDs into the API model ID and optional thinking/effort level.
    private static func splitModelAndThinking(_ rawModel: String) -> (model: String, thinkingLevel: String?) {
        let parts = rawModel.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        // Only split on `::` so Ollama tags like `llama3.2:latest` are untouched.
        guard let range = rawModel.range(of: "::") else {
            return (rawModel, nil)
        }
        let base = String(rawModel[..<range.lowerBound])
        let level = String(rawModel[range.upperBound...])
        _ = parts
        return (base.isEmpty ? rawModel : base, level.isEmpty ? nil : level)
    }

    /// Single system+user completion against a direct provider API; returns the raw reply text.
    private func requestCompletion(config: AgentRunConfig, model: String, system: String, user: String, expectJSON: Bool, imageJPEG: Data? = nil) async throws -> String {
        let key = config.apiKey.trimmed
        let (resolvedModel, thinkingLevel) = Self.splitModelAndThinking(model)
        var request: URLRequest
        let extract: ([String: Any]) -> String?
        switch config.provider {
        case .appleOnDevice:
            // Runs entirely on device; no network request.
            return try await AppleOnDeviceModel.respond(instructions: system, prompt: user, lowTemperature: expectJSON)

        case .prisimFree, .deepseek, .openai, .openrouter, .ollama:
            let endpoint: String
            switch config.provider {
            case .prisimFree:
                endpoint = AgentDefaults.currentPrisimFreeEndpoint
                if endpoint.contains("<YOUR-CLOUDFLARE-DOMAIN>") {
                    throw agentError(-4, "Prisim Free AI endpoint is not configured yet.")
                }
            case .openai: endpoint = "https://api.openai.com/v1/chat/completions"
            case .openrouter: endpoint = "https://openrouter.ai/api/v1/chat/completions"
            case .ollama:
                var base = AgentDefaults.currentOllamaBaseURL
                while base.hasSuffix("/") { base.removeLast() }
                endpoint = "\(base)/chat/completions"
            default: endpoint = "https://api.deepseek.com/chat/completions"
            }
            let effectiveModel = config.provider == .prisimFree
                ? ((config.browserUseEnabled || expectJSON) ? AgentDefaults.prisimFreeAgentModel : AgentDefaults.prisimFreeFastModel)
                : resolvedModel
            let userContent: Any
            if let imageJPEG {
                userContent = [[String: Any]](arrayLiteral:
                    ["type": "text", "text": user],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(imageJPEG.base64EncodedString())"]]
                )
            } else {
                userContent = user
            }
            var body: [String: Any] = [
                "model": effectiveModel,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": userContent]
                ]
            ]
            // Newer OpenAI reasoning models only accept the default temperature.
            if config.provider != .openai {
                body["temperature"] = 0.2
            } else if let thinkingLevel {
                body["reasoning_effort"] = (thinkingLevel == "xhigh") ? "high" : thinkingLevel
            }
            if expectJSON && config.provider == .deepseek && resolvedModel == "deepseek-flash" {
                body["response_format"] = ["type": "json_object"]
            }
            var headers: [String: String] = [:]
            if config.provider == .prisimFree {
                body["stream"] = false
                let token = AgentDefaults.prisimFreeBearerToken.trimmed
                if !token.isEmpty { headers["Authorization"] = "Bearer \(token)" }
            } else if config.provider == .ollama {
                // Ask for a complete (non-streamed) reply. Local servers need no key, but hosted
                // OpenAI-compatible endpoints (OpenCode Zen, Command Code, ...) take an optional one.
                body["stream"] = false
                if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }
            } else {
                headers["Authorization"] = "Bearer \(key)"
            }
            if config.provider == .openrouter {
                headers["X-Title"] = "Prisim"
            }
            guard URL(string: endpoint)?.host != nil else {
                throw agentError(-4, "Invalid \(config.provider.displayName) base URL: \(endpoint)")
            }
            request = try makeJSONRequest(endpoint, headers: headers, body: body)
            if config.provider == .ollama {
                // Local models can take a while to load and generate on modest hardware.
                request.timeoutInterval = 300
            }
            extract = { json in
                guard let choices = json["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any] else { return nil }
                return message["content"] as? String
            }

        case .anthropic:
            let anthropicContent: Any
            if let imageJPEG {
                anthropicContent = [[String: Any]](arrayLiteral:
                    ["type": "text", "text": user],
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": imageJPEG.base64EncodedString()]]
                )
            } else {
                anthropicContent = user
            }
            var body: [String: Any] = [
                "model": resolvedModel,
                "max_tokens": thinkingLevel != nil ? 8192 : 2048,
                "system": system,
                "messages": [["role": "user", "content": anthropicContent]]
            ]
            if let thinkingLevel {
                body["output_config"] = ["effort": thinkingLevel]
            }
            request = try makeJSONRequest(
                "https://api.anthropic.com/v1/messages",
                headers: ["x-api-key": key, "anthropic-version": "2023-06-01"],
                body: body
            )
            extract = { json in
                guard let blocks = json["content"] as? [[String: Any]] else { return nil }
                let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                return text.isEmpty ? nil : text
            }

        case .google:
            let encodedModel = resolvedModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? resolvedModel
            var generationConfig: [String: Any] = ["temperature": 0.2]
            if expectJSON { generationConfig["responseMimeType"] = "application/json" }
            if let thinkingLevel, !resolvedModel.hasPrefix("gemini-2.5") {
                generationConfig["thinkingConfig"] = ["thinkingLevel": thinkingLevel]
            }
            var googleParts: [[String: Any]] = [["text": user]]
            if let imageJPEG {
                googleParts.append(["inlineData": ["mimeType": "image/jpeg", "data": imageJPEG.base64EncodedString()]])
            }
            let body: [String: Any] = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": googleParts]],
                "generationConfig": generationConfig
            ]
            request = try makeJSONRequest(
                "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent",
                headers: ["x-goog-api-key": key],
                body: body
            )
            extract = { json in
                guard let candidates = json["candidates"] as? [[String: Any]],
                      let content = candidates.first?["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]] else { return nil }
                let text = parts.compactMap { $0["text"] as? String }.joined()
                return text.isEmpty ? nil : text
            }

        case .mac, .server:
            throw agentError(-4, "Bridge providers use the /step endpoint.")
        }

        let result: (Data, URLResponse)
        do {
            result = try await PrivacyNetwork.session.data(for: request)
        } catch let urlError as URLError where config.provider == .ollama && urlError.code != .cancelled {
            throw agentError(urlError.errorCode, Self.localServerErrorMessage(urlError, endpoint: request.url?.absoluteString ?? ""))
        }
        let (data, response) = result
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw agentError(http.statusCode, Self.apiErrorMessage(from: data, status: http.statusCode))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = extract(json) else {
            throw agentError(-2, "Unexpected response format from \(config.provider.displayName).")
        }
        return content
    }

    private func requestBridgeAction(from url: URL, bridgeToken: String, payload: [String: Any]) async throws -> AgentActionResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 50
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request, token: bridgeToken)
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await PrivacyNetwork.session.data(for: request)
        if let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
            if let decoded = try? JSONDecoder().decode(AgentActionResponse.self, from: data) {
                return decoded
            }
            let bodyText = String(data: data, encoding: .utf8) ?? "HTTP \(httpResp.statusCode)"
            throw agentError(httpResp.statusCode, bodyText)
        }

        return try JSONDecoder().decode(AgentActionResponse.self, from: data)
    }

    private func makeJSONRequest(_ urlString: String, headers: [String: String], body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: urlString) else { throw agentError(-4, "Invalid endpoint URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func agentError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "Prisim", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Builds the per-step user message from a DOM snapshot payload.
    private static func userPrompt(from payload: [String: Any]) -> String {
        let goal = payload["goal"] as? String ?? ""
        let pageURL = payload["url"] as? String ?? ""
        let title = payload["title"] as? String ?? ""
        let text = payload["text"] as? String ?? ""
        let step = payload["step"] as? Int ?? 1
        let elements = payload["elements"] ?? []
        let history = payload["history"] as? [String] ?? []
        let conversation = payload["conversation"] as? String ?? ""

        let historyBlock = history.isEmpty ? "" : "Previous Steps:\n" + history.suffix(6).map { "- \($0)" }.joined(separator: "\n") + "\n\n"
        let conversationBlock = conversation.isEmpty ? "" : "Earlier conversation (context only):\n\(conversation)\n\n"
        // `text` is the accessibility tree (see `captureSnapshot`); a snapshot without one falls back to JSON.
        var page = text
        if page.isEmpty, let data = try? JSONSerialization.data(withJSONObject: elements) {
            page = String(data: data, encoding: .utf8) ?? ""
        }
        var scrollLine = ""
        if let scroll = payload["scroll"] as? [String: Any], let y = scroll["y"] as? Int,
           let height = scroll["height"] as? Int, let viewport = scroll["viewport"] as? Int, height > viewport {
            scrollLine = "Scroll: \(y) of \(height - viewport)px\n"
        }

        return """
        \(conversationBlock)--- CURRENT STATE (Step \(step)) ---
        Goal: \(goal)
        URL: \(pageURL)
        Title: \(title)
        \(scrollLine)\(historyBlock)Page (accessibility tree, [eN] = element id N):
        \(page)

        Next action JSON:
        """
    }

    /// User message for read-only chat mode: the question plus the current page as context.
    private static func chatPrompt(question: String, conversation: String, payload: [String: Any]) -> String {
        let pageURL = payload["url"] as? String ?? ""
        let title = payload["title"] as? String ?? ""
        let text = String((payload["text"] as? String ?? "").prefix(12000))
        return """
        Current page (read-only context):
        Title: \(title)
        URL: \(pageURL)
        Page content (accessibility tree):
        \(text)

        \(conversation.isEmpty ? "" : "Conversation so far:\n\(conversation)\n\n")User message:
        \(question)
        """
    }

    private static func stripThinking(_ reply: String) -> String {
        if let thinkEnd = reply.range(of: "</think>") {
            return String(reply[thinkEnd.upperBound...]).trimmed
        }
        return reply.trimmed
    }

    /// Pulls the action JSON object out of a model reply (tolerates `<think>` blocks, code fences and prose).
    private static func parseAction(from reply: String) throws -> AgentActionResponse {
        var content = reply
        if let thinkEnd = content.range(of: "</think>") {
            content = String(content[thinkEnd.upperBound...])
        }
        content = content.trimmed
        if let firstBrace = content.firstIndex(of: "{"), let lastBrace = content.lastIndex(of: "}"), firstBrace < lastBrace {
            content = String(content[firstBrace...lastBrace])
        }
        guard let data = content.data(using: .utf8),
              let action = try? JSONDecoder().decode(AgentActionResponse.self, from: data) else {
            throw NSError(domain: "Prisim", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "Model did not return a valid action JSON: \(reply.prefix(160))"
            ])
        }
        return action
    }

    /// Human-readable hint when an Ollama / LM Studio / llama.cpp server can't be reached.
    private static func localServerErrorMessage(_ error: URLError, endpoint: String) -> String {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .timedOut:
            return "Couldn't reach the local model server at \(endpoint). Make sure Ollama (or LM Studio / llama.cpp) "
                + "is running and listening on your network (e.g. OLLAMA_HOST=0.0.0.0), and use your computer's "
                + "IP address instead of localhost when Prisim runs on an iPhone or iPad."
        case .appTransportSecurityRequiresSecureConnection:
            return "Plain-HTTP connections to \(endpoint) are blocked. Use a local network address (e.g. 192.168.x.x or name.local) or HTTPS."
        default:
            return "Local model server error: \(error.localizedDescription)"
        }
    }

    /// Reads `{"error": {"message": ...}}` (OpenAI / Anthropic / Gemini / DeepSeek) or falls back to the raw body.
    private static func apiErrorMessage(from data: Data, status: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let message = err["message"] as? String {
                return "HTTP \(status): \(message)"
            }
            if let message = json["error"] as? String {
                return "HTTP \(status): \(message)"
            }
        }
        let body = String(data: data, encoding: .utf8)?.trimmed ?? ""
        return body.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(body.prefix(300))"
    }

    #if DEBUG
    /// Simulator verification helper (`-AGTestPrisimFreeAI YES -AGPrisimFreeEndpoint <url>`): exercises both
    /// Browser Use (`auto-agent`) and Chat-only (`auto-fast`) paths through `PrivacyNetwork.session`.
    func runPrisimFreeAISelfTest() async {
        let baseConfig = AgentRunConfig(
            provider: .prisimFree,
            model: AgentDefaults.prisimFreeAutoModelID,
            apiKey: "",
            bridgeBaseURL: "",
            bridgeToken: "",
            systemPrompt: AgentDefaults.systemPrompt,
            maxSteps: AgentDefaults.maxSteps,
            browserUseEnabled: true
        )
        _ = try? await requestCompletion(
            config: baseConfig,
            model: baseConfig.resolvedModel,
            system: AgentDefaults.systemPrompt,
            user: "Test browser use",
            expectJSON: true
        )
        var chatConfig = baseConfig
        chatConfig.browserUseEnabled = false
        _ = try? await requestCompletion(
            config: chatConfig,
            model: chatConfig.resolvedModel,
            system: AgentDefaults.chatSystemPrompt,
            user: "Test chat only",
            expectJSON: false
        )
    }
    #endif
}

extension String {
    /// Whitespace/newline-trimmed copy.
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
