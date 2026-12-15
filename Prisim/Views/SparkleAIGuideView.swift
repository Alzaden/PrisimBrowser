import SwiftUI

/// Settings → AI → Spark AI Guide: how to run Spark for free, how to add API keys, and how the
/// Antigravity Local / Cloud Bridge works.
struct SparkleAIGuideView: View {
    var body: some View {
        List {
            Section {
                Text("Spark can chat about the page you're on and, with Browser Use, act on it for you. "
                     + "Pick where its answers come from in Settings → AI → Provider. Several options cost nothing.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .listRowBackground(Color.clear)
            }

            freeMethodsSection
            apiKeysSection
            bridgeSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Spark AI Guide")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Free methods

    private var freeMethodsSection: some View {
        Section {
            GuideItem(
                title: "Prisim Free AI",
                icon: "sparkles",
                tint: .purple,
                badge: "Free · Default",
                steps: [
                    "Works out of the box with no account and no API key needed.",
                    "Automatically uses auto-agent for Browser Use actions and auto-fast for quick chat replies.",
                    "Disabled automatically in Private tabs when Disable AI in Private Tabs is on."
                ]
            )

            GuideItem(
                title: "Apple On-Device",
                icon: "apple.logo",
                tint: .primary,
                badge: "Free · Private",
                steps: [
                    "Needs iOS 26 or later on an Apple Intelligence–capable iPhone or iPad, with Apple Intelligence turned on in the Settings app.",
                    "Choose Provider → Apple On-Device. No account and no API key.",
                    "Runs 100% on your device using Apple's FoundationModels framework. Its context is small, so long pages are shortened."
                ]
            )

            GuideItem(
                title: "OpenRouter Free Models",
                icon: "arrow.triangle.branch",
                tint: .orange,
                badge: "Free",
                steps: [
                    "Create a free account at openrouter.ai.",
                    "Open Keys (openrouter.ai/keys) and create an API key (it starts with sk-or-).",
                    "In Prisim, choose Provider → OpenRouter and paste the key.",
                    "Under Model, pick any model whose ID ends in \":free\", for example deepseek/deepseek-chat-v3-0324:free. Free models need no credits but are rate-limited."
                ]
            )

            GuideItem(
                title: "Local / Custom OpenAI",
                icon: "server.rack",
                tint: .teal,
                badge: "Free",
                steps: [
                    "Install Ollama on your Mac or PC (ollama.com) and download a model, e.g. ollama pull llama3.2.",
                    "Let it accept connections from your network: start it with OLLAMA_HOST=0.0.0.0 ollama serve.",
                    "Find your computer's IP address (e.g. System Settings → Wi-Fi → Details on a Mac).",
                    "In Prisim, choose Provider → Local / Custom OpenAI and set Server Base URL to http://<your-mac-ip>:11434/v1, then type the model name.",
                    "Your iPhone and computer must be on the same Wi-Fi. LM Studio and llama.cpp work too (any OpenAI-compatible server).",
                    "You can also run opencode serve (or any other OpenAI-compatible local server) and point Server Base URL to it."
                ]
            )

            GuideItem(
                title: "OpenCode or Command Code (No Computer)",
                icon: "key.horizontal",
                tint: .mint,
                badge: nil,
                steps: [
                    "Use them right on your phone: choose Provider → Local / Custom OpenAI.",
                    "For OpenCode Zen, set Server Base URL to https://opencode.ai/zen/v1. For Command Code, use its OpenAI-compatible base URL.",
                    "Paste your OpenCode or Command Code key into API Key (Optional) and type a model ID they offer.",
                    "Prefer your computer's CLI? Start the Local / Cloud Bridge with AG_BRIDGE_BACKEND=opencode or AG_BRIDGE_BACKEND=cmd (see below)."
                ]
            )
        } header: {
            Text("Free Methods")
        }
    }

    // MARK: - API keys

    private var apiKeysSection: some View {
        Section {
            GuideItem(
                title: "Add an API Key",
                icon: "key.fill",
                tint: .yellow,
                badge: nil,
                steps: [
                    "Create a key on the provider's website (links below).",
                    "In Settings → AI, choose that provider under Provider.",
                    "Paste the key into the API Key field. Then pick a model, or type any model ID the provider supports."
                ]
            )

            providerRow("DeepSeek", icon: "water.waves", where: "platform.deepseek.com → API Keys", prefix: "sk-...")
            providerRow("OpenAI", icon: "circle.hexagongrid", where: "platform.openai.com/api-keys", prefix: "sk-...")
            providerRow("Anthropic", icon: "asterisk", where: "console.anthropic.com → API Keys", prefix: "sk-ant-...")
            providerRow("Google Gemini", icon: "diamond", where: "aistudio.google.com/apikey", prefix: "AIza...")
            providerRow("OpenRouter", icon: "arrow.triangle.branch", where: "openrouter.ai/keys", prefix: "sk-or-...")
        } header: {
            Text("API Keys")
        } footer: {
            Label("All keys are stored locally in the iOS Keychain on this device. They're sent only to the provider you chose, never anywhere else.",
                  systemImage: "lock.shield.fill")
        }
    }

    private func providerRow(_ name: String, icon: String, where location: String, prefix: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.purple)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body.weight(.medium))
                Text(location)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(prefix)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Antigravity Bridge

    private var bridgeSection: some View {
        Section {
            GuideItem(
                title: "How the Bridge Works",
                icon: "point.3.connected.trianglepath.dotted",
                tint: .indigo,
                badge: nil,
                steps: [
                    "ag_bridge.py is a small, zero-dependency Python server that comes with Prisim.",
                    "Prisim sends it the current page; the bridge asks the Antigravity CLI (antigravity or agy) on that computer and returns Spark's next step.",
                    "It uses your Antigravity models and quota, so there's no API key to add in Prisim. Your quota shows in Settings → AI."
                ]
            )

            GuideItem(
                title: "Use Claude Code, Codex, OpenCode, or Command Code",
                icon: "terminal",
                tint: .purple,
                badge: nil,
                steps: [
                    "The bridge can also run Claude Code, Codex, OpenCode, or Command Code instead of Antigravity. Install and sign in to that CLI on the same computer.",
                    "Pick it when you start the bridge: AG_BRIDGE_BACKEND=claude python3 ag_bridge.py (or codex, opencode, cmd, agy).",
                    "Without AG_BRIDGE_BACKEND, the bridge uses Antigravity if it's installed, otherwise the first CLI it finds: Claude Code, then Codex, then OpenCode, then Command Code. Quota display works only with Antigravity."
                ]
            )

            GuideItem(
                title: "Local Bridge",
                icon: "laptopcomputer",
                tint: .blue,
                badge: "Same Wi-Fi",
                steps: [
                    "On your Mac, install and sign in to the Antigravity CLI.",
                    "In Terminal, start the bridge: python3 ag_bridge.py (it listens on port 8765).",
                    "In Prisim, choose Provider → Local Bridge.",
                    "Set Local Bridge URL to http://<your-mac-name>.local:8765 or http://<your-mac-ip>:8765.",
                    "Keep your iPhone on the same Wi-Fi as the Mac. Leave AG_BRIDGE_TOKEN unset for the Local Bridge."
                ]
            )

            GuideItem(
                title: "Cloud Bridge",
                icon: "cloud",
                tint: .cyan,
                badge: "Anywhere",
                steps: [
                    "Run ag_bridge.py on a server or in a GitHub Codespace that has the Antigravity CLI.",
                    "Choose a secret and start it with: AG_BRIDGE_TOKEN=<your-secret> python3 ag_bridge.py",
                    "Expose port 8765 over HTTPS (in Codespaces, make the forwarded port public) and copy its URL.",
                    "In Prisim, choose Provider → Cloud Bridge, paste the URL into Cloud Server URL and the same secret into Server Secret Token."
                ]
            )
        } header: {
            Text("Antigravity Bridge Guide")
        } footer: {
            Text("Bridge requests carry the page's text and elements. Use a token on any bridge that's reachable from the internet.")
        }
    }
}

/// One titled, numbered set of steps in the guide.
private struct GuideItem: View {
    let title: String
    let icon: String
    let tint: Color
    let badge: String?
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 24)
                Text(title)
                    .font(.headline)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14), in: Capsule())
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1).")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundColor(.secondary)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(step)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 34)
        }
        .padding(.vertical, 6)
    }
}
