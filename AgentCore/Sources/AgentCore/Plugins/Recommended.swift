import Foundation

/// U9: a short list of add-ons that work well with kurtkode, each added with one action and nothing bundled. The list is
/// fixed here; nothing is fetched to build it. Each is one of three kinds: an MCP server written into the user's own
/// `~/.kurtkode/mcp.json`, a Claude Code plugin added through `Plugins.add`, or a setup command run in one project.
public struct Recommended: Sendable, Identifiable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Written into `~/.kurtkode/mcp.json` under the entry's id.
        case mcpServer(MCPServerConfig)
        /// Added with `Plugins.add(source)`; the plugin's name is the entry's id.
        case plugin(source: String)
        /// Run in a project folder. `marker` paths, relative to the folder, all exist once it has run there.
        case projectSetup(command: [String], markers: [String])
    }

    public let id: String
    public let title: String
    public let summary: String
    public let homepage: String
    public let kind: Kind
    /// What to do after adding it, one line.
    public let next: String

    public init(id: String, title: String, summary: String, homepage: String, kind: Kind, next: String) {
        self.id = id
        self.title = title
        self.summary = summary
        self.homepage = homepage
        self.kind = kind
        self.next = next
    }

    public var kindLabel: String {
        switch kind {
        case .mcpServer: "MCP server"
        case .plugin: "plugin"
        case .projectSetup: "project setup"
        }
    }

    /// spec-kit's version, pinned so one click runs a known release.
    public static let specKitVersion = "1.4.2"

    public static let all: [Recommended] = [
        Recommended(
            id: "context7", title: "Context7",
            summary: "Current, version-specific documentation and code examples for libraries, looked up as the model works.",
            homepage: "https://github.com/upstash/context7",
            kind: .mcpServer(MCPServerConfig(type: "http", url: "https://mcp.context7.com/mcp")),
            next: "Works without a key. For higher rate limits, get a free key at context7.com/dashboard and give it with "
                + "Settings → MCP → Set Token… (or \"headers\": {\"Authorization\": \"Bearer ${CONTEXT7_API_KEY}\"} in ~/.kurtkode/mcp.json)."),
        Recommended(
            id: "github", title: "GitHub",
            summary: "GitHub's own MCP server: repositories, issues, pull requests and Actions.",
            homepage: "https://github.com/github/github-mcp-server",
            kind: .mcpServer(MCPServerConfig(type: "http", url: "https://api.githubcopilot.com/mcp/")),
            next: "GitHub doesn't let apps register themselves, so sign in with an OAuth app you register "
                + "(github.com/settings/developers, callback http://127.0.0.1:PORT/callback; give its client id and port when "
                + "adding), then kurtkode mcp login github --client-secret, or Settings → MCP → Sign In…. Or use a personal "
                + "access token with Set Token…."),
        Recommended(
            id: "superpowers", title: "superpowers",
            summary: "Skills for brainstorming, planning, test-driven development, debugging and review, by Jesse Vincent.",
            homepage: "https://github.com/obra/superpowers",
            kind: .plugin(source: "obra/superpowers"),
            next: "Its skills load now. Its SessionStart hook runs only once you approve it: kurtkode plugin approve superpowers, "
                + "or Settings → Plugins → Review and Approve…."),
        Recommended(
            id: "spec-kit", title: "spec-kit",
            summary: "GitHub's spec-driven development: specify, plan, tasks, implement, as skills in one project.",
            homepage: "https://github.com/github/spec-kit",
            kind: .projectSetup(command: ["uvx", "--from", "specify-cli==\(specKitVersion)", "specify", "init", "--here", "--force",
                                          "--non-interactive", "--ignore-agent-tools", "--integration", "claude", "--script", "sh"],
                                markers: [".specify", ".claude/skills/speckit-specify/SKILL.md"]),
            next: "Start a chat in the project and use /speckit-constitution, then /speckit-specify with what you want built."),
    ]

    public static func named(_ id: String, in catalog: [Recommended] = all) -> Recommended? {
        catalog.first { $0.id.lowercased() == id.lowercased() }
    }

    // MARK: state

    public enum State: Sendable, Equatable {
        case notAdded
        case added(String)
        /// It can't be told without a project (a project setup with no folder).
        case needsProject
    }

    public func state(home: URL = FileManager.default.homeDirectoryForCurrentUser, project: URL? = nil) -> State {
        switch kind {
        case .mcpServer(let config):
            guard let servers = try? Self.userServers(home: home) else { return .notAdded }
            if let mine = servers[id] {
                return .added(mine.url == config.url ? "in ~/.kurtkode/mcp.json" : "a server named \(id) is in ~/.kurtkode/mcp.json, at another URL")
            }
            if let other = servers.first(where: { $0.value.url == config.url }) { return .added("in ~/.kurtkode/mcp.json as \(other.key)") }
            return .notAdded
        case .plugin:
            guard let record = PluginStore(home: home).records().first(where: { $0.name == id }) else { return .notAdded }
            return .added(record.enabled ? "installed" : "installed, turned off")
        case .projectSetup(_, let markers):
            guard let project else { return .needsProject }
            let there = markers.allSatisfy { FileManager.default.fileExists(atPath: project.appending(path: $0).path) }
            return there ? .added("set up in \(project.lastPathComponent)") : .notAdded
        }
    }

    // MARK: adding an MCP server

    /// The user's servers as written (no `${…}` expansion). Throws when the file isn't valid JSON.
    static func userServers(home: URL) throws -> [String: MCPServerConfig] {
        let file = MCPConfigFile.userFile(home: home)
        guard let data = try? Data(contentsOf: file) else { return [:] }
        do { return try JSONDecoder().decode(MCPConfigFile.File.self, from: data).mcpServers ?? [:] }
        catch { throw ToolFailure("\(file.path) isn't valid JSON, so nothing was added: \(error.localizedDescription)") }
    }

    /// Adds a server to `~/.kurtkode/mcp.json`, keeping everything else in the file. Returns what it did.
    public static func addServer(_ name: String, _ config: MCPServerConfig,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> String {
        let file = MCPConfigFile.userFile(home: home)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: file), !data.allSatisfy({ [0x20, 0x0a, 0x0d, 0x09].contains($0) }) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ToolFailure("\(file.path) isn't a valid MCP config (a JSON object), so nothing was added. Fix it and try again.")
            }
            root = object
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        if root["mcpServers"] != nil, root["mcpServers"] as? [String: Any] == nil {
            throw ToolFailure("\(file.path)'s mcpServers isn't an object, so nothing was added.")
        }
        let existing = try userServers(home: home)
        if let mine = existing[name] {
            if mine.url == config.url && mine.command == config.command { return "\(name) is in \(file.path) already." }
            throw ToolFailure("\(file.path) has a different server named \(name) (\(mine.displayCommand)); nothing was added.")
        }
        if let url = config.url, let other = existing.first(where: { $0.value.url == url }) {
            return "\(file.path) has that server already, as \(other.key)."
        }
        let encoded = try JSONEncoder().encode(config)
        servers[name] = try JSONSerialization.jsonObject(with: encoded)
        root["mcpServers"] = servers
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (out + Data("\n".utf8)).write(to: file, options: .atomic)
        return "Added \(name) to \(file.path)."
    }

    /// GitHub's server with the user's registered OAuth app, when one is given.
    public static func withSignInApp(_ config: MCPServerConfig, clientID: String?, callbackPort: Int?) -> MCPServerConfig {
        let id = clientID?.trimmingCharacters(in: .whitespaces)
        guard id?.isEmpty == false || callbackPort != nil else { return config }
        var c = config
        c.oauth = MCPServerConfig.OAuth(clientId: id?.isEmpty == false ? id : nil, callbackPort: callbackPort)
        return c
    }

    // MARK: running a project setup

    /// The command's program as found on the login shell's PATH, or nil.
    public static func find(_ program: String, path: String = LoginShell.path()) -> String? {
        if program.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: program) ? program : nil }
        for dir in path.split(separator: ":") {
            let candidate = String(dir) + "/" + program
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// The command as the user would read it, to confirm.
    public static func display(_ command: [String]) -> String {
        command.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    public struct SetupResult: Sendable {
        public var ok: Bool
        public var output: String
        /// How it ended, when not ok: "exit 3", "stopped by signal 9", "stopped after 10 minutes", "stopped".
        public var ending: String = ""
    }

    /// Runs a project setup in `project`, with the login shell's PATH, streaming its output. Up to 10 minutes.
    public static func runSetup(_ command: [String], in project: URL, path: String = LoginShell.path(),
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                onOutput: @escaping @Sendable (String) -> Void = { _ in }) async throws -> SetupResult {
        guard let program = command.first else { throw ToolFailure("No command.") }
        guard let executable = find(program, path: path) else {
            throw ToolFailure(program == "uvx"
                ? "uvx isn't on your PATH. spec-kit runs with uv: install it (https://docs.astral.sh/uv/getting-started/installation/), then try again."
                : "\(program) isn't on your PATH.")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.path, isDirectory: &isDir), isDir.boolValue else {
            throw ToolFailure("\(project.path) isn't a folder.")
        }
        var env = environment
        env["PATH"] = path
        env["NO_COLOR"] = "1"
        let collected = Collected()
        let result = try await Subprocess.run([executable] + command.dropFirst(), cwd: project.path, environment: env, timeout: 600) { data in
            let text = String(decoding: data, as: UTF8.self)
            collected.append(text)
            onOutput(text)
        }
        let ok = result.exitCode == 0 && !result.timedOut && !result.cancelled
        let ending = result.timedOut ? "stopped after 10 minutes" : result.cancelled ? "stopped"
            : result.exitCode.map { "exit \($0)" } ?? "stopped by signal \(result.signal ?? 0)"
        return SetupResult(ok: ok, output: collected.text, ending: ok ? "" : ending)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func append(_ s: String) { lock.withLock { value += s } }
        var text: String { lock.withLock { value } }
    }
}
