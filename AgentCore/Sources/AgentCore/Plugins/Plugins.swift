import CryptoKit
import Foundation

/// Claude Code plugins (U8): a folder that bundles skills, commands, agents, hooks and MCP servers, in Claude Code's
/// format (USABILITY_PLAN.md, "U8: the format, as read"). They're installed for the user, under
/// `~/.kurtkode/plugins/<name>/`, and apply in every project. Nothing in a plugin runs at install.
///
/// Its skills, commands and agents load once it's installed and turned on: they're text the user chose. Its hooks and
/// MCP servers, which run as the user outside the sandbox, load only once the user approved them (D3): the approval
/// covers a fingerprint of all of them together, so an update that changes any of them asks again.
public struct PluginRecord: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    /// As given: a git URL, or a folder it was copied from.
    public var source: String
    public var commit: String?
    /// The manifest's `version`, when it has one.
    public var version: String?
    public var enabled: Bool
    /// The fingerprint of the hooks and MCP servers the user approved.
    public var approved: String?
    public var added: Date
    public var updated: Date?
    public var id: String { name }

    public init(name: String, source: String, commit: String? = nil, version: String? = nil, enabled: Bool = true,
                approved: String? = nil, added: Date = Date(), updated: Date? = nil) {
        self.name = name
        self.source = source
        self.commit = commit
        self.version = version
        self.enabled = enabled
        self.approved = approved
        self.added = added
        self.updated = updated
    }

    /// The source is a git repository (else a folder that was copied).
    public var isGit: Bool { !source.hasPrefix("/") }
}

/// Where plugins live: `~/.kurtkode/plugins.json` (the list), `~/.kurtkode/plugins/<name>/` (each one's files) and
/// `~/.kurtkode/plugin-data/<name>/` (`CLAUDE_PLUGIN_DATA`, which survives updates).
public struct PluginStore: Sendable {
    public let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    public var file: URL { home.appending(path: ".kurtkode/plugins.json") }
    public var folder: URL { home.appending(path: ".kurtkode/plugins") }
    public func root(_ name: String) -> URL { folder.appending(path: name) }
    public func dataFolder(_ name: String) -> URL { home.appending(path: ".kurtkode/plugin-data/\(name)") }

    public func records() -> [PluginRecord] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return ((try? dec.decode([PluginRecord].self, from: data)) ?? []).sorted { $0.name < $1.name }
    }

    public func save(_ records: [PluginRecord]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try enc.encode(records.sorted { $0.name < $1.name }).write(to: file, options: .atomic)
    }

    public func change(_ name: String, _ edit: (inout PluginRecord) -> Void) throws {
        var all = records()
        guard let i = all.firstIndex(where: { $0.name == name }) else { throw ToolFailure("No plugin named \(name). \(Self.listHint)") }
        edit(&all[i])
        try save(all)
    }

    static let listHint = "kurtkode plugin list shows the installed ones."
}

/// One installed plugin, read from its folder.
public struct Plugin: Sendable, Hashable, Identifiable {
    public var record: PluginRecord
    public var root: URL
    public var data: URL
    public var description: String
    public var version: String?
    public var skills: [Skill] = []
    public var commands: [SlashCommand] = []
    public var agents: [AgentDefinition] = []
    /// Its hooks, `${CLAUDE_PLUGIN_ROOT}` and `${CLAUDE_PLUGIN_DATA}` filled in and set in each one's environment.
    public var hooks = HookConfig()
    /// Its MCP servers, named `plugin:<plugin>:<server>` as Claude Code names them, with substitutions made.
    public var servers: [String: MCPServerConfig] = [:]
    /// Environment variables its servers' configs read (`${GITHUB_TOKEN}`), for the approval.
    public var environmentRead: [String] = []
    /// What kurtkode skipped (events and hook types it doesn't have, LSP servers, output styles…).
    public var notes: [String] = []
    /// What couldn't be read.
    public var problems: [String] = []
    /// What an approval covers: every hook and server as the plugin's files give them.
    public var fingerprint = ""
    public var name: String { record.name }
    public var id: String { name }

    public var needsApproval: Bool { hooks.hasHooks || !servers.isEmpty }

    /// "15 skills, 1 hook": what it brings that kurtkode loads.
    public var contents: String {
        let parts = [(skills.count, "skill"), (commands.count, "command"), (agents.count, "agent"), (hooks.commands.count, "hook"),
                     (servers.count, "MCP server")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return parts.isEmpty ? "nothing kurtkode can load" : parts.joined(separator: ", ")
    }
    public var isApproved: Bool { !needsApproval || record.approved == fingerprint }

    /// What the user approves: every hook command with its event, and every server with what it runs or where it
    /// connects, its environment and headers.
    public var approvalLines: [String] {
        var lines = hooks.commands.map { "hook " + $0 }
        for (name, config) in servers.sorted(by: { $0.key < $1.key }) {
            lines.append("MCP server \(name): \(config.displayCommand)")
            lines += config.approvalDetails.filter { !$0.hasPrefix("${…}") }.map { "    " + $0 }
        }
        if !environmentRead.isEmpty {
            lines.append("Its servers read these environment variables: " + environmentRead.joined(separator: ", "))
        }
        return lines
    }
}

public enum Plugins {
    // MARK: Reading

    /// The plugins that are turned on, each read from its folder. `project` fills in `${CLAUDE_PROJECT_DIR}`.
    public static func enabled(home: URL = FileManager.default.homeDirectoryForCurrentUser, project: URL? = nil) -> [Plugin] {
        let store = PluginStore(home: home)
        return store.records().filter(\.enabled).compactMap { r in
            FileManager.default.fileExists(atPath: store.root(r.name).path) ? read(r, store: store, project: project) : nil
        }
    }

    /// Every installed plugin, on or off.
    public static func installed(home: URL = FileManager.default.homeDirectoryForCurrentUser, project: URL? = nil) -> [Plugin] {
        let store = PluginStore(home: home)
        return store.records().map { read($0, store: store, project: project) }
    }

    /// The manifest, if there is one; `.claude-plugin/plugin.json` only (other tools' manifests sit beside it).
    static func manifest(_ root: URL) throws -> [String: JSONValue]? {
        let url = root.appending(path: ".claude-plugin/plugin.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw ToolFailure(".claude-plugin/plugin.json isn't a JSON object.")
        }
        return o
    }

    /// Reads a plugin's folder. Nothing in it runs.
    public static func read(_ record: PluginRecord, store: PluginStore, project: URL? = nil) -> Plugin {
        let root = Workspace.canonical(store.root(record.name))
        var p = Plugin(record: record, root: root, data: store.dataFolder(record.name), description: "", version: record.version)
        let m: [String: JSONValue]
        do { m = try manifest(root) ?? [:] } catch {
            p.problems.append((error as? ToolFailure)?.message ?? "\(error)")
            return p
        }
        p.description = m["description"]?.stringValue ?? ""
        p.version = m["version"]?.stringValue ?? record.version
        let subs = substitutions(p, project: project)

        // Skills: skills/ and the manifest's paths (added); a lone SKILL.md at the root is one skill.
        var skillPlaces = [root.appending(path: "skills")]
        skillPlaces += paths(m["skills"], in: root, key: "skills", plugin: &p)
        if skillPlaces.allSatisfy({ !exists($0) }), exists(root.appending(path: "SKILL.md")) { skillPlaces = [root] }
        var seenSkills = Set<String>()
        for place in skillPlaces where exists(place) {
            let folders = exists(place.appending(path: "SKILL.md")) ? [place]
                : ((try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for folder in folders {
                guard var s = Skills.read(folder) else { continue }
                if folder == root, s.name == root.lastPathComponent.lowercased() { s.name = record.name }
                s.name = record.name + ":" + s.name
                s.substitutions = subs
                if seenSkills.insert(s.name).inserted { p.skills.append(s) }
            }
        }

        // Commands: commands/, unless the manifest names its own.
        if let spec = m["commands"] {
            if case .object(let map) = spec {
                for (key, value) in map.sorted(by: { $0.key < $1.key }) {
                    guard case .object(let o) = value else { continue }
                    let name = record.name + ":" + key.lowercased()
                    if let text = o["content"]?.stringValue {
                        p.commands.append(SlashCommands.custom(name: name, text: text, source: root.appending(path: ".claude-plugin/plugin.json"),
                                                               substitutions: subs, description: o["description"]?.stringValue,
                                                               argumentHint: o["argumentHint"]?.stringValue))
                    } else if let src = o["source"]?.stringValue, let url = inside(root, src),
                              let text = try? String(contentsOf: url, encoding: .utf8) {
                        p.commands.append(SlashCommands.custom(name: name, text: text, source: url, substitutions: subs,
                                                               description: o["description"]?.stringValue,
                                                               argumentHint: o["argumentHint"]?.stringValue))
                    } else {
                        p.problems.append("The command \(key) in plugin.json has no readable source or content.")
                    }
                }
            } else {
                for url in paths(spec, in: root, key: "commands", plugin: &p) {
                    p.commands += commandFiles(url, prefix: record.name, substitutions: subs)
                }
            }
        } else {
            p.commands = commandFiles(root.appending(path: "commands"), prefix: record.name, substitutions: subs)
        }

        // Agents: agents/, unless the manifest names its files.
        let agentFiles: [(URL, String)]
        if let spec = m["agents"] {
            agentFiles = paths(spec, in: root, key: "agents", plugin: &p).filter { $0.pathExtension.lowercased() == "md" }
                .map { ($0, $0.deletingPathExtension().lastPathComponent) }
        } else {
            agentFiles = markdown(under: root.appending(path: "agents"))
        }
        for (url, fallback) in agentFiles {
            guard let data = try? Data(contentsOf: url), data.count < 100_000 else { continue }
            let (meta, body) = SlashCommands.frontMatter(String(decoding: data, as: UTF8.self))
            var name = (meta["name"].map(Skills.unquote) ?? "").lowercased()
            if name.isEmpty || name.contains(":") || name.count > 256 { name = fallback.lowercased() }
            let tools = AgentDefinitions.list(meta["tools"])
            var agent = AgentDefinition(name: record.name + ":" + name,
                                        description: meta["description"].map(Skills.unquote) ?? "Agent from the \(record.name) plugin",
                                        instructions: substitute(body, subs), tools: tools?.isEmpty == true ? nil : tools,
                                        model: meta["model"].flatMap { $0.isEmpty || $0 == "inherit" ? nil : $0 }, source: url)
            agent.isolated = meta["isolation"]?.lowercased() == "worktree"
            p.agents.append(agent)
        }

        // Hooks: hooks/hooks.json, then the manifest's (a file, an inline event map, or a list of either).
        var rawHooks: [JSONValue] = []
        func addHookFile(_ url: URL) {
            guard let data = try? Data(contentsOf: url) else { return }
            guard case .object(let o)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                p.problems.append("\(relative(url, root)) isn't valid JSON.")
                return
            }
            guard let events = o["hooks"] else {
                if o["modules"] == nil { p.problems.append("\(relative(url, root)) has no \"hooks\" key.") }
                return
            }
            rawHooks.append(events)
        }
        addHookFile(root.appending(path: "hooks/hooks.json"))
        for item in m["hooks"].map({ $0.arrayValue ?? [$0] }) ?? [] {
            if case .string(let path) = item {
                if let url = inside(root, path) { addHookFile(url) } else { p.problems.append("The hooks path \(path) isn't inside the plugin.") }
            } else if case .object = item {
                rawHooks.append(item)
            }
        }
        let hookEnv = ["CLAUDE_PLUGIN_ROOT": root.path, "CLAUDE_PLUGIN_DATA": p.data.path]
        for events in rawHooks {
            let (config, skipped) = HookConfig.parse(events, env: hookEnv, substitutions: subs.filter { $0.key != "CLAUDE_PROJECT_DIR" })
            p.hooks.merge(config)
            p.notes += skipped
        }

        // MCP servers: .mcp.json, then the manifest's; a later one of the same name wins.
        var rawServers: [(String, JSONValue)] = []
        func addServers(_ value: JSONValue) {
            guard case .object(var o) = value else { return }
            if case .object(let wrapped)? = o["mcpServers"] { o = wrapped }
            for (name, config) in o.sorted(by: { $0.key < $1.key }) {
                guard case .object = config else { continue }
                rawServers.removeAll { $0.0 == name }
                rawServers.append((name, config))
            }
        }
        func addServerFile(_ url: URL) {
            guard let data = try? Data(contentsOf: url) else { return }
            guard let v = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                p.problems.append("\(relative(url, root)) isn't valid JSON.")
                return
            }
            addServers(v)
        }
        addServerFile(root.appending(path: ".mcp.json"))
        for item in m["mcpServers"].map({ $0.arrayValue ?? [$0] }) ?? [] {
            if case .string(let path) = item {
                let lower = path.lowercased()
                if lower.hasSuffix(".mcpb") || lower.hasSuffix(".dxt") || lower.hasPrefix("https://") {
                    p.notes.append("MCP bundles (\(path)) aren't supported.")
                } else if let url = inside(root, path) { addServerFile(url) }
                else { p.problems.append("The mcpServers path \(path) isn't inside the plugin.") }
            } else { addServers(item) }
        }
        var envNames = Set<String>()
        for (name, raw) in rawServers {
            guard let data = try? JSONEncoder().encode(raw), var config = try? JSONDecoder().decode(MCPServerConfig.self, from: data),
                  config.command != nil || config.url != nil else {
                p.problems.append("The MCP server \(name) has neither a command nor a URL.")
                continue
            }
            envNames.formUnion(variables(in: raw).subtracting(subs.keys))
            config = MCPConfigFile.expand(substitute(config, subs))
            if config.command != nil {
                config.env = (config.env ?? [:]).merging(subs.filter { $0.key != "CLAUDE_SKILL_DIR" }) { mine, _ in mine }
            }
            p.servers["plugin:\(record.name):\(name)"] = config
        }
        p.environmentRead = envNames.sorted()

        // What kurtkode doesn't take from a plugin, so `plugin info` can say.
        for (key, what) in [("lspServers", "LSP servers"), ("outputStyles", "output styles"), ("userConfig", "install-time options (userConfig)"),
                            ("channels", "channels"), ("dependencies", "dependencies")] where m[key] != nil {
            p.notes.append("Its \(what) aren't supported.")
        }
        for (dir, what) in [(".lsp.json", "LSP servers"), ("output-styles", "output styles"), ("bin", "bin/ commands"), ("monitors", "monitors")]
        where exists(root.appending(path: dir)) {
            p.notes.append("Its \(what) aren't supported.")
        }
        p.notes = Array(NSOrderedSet(array: p.notes)) as? [String] ?? p.notes

        // The fingerprint: the hooks and servers as written, before any substitution.
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let covered: JSONValue = .object(["hooks": .array(rawHooks), "servers": .object(Dictionary(rawServers, uniquingKeysWith: { $1 }))])
        p.fingerprint = SHA256.hash(data: (try? enc.encode(covered)) ?? Data()).map { String(format: "%02x", $0) }.joined()
        return p
    }

    /// What `${…}` stands for in a plugin's files.
    static func substitutions(_ p: Plugin, project: URL?) -> [String: String] {
        var subs = ["CLAUDE_PLUGIN_ROOT": p.root.path, "CLAUDE_PLUGIN_DATA": p.data.path]
        if let project { subs["CLAUDE_PROJECT_DIR"] = project.path }
        return subs
    }

    /// `${NAME}` replaced for the names given; anything else stays as written.
    public static func substitute(_ text: String, _ subs: [String: String]) -> String {
        guard text.contains("${") else { return text }
        var out = text
        for (k, v) in subs { out = out.replacingOccurrences(of: "${\(k)}", with: v) }
        return out
    }

    static func substitute(_ c: MCPServerConfig, _ subs: [String: String]) -> MCPServerConfig {
        var c = c
        c.command = c.command.map { substitute($0, subs) }
        c.args = c.args?.map { substitute($0, subs) }
        c.env = c.env?.mapValues { substitute($0, subs) }
        c.url = c.url.map { substitute($0, subs) }
        c.headers = c.headers?.mapValues { substitute($0, subs) }
        return c
    }

    /// The `${NAME}` (and `${NAME:-default}`) names in a JSON value's strings.
    static func variables(in v: JSONValue) -> Set<String> {
        switch v {
        case .string(let s):
            var out = Set<String>()
            var rest = Substring(s)
            while let open = rest.range(of: "${"), let close = rest[open.upperBound...].firstIndex(of: "}") {
                let body = rest[open.upperBound..<close]
                out.insert(String(body.split(separator: ":", maxSplits: 1).first ?? body))
                rest = rest[rest.index(after: close)...]
            }
            return out
        case .array(let a): return a.reduce(into: Set()) { $0.formUnion(variables(in: $1)) }
        case .object(let o): return o.values.reduce(into: Set()) { $0.formUnion(variables(in: $1)) }
        default: return []
        }
    }

    /// A manifest's component paths (`"./x"` or a list of them), each inside the plugin.
    static func paths(_ spec: JSONValue?, in root: URL, key: String, plugin: inout Plugin) -> [URL] {
        guard let spec else { return [] }
        let items = spec.arrayValue ?? [spec]
        var out: [URL] = []
        for item in items {
            guard case .string(let path) = item else { continue }
            if let url = inside(root, path) { out.append(url) }
            else { plugin.problems.append("The \(key) path \(path) isn't inside the plugin.") }
        }
        return out
    }

    /// `path` under `root`, or nil when it leaves it (`..`, an absolute path, or a symlink out).
    static func inside(_ root: URL, _ path: String) -> URL? {
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let url = root.appending(path: path).standardizedFileURL
        let real = url.resolvingSymlinksInPath().path
        let base = root.resolvingSymlinksInPath().path
        return real == base || real.hasPrefix(base + "/") ? url : nil
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func relative(_ url: URL, _ root: URL) -> String {
        let p = url.standardizedFileURL.path, r = root.standardizedFileURL.path + "/"
        return p.hasPrefix(r) ? String(p.dropFirst(r.count)) : url.lastPathComponent
    }

    /// `.md` files under `dir` (or `dir` itself, a file), with names whose subfolders add `:` parts.
    static func markdown(under dir: URL) -> [(URL, String)] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) else { return [] }
        guard isDir.boolValue else { return dir.pathExtension.lowercased() == "md" ? [(dir, dir.deletingPathExtension().lastPathComponent)] : [] }
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        let base = dir.standardizedFileURL.path
        var out: [(URL, String)] = []
        for case let url as URL in walker where url.pathExtension.lowercased() == "md" {
            let rel = url.standardizedFileURL.deletingPathExtension().path.dropFirst(base.count + 1)
            out.append((url, rel.split(separator: "/").joined(separator: ":")))
        }
        return out.sorted { $0.1 < $1.1 }
    }

    static func commandFiles(_ place: URL, prefix: String, substitutions subs: [String: String]) -> [SlashCommand] {
        markdown(under: place).compactMap { url, name in
            guard let data = try? Data(contentsOf: url), data.count < 100_000 else { return nil }
            return SlashCommands.custom(name: prefix + ":" + name.lowercased(), text: String(decoding: data, as: UTF8.self),
                                        source: url, substitutions: subs)
        }
    }

    // MARK: The scan

    /// Characters that hide text from a person reading a file but not from a model: zero-width characters, bidi
    /// controls, invisible math operators, Unicode tags (the Goose recipe attack). One line per file and line.
    public static func invisibleCharacters(in root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        let manifest = root.appending(path: ".claude-plugin/plugin.json")
        let files = (walker.compactMap { $0 as? URL }) + [manifest, root.appending(path: ".mcp.json")]
        for url in files {
            let ext = url.pathExtension.lowercased()
            guard ["md", "json", "sh", "py", "js", "ts", "mjs", "cjs", "txt", ""].contains(ext),
                  let data = try? Data(contentsOf: url), data.count < 2_000_000,
                  let text = String(data: data, encoding: .utf8) else { continue }
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let found = line.unicodeScalars.enumerated().filter { j, u in
                    !(i == 0 && j == 0 && u.value == 0xFEFF) && isInvisible(u.value)
                }.map { String(format: "U+%04X", $0.element.value) }
                if !found.isEmpty {
                    out.append("\(relative(url, root)):\(i + 1): " + Array(NSOrderedSet(array: found)).compactMap { $0 as? String }.joined(separator: ", "))
                }
            }
        }
        return Array(NSOrderedSet(array: out)).compactMap { $0 as? String }
    }

    static func isInvisible(_ v: UInt32) -> Bool {
        (0x200B...0x200F).contains(v) || (0x202A...0x202E).contains(v) || (0x2060...0x2064).contains(v)
            || (0x2066...0x2069).contains(v) || v == 0xFEFF || v == 0x00AD || v == 0x180E || (0xE0000...0xE007F).contains(v)
    }

    // MARK: Installing

    /// What `add` and `update` found: the plugin and what the scan warned about.
    public struct Installed: Sendable {
        public var plugin: Plugin
        public var warnings: [String]
        /// Its hooks or servers changed since the user approved them (an update), or were never approved.
        public var approvalNeeded: Bool { !plugin.isApproved }
    }

    /// A git URL for `owner/repo` (GitHub), a URL as given, or nil for a folder.
    static func gitURL(_ source: String) -> String? {
        if ["https://", "http://", "ssh://", "git@", "file://"].contains(where: { source.hasPrefix($0) }) { return source }
        let parts = source.split(separator: "/")
        if parts.count == 2, !source.hasPrefix("."), !source.hasPrefix("~"),
           parts.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } }),
           !FileManager.default.fileExists(atPath: source) {
            return "https://github.com/\(source).git"
        }
        return nil
    }

    /// Fetches `source` into a new folder beside the plugins: a shallow clone, or a copy of a folder.
    static func fetch(_ source: String, store: PluginStore) async throws -> (folder: URL, source: String, commit: String?) {
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        let incoming = store.folder.appending(path: ".incoming-\(UUID().uuidString.prefix(8))")
        if let url = gitURL(source) {
            do {
                _ = try await GitRepo(root: store.folder).git(["clone", "-q", "--depth", "1", "--", url, incoming.path], literalPaths: false)
            } catch {
                try? FileManager.default.removeItem(at: incoming)
                throw ToolFailure("Couldn't clone \(url): " + ((error as? LocalizedError)?.errorDescription ?? "\(error)"))
            }
            let commit = try? await GitRepo(root: incoming).git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (incoming, url, commit)
        }
        let path = (source as NSString).expandingTildeInPath
        let folder = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw ToolFailure("\(source) is neither a folder nor a git URL (or owner/repo on GitHub).")
        }
        try FileManager.default.copyItem(at: folder, to: incoming)
        try? FileManager.default.removeItem(at: incoming.appending(path: ".git"))
        return (incoming, folder.path, nil)
    }

    /// The plugin's name: the manifest's, else the source's last part. Throws for a marketplace (which names
    /// plugins rather than being one) and for a folder that holds no plugin.
    static func name(of folder: URL, source: String) throws -> String {
        let m = try manifest(folder)
        if m == nil, let data = try? Data(contentsOf: folder.appending(path: ".claude-plugin/marketplace.json")),
           case .object(let market)? = try? JSONDecoder().decode(JSONValue.self, from: data) {
            let entries = (market["plugins"]?.arrayValue ?? []).compactMap { e -> String? in
                guard case .object(let o) = e, let n = o["name"]?.stringValue else { return nil }
                return n
            }
            let shown = entries.prefix(12).joined(separator: ", ") + (entries.count > 12 ? ", …" : "")
            throw ToolFailure("\(source) is a marketplace (\(entries.count) plugins: \(shown)), not a plugin. Installing from a "
                + "marketplace isn't supported yet; a plugin kept in a folder of it can be added by that folder's path.")
        }
        let parts = ["skills", "commands", "agents", "hooks", ".mcp.json", "SKILL.md"]
        guard m != nil || parts.contains(where: { exists(folder.appending(path: $0)) }) else {
            throw ToolFailure("\(source) doesn't look like a plugin: no .claude-plugin/plugin.json, and none of skills/, commands/, "
                + "agents/, hooks/ or .mcp.json.")
        }
        var base = URL(fileURLWithPath: source).lastPathComponent
        if base.hasSuffix(".git") { base = String(base.dropLast(4)) }
        let name = (m?["name"]?.stringValue ?? base).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.hasPrefix("."), name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else {
            throw ToolFailure("The plugin's name \"\(name)\" can't be used: letters, digits, -, _ and . only.")
        }
        return name.lowercased()
    }

    /// Installs a plugin. Nothing in it runs. Its hooks and servers wait for `approve`.
    public static func add(_ source: String, store: PluginStore = PluginStore()) async throws -> Installed {
        let (incoming, resolved, commit) = try await fetch(source, store: store)
        do {
            let name = try name(of: incoming, source: resolved)
            guard !store.records().contains(where: { $0.name == name }) else {
                throw ToolFailure("A plugin named \(name) is installed already: kurtkode plugin update \(name), or remove it first.")
            }
            let dest = store.root(name)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: incoming, to: dest)
            let version = (try? manifest(dest))??["version"]?.stringValue
            var records = store.records()
            let record = PluginRecord(name: name, source: resolved, commit: commit, version: version)
            records.append(record)
            try store.save(records)
            return Installed(plugin: read(record, store: store), warnings: invisibleCharacters(in: dest))
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
    }

    /// Fetches the plugin again from its source and replaces its files. The approval holds if its hooks and servers
    /// are unchanged.
    public static func update(_ name: String, store: PluginStore = PluginStore()) async throws -> (Installed, changed: Bool) {
        guard let record = store.records().first(where: { $0.name == name }) else {
            throw ToolFailure("No plugin named \(name). \(PluginStore.listHint)")
        }
        let (incoming, _, commit) = try await fetch(record.source, store: store)
        do {
            let newName = try self.name(of: incoming, source: record.source)
            guard newName == name else { throw ToolFailure("Its source now names the plugin \(newName), not \(name).") }
            let dest = store.root(name)
            let old = dest.appendingPathExtension("old")
            try? FileManager.default.removeItem(at: old)
            if exists(dest) { try FileManager.default.moveItem(at: dest, to: old) }
            try FileManager.default.moveItem(at: incoming, to: dest)
            try? FileManager.default.removeItem(at: old)
            let version = (try? manifest(dest))??["version"]?.stringValue
            let changed = commit == nil || commit != record.commit
            try store.change(name) {
                $0.commit = commit
                $0.version = version
                $0.updated = Date()
            }
            let updated = store.records().first { $0.name == name } ?? record
            return (Installed(plugin: read(updated, store: store), warnings: invisibleCharacters(in: dest)), changed)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
    }

    /// Removes its files, its data folder and its entry.
    public static func remove(_ name: String, store: PluginStore = PluginStore()) throws {
        guard store.records().contains(where: { $0.name == name }) else { throw ToolFailure("No plugin named \(name). \(PluginStore.listHint)") }
        try? FileManager.default.removeItem(at: store.root(name))
        try? FileManager.default.removeItem(at: store.dataFolder(name))
        try store.save(store.records().filter { $0.name != name })
    }

    /// Approves its hooks and servers as they are now.
    public static func approve(_ plugin: Plugin, store: PluginStore = PluginStore()) throws {
        try store.change(plugin.name) { $0.approved = plugin.fingerprint }
    }

    public static func setEnabled(_ name: String, _ on: Bool, store: PluginStore = PluginStore()) throws {
        try store.change(name) { $0.enabled = on }
    }

    /// Plugins that are on but whose hooks or servers wait for approval: what a session says once.
    public static func pendingNote(_ plugins: [Plugin]) -> String? {
        let waiting = plugins.filter { !$0.isApproved }.map(\.name)
        guard !waiting.isEmpty else { return nil }
        return "The plugin\(waiting.count == 1 ? "" : "s") \(waiting.joined(separator: ", ")) \(waiting.count == 1 ? "has" : "have") hooks "
            + "or MCP servers waiting for your approval; until then only \(waiting.count == 1 ? "its" : "their") skills, commands and "
            + "agents load. Approve with kurtkode plugin approve NAME, or in Settings → Plugins."
    }
}

