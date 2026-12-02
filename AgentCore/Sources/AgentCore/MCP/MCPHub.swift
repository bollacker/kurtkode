import CryptoKit
import Foundation

/// A tool from an MCP server, offered to the model as `mcp__<server>__<tool>`. Outside tools can do
/// anything, so they count as actions: they ask in Ask and Accept Edits, and aren't offered in Plan mode.
public struct MCPTool: Tool {
    public let server: String
    public let toolName: String
    /// What the model calls it: `exposedName`, or with a hash of the server and tool when that name is taken (see
    /// `MCPHub.allTools`).
    public private(set) var name: String
    public let description: String
    public let parameters: JSONValue
    public let risk = ToolRisk.execute
    /// The server says it changes nothing (`ToolInfo.readOnly`).
    public let readOnly: Bool
    let client: MCPClient

    init(server: String, info: MCPClient.ToolInfo, client: MCPClient) {
        self.server = server
        readOnly = info.readOnly
        toolName = info.name
        name = Self.exposedName(server: server, tool: info.name)
        description = "[\(server) MCP server] " + (info.description.isEmpty ? info.name : info.description)
        // Models and servers alike expect an object schema; some servers omit the type.
        if case .object(var o) = info.inputSchema {
            if o["type"] == nil { o["type"] = "object" }
            if o["properties"] == nil { o["properties"] = .object([:]) }
            parameters = .object(o)
        } else {
            parameters = ["type": "object", "properties": .object([:])]
        }
        self.client = client
    }

    static func cleanName(_ s: String) -> String { String(s.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }) }

    /// `mcp__server__tool` with only [A-Za-z0-9_-] (what OpenAI-style APIs accept), at most 64 characters.
    static func exposedName(server: String, tool: String) -> String {
        let full = "mcp__\(cleanName(server))__\(cleanName(tool))"
        guard full.count > 64 else { return full }
        let hash = SHA256.hash(data: Data(full.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        return String(full.prefix(57)) + "_" + hash
    }

    /// Another name for a tool whose exposed name another server's tool already has (`a.b` and `a_b` both clean to
    /// `a_b`): the name cut to 57 characters plus a hash of the exact server and tool names, so it's stable across runs.
    func renamedForCollision(salt: Int = 0) -> MCPTool {
        var copy = self
        let key = "\(server)\u{0}\(toolName)" + (salt == 0 ? "" : "\u{0}\(salt)")
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        copy.name = String(Self.exposedName(server: server, tool: toolName).prefix(57)) + "_" + hash
        return copy
    }

    public func summary(_ args: ToolArguments) -> String {
        Self.summary(server: server, tool: toolName, args)
    }

    static func summary(server: String, tool: String, _ args: ToolArguments) -> String {
        let json = TextToolCalls.encode(.object(args.values))
        return "\(server): \(tool) " + (json.count > 70 ? String(json.prefix(67)) + "…" : json)
    }

    /// For a stored call whose server may not be running any more: "server: tool {args}" from the name.
    public static func summary(forCallNamed name: String, arguments: String) -> String? {
        if name == MCPCallTool.toolName || name == MCPSearchTool.toolName {
            let args = (try? ToolArguments(json: arguments)) ?? ToolArguments()
            return name == MCPCallTool.toolName ? MCPCallTool(catalog: MCPCatalog(tools: [])).summary(args)
                : MCPSearchTool(catalog: MCPCatalog(tools: [])).summary(args)
        }
        guard name.hasPrefix("mcp__") else { return nil }
        let parts = name.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return nil }
        let args = (try? ToolArguments(json: arguments)) ?? ToolArguments()
        return summary(server: parts[0], tool: parts[1...].joined(separator: "__"), args)
    }

    public func preview(_ args: ToolArguments, context: ToolContext) async throws -> ToolPreview? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = (try? enc.encode(JSONValue.object(args.values))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return .call(title: "\(toolName) on the \(server) MCP server", arguments: json)
    }

    public func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        let result: MCPClient.CallResult
        do { result = try await client.callTool(toolName, arguments: .object(args.values)) }
        catch MCPError.unauthorized(let u) { throw MCPError.transport(MCPHub.signInNote(server, u)) }
        let (images, notes) = Self.images(result.images, context: context)
        let body = ([result.text] + notes).filter { !$0.isEmpty }.joined(separator: "\n")
        let (text, truncated) = BashTool.capHeadTail(body.isEmpty ? "(no output)" : body, maxBytes: context.maxOutputBytes)
        var out = ToolOutput(text: result.isError ? "Error from \(server): " + text : text, isError: result.isError, truncated: truncated)
        out.images = images
        return out
    }

    /// At most this many images from one call go to the model.
    static let maxImages = 4

    /// A result's images, saved for the model as `read_file`'s are (they follow the turn's results in a message), and
    /// a line for each saying where it went, or why it didn't.
    static func images(_ found: [MCPClient.Image], context: ToolContext) -> ([ImageAttachment], [String]) {
        var saved: [ImageAttachment] = [], notes: [String] = []
        for (i, image) in found.enumerated() {
            guard i < maxImages else {
                notes.append("[\(found.count - maxImages) more image\(found.count - maxImages == 1 ? "" : "s") not shown: at most \(maxImages) a call.]")
                break
            }
            guard let dir = context.imagesDirectory, context.acceptsImages else {
                notes.append("[The server returned an image (\(image.mimeType)), and this model can't see images.]")
                continue
            }
            guard let a = try? ImageStore.save(image.data, in: dir) else {
                notes.append("[The server returned an image (\(image.mimeType)) that couldn't be decoded.]")
                continue
            }
            saved.append(a)
            notes.append("[An image, \(a.width)×\(a.height): it's in the next message.]")
        }
        return (saved, notes)
    }
}

/// The MCP servers for one project (plus the user's own): reads the config, starts the servers the user
/// trusts, and serves their tools. Project servers wait for approval.
public actor MCPHub {
    /// The tools that read a server's resources: one tool for all the servers, so their names don't say which.
    static let resourceTools = ["mcp_list_resources", "mcp_read_resource"]

    public enum State: Sendable, Hashable {
        case disabled
        case needsApproval
        case starting
        case ready
        case failed(String)
        /// A remote server that wants an OAuth sign-in (U5), or a new one: its token was refused and can't be renewed,
        /// or it needs more access than the token has.
        case needsLogin(String)
    }

    public struct Status: Sendable, Hashable, Identifiable {
        public var entry: MCPServerEntry
        public var state: State
        public var toolNames: [String] = []
        public var serverInfo: String?
        public var id: String { entry.id }
    }

    public let workspace: URL?
    let home: URL
    let approvals: MCPApprovals
    private var statuses: [String: Status] = [:]
    private var order: [String] = []
    /// Servers from outside the config files: an editor's, sent over ACP (U17). Joined after the files' servers, a
    /// name already taken there skipped; set before `reload`.
    public private(set) var extra: [MCPServerEntry] = []
    public func setExtra(_ entries: [MCPServerEntry]) { extra = entries }
    private var clients: [String: MCPClient] = [:]
    /// Bumped by every start and stop of a server, by name: a start that finishes (connecting can take a minute)
    /// after another start, a stop or the server's removal from the config closes its client instead of keeping it.
    private var generations: [String: Int] = [:]
    private var tools: [String: [MCPTool]] = [:]
    private var resourceServers: Set<String> = []
    private var prompts: [String: [MCPClient.PromptInfo]] = [:]
    private let promptList = PromptList()
    private var serverInstructions: [String: String] = [:]
    private var configError: String?
    private var changed: (@Sendable () -> Void)?

    /// The token for an HTTP server (from the Keychain, by server name and host).
    let token: @Sendable (MCPServerEntry) -> String?
    let httpSession: URLSession
    /// OAuth sign-ins (U5), by server name and host.
    public let oauth: MCPOAuth.Store
    let lockDirectory: URL

    public init(workspace: URL?, approvals: MCPApprovals, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                token: @escaping @Sendable (MCPServerEntry) -> String? = MCPHub.keychainToken, httpSession: URLSession = .shared,
                oauth: MCPOAuth.Store = MCPOAuth.Store(), lockDirectory: URL = ChatGPTPlan.lockDirectory) {
        self.workspace = workspace
        self.approvals = approvals
        self.home = home
        self.token = token
        self.httpSession = httpSession
        self.oauth = oauth
        self.lockDirectory = lockDirectory
    }

    /// What to tell the user when a server refused a request: how to sign in to it by name.
    static func signInNote(_ server: String, _ u: MCPError.Unauthorized) -> String {
        let how = "kurtkode mcp login \(server) (or Settings → MCP → Sign In…)"
        if u.needsMoreScope {
            return "\(server) needs more access for this (\(u.challenge?.scope.map { "scope \($0)" } ?? "another scope")). Sign in again "
                + "to grant it: \(how)."
        }
        return (u.sentToken ? "\(server) didn't accept its sign-in, and it couldn't be renewed. Sign in again: "
                            : "\(server) needs you to sign in: ") + how + "."
    }

    func tokenSource(_ entry: MCPServerEntry) -> MCPOAuth.TokenSource? {
        guard let url = entry.config.url else { return nil }
        return MCPOAuth.TokenSource(server: entry.name, url: url, store: oauth, session: httpSession, lockDirectory: lockDirectory)
    }

    /// Whether a server has a saved OAuth sign-in.
    public func isSignedIn(_ name: String) -> Bool {
        guard let entry = statuses[name]?.entry else { return false }
        return tokenSource(entry)?.signedIn ?? false
    }

    /// Signs in to a server in the browser (`open`), keeps the credentials, and restarts it. `status` hears the URL.
    public func login(_ name: String, clientSecret: String? = nil, timeout: TimeInterval = 600,
                      status: @escaping @Sendable (String) -> Void = { _ in }, open: @escaping @Sendable (URL) -> Void) async throws {
        guard let entry = statuses[name]?.entry else { throw MCPError.config("No MCP server named \(name).") }
        guard entry.config.isHTTP, let url = entry.config.url else { throw MCPError.config("\(name) isn't a remote (http) server.") }
        guard approvals.isApproved(entry, workspace: workspace) else {
            throw MCPError.config("Approve the project's server \(name) before signing in to it.")
        }
        let previous = oauth.load(server: name, url: url)
        let c = try await MCPOAuth.signIn(server: name, config: entry.config, previous: previous, clientSecret: clientSecret,
                                          session: httpSession, timeout: timeout, status: status, open: open)
        try oauth.save(c, server: name, url: url)
        await restart(name)
    }

    /// Deletes a server's sign-in (telling its authorization server when it can) and restarts it. A note when the
    /// authorization server didn't confirm it.
    @discardableResult
    public func logout(_ name: String) async -> String? {
        guard let entry = statuses[name]?.entry, let url = entry.config.url else { return nil }
        let note = await MCPOAuth.signOut(server: name, url: url, store: oauth, session: httpSession)
        await restart(name)
        return note
    }

    public static let keychainToken: @Sendable (MCPServerEntry) -> String? = { entry in
        guard let url = entry.config.url else { return nil }
        return KeychainStore.mcp.secret(account: KeychainStore.mcpAccount(server: entry.name, url: url))
    }

    /// Called (from any thread) whenever a server's state or tools change.
    public func onChange(_ handler: @escaping @Sendable () -> Void) { changed = handler }

    public var statusList: [Status] { order.compactMap { statuses[$0] } }
    public var configProblem: String? { configError }

    /// Every ready server's tools, and the two that read resources when a server has any. Names are unique: cleaning
    /// can make two tools' names the same (`a.b` and `a_b`, or server `x` with tool `y__z` and server `x__y` with tool
    /// `z`), and providers refuse a request that offers two tools by one name. The later one gets a hashed name, and
    /// since each `MCPTool` carries its own client, calling it by that name reaches the right server.
    public var allTools: [any Tool] {
        var taken = Set(Self.resourceTools), seen = Set<String>(), own: [any Tool] = []
        for tool in order.flatMap({ tools[$0] ?? [] }) {
            guard seen.insert("\(tool.server)\u{0}\(tool.toolName)").inserted else { continue }   // a server listing a tool twice
            var unique = tool, salt = 0
            while taken.contains(unique.name) {
                unique = tool.renamedForCollision(salt: salt)
                salt += 1
            }
            taken.insert(unique.name)
            own.append(unique)
        }
        let servers = clients.filter { resourceServers.contains($0.key) }
        return servers.isEmpty ? own : own + [MCPResourceList(servers: servers), MCPResourceRead(servers: servers)]
    }

    /// The tools a run offers (U6): `allTools`, or with the MCP tools behind `mcp_search` and `mcp_call` (`MCPOffer`),
    /// and the note listing deferred tools the session's history doesn't have yet.
    public func offer(mode: MCPToolMode, history: [ChatMessage]) -> (tools: [any Tool], note: String?) {
        let configured = statuses.values.contains { $0.state != .disabled }
        return MCPOffer.offer(allTools, mode: mode, history: history, configured: configured)
    }

    /// The running servers' prompts as slash commands (U7), readable without waiting: the command lists are built as
    /// the user types. A name two prompts clean to goes to the first.
    public nonisolated var promptCommands: [SlashCommand] { promptList.lock.withLock { promptList.commands } }

    private func publishPrompts() {
        var seen = Set<String>()
        let commands = order.flatMap { name in (prompts[name] ?? []).map { MCPPrompts.command(server: name, $0) } }
            .filter { seen.insert($0.name).inserted }
        promptList.lock.withLock { promptList.commands = commands }
    }

    /// A prompt filled in by its server.
    public func prompt(server: String, name: String, arguments: [String: String]) async throws -> MCPClient.Prompt {
        guard let client = clients[server] else { throw ToolFailure("the \(server) MCP server isn't running") }
        return try await client.getPrompt(name, arguments: arguments)
    }

    private func refreshPrompts(_ name: String) async {
        guard let client = clients[name], let list = try? await client.listPrompts() else { return }
        prompts[name] = list
        publishPrompts()
        changed?()
    }

    /// What servers want the agent told, by server: their `instructions`.
    public var instructions: [(server: String, text: String)] {
        order.compactMap { name in serverInstructions[name].map { (name, $0) } }
    }

    /// A message for the model with what servers say about themselves and it hasn't been told yet, or nil. Marked as theirs:
    /// the user approved the server, not everything it says.
    public func instructionNote(alreadySent messages: [ChatMessage]) -> String? {
        let new = instructions.filter { i in !messages.contains { $0.contextNote == true && $0.content.contains(Self.noteHeader(i.server)) } }
        guard !new.isEmpty else { return nil }
        return new.map { Self.noteHeader($0.server) + "\n" + $0.text }.joined(separator: "\n\n")
    }

    static func noteHeader(_ server: String) -> String { "[What the \(server) MCP server says about using it:]" }

    /// Re-reads the config files: starts new or changed servers that are trusted, stops removed ones.
    public func reload() async {
        let entries: [MCPServerEntry]
        do {
            let fromFiles = try MCPConfigFile.load(workspace: workspace, home: home)
            entries = fromFiles + extra.filter { e in !fromFiles.contains { $0.name == e.name } }
            configError = nil
        } catch {
            configError = error.localizedDescription
            changed?()
            return
        }
        let names = Set(entries.map(\.name))
        for name in order where !names.contains(name) { await stop(name, forget: true) }
        order = entries.map(\.name)
        await withTaskGroup(of: Void.self) { group in
            for entry in entries {
                let same = statuses[entry.name]?.entry == entry
                if same, clients[entry.name] != nil || statuses[entry.name]?.state == .starting { continue }
                if !same { await stop(entry.name, forget: false) }
                group.addTask { await self.startIfAllowed(entry) }
            }
        }
        changed?()
    }

    private func startIfAllowed(_ entry: MCPServerEntry) async {
        if entry.config.disabled == true { set(entry, .disabled); return }
        if entry.config.isLegacySSE {
            set(entry, .failed("This server uses MCP's older HTTP+SSE transport, which kurtkode doesn't support. If it also "
                               + "offers Streamable HTTP (often a URL ending in /mcp), use \"type\": \"http\" with that URL."))
            return
        }
        guard approvals.isApproved(entry, workspace: workspace) else { set(entry, .needsApproval); return }
        await start(entry)
    }

    private func start(_ entry: MCPServerEntry) async {
        let generation = (generations[entry.name] ?? 0) + 1
        generations[entry.name] = generation
        set(entry, .starting)
        let transport: MCPTransport
        if entry.config.isHTTP, let raw = entry.config.url {
            guard let url = URL(string: raw), url.scheme == "https" || url.scheme == "http" else {
                set(entry, .failed("\(raw) isn't an http(s) URL."))
                return
            }
            var headers = entry.config.headers ?? [:]
            // The config's own Authorization header wins; then an OAuth sign-in; then the Keychain token.
            var authorizer: HTTPTransport.Authorizer?, source: MCPOAuth.TokenSource?
            if !headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
                if let s = tokenSource(entry), s.signedIn {
                    source = s
                    authorizer = { rejected in try await s.token(rejected: rejected) }
                } else if let token = token(entry), !token.isEmpty {
                    headers["Authorization"] = "Bearer \(token)"
                }
            }
            // A token over plain http can be read by anyone on the way, so it goes only to this machine.
            if url.scheme == "http", !HTTPTransport.isLoopback(url),
               authorizer != nil || headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
                set(entry, .failed("\(raw) is plain http, and kurtkode won't send this server's token unencrypted to another "
                                   + "machine. Use an https URL (or a server on localhost)."))
                return
            }
            transport = HTTPTransport(url: url, headers: headers, session: httpSession, authorizer: authorizer,
                                      stepUp: source.map { s -> @Sendable (String?) -> Void in { scope in s.noteStepUp(scope) } })
        } else if let command = entry.config.command, !command.isEmpty {
            transport = StdioTransport(command: command, arguments: entry.config.args ?? [], environment: entry.config.env ?? [:],
                                       cwd: workspace)
        } else {
            set(entry, .failed("No command or url given."))
            return
        }
        let client = MCPClient(transport: transport)
        /// Whether this start is still the one wanted: no later start or stop, and the server is still configured.
        func current() -> Bool { generations[entry.name] == generation && order.contains(entry.name) }
        do {
            let info = try await client.connect()
            let list = try await client.listTools()
            guard current() else { await client.close(); return }
            if let old = clients[entry.name], old !== client { await old.close() }
            clients[entry.name] = client
            tools[entry.name] = list.map { MCPTool(server: entry.name, info: $0, client: client) }
            if info.hasResources { resourceServers.insert(entry.name) }
            if info.hasPrompts {
                prompts[entry.name] = (try? await client.listPrompts()) ?? []
                publishPrompts()
            }
            serverInstructions[entry.name] = info.instructions.flatMap { $0.isEmpty ? nil : String($0.prefix(4000)) }
            var s = Status(entry: entry, state: .ready)
            s.toolNames = list.map(\.name)
            s.serverInfo = "\(info.name) \(info.version)"
            statuses[entry.name] = s
            let name = entry.name
            await client.onToolsChanged { [weak self] in Task { await self?.refreshTools(name) } }
            await client.onPromptsChanged { [weak self] in Task { await self?.refreshPrompts(name) } }
            await client.onClosed { [weak self, weak client] why in
                Task { if let client { await self?.serverStopped(name, client, why) } }
            }
            changed?()
        } catch MCPError.unauthorized(let u) where !(entry.config.headers ?? [:]).keys.contains(where: { $0.lowercased() == "authorization" }) {
            // Signing in can fix this; a config's own header can't be replaced by one.
            await client.close()
            if current() { set(entry, .needsLogin(Self.signInNote(entry.name, u))) }
        } catch {
            await client.close()
            if current() { set(entry, .failed(error.localizedDescription)) }
        }
    }

    private func refreshTools(_ name: String) async {
        guard let client = clients[name], let list = try? await client.listTools() else { return }
        tools[name] = list.map { MCPTool(server: name, info: $0, client: client) }
        statuses[name]?.toolNames = list.map(\.name)
        changed?()
    }

    /// A ready server's connection ended by itself (it exited or dropped the connection): its tools go, and the
    /// status says so, until it's restarted.
    private func serverStopped(_ name: String, _ client: MCPClient, _ why: String) {
        guard let current = clients[name], current === client, let entry = statuses[name]?.entry else { return }
        clients[name] = nil
        tools[name] = nil
        resourceServers.remove(name)
        serverInstructions[name] = nil
        prompts[name] = nil
        publishPrompts()
        set(entry, .failed("Stopped. \(why)\nRestart it to use its tools again."))
    }

    private func set(_ entry: MCPServerEntry, _ state: State) {
        var s = statuses[entry.name] ?? Status(entry: entry, state: state)
        s.entry = entry
        s.state = state
        if state != .ready { s.toolNames = [] }
        statuses[entry.name] = s
        changed?()
    }

    private func stop(_ name: String, forget: Bool) async {
        generations[name, default: 0] += 1
        tools[name] = nil
        resourceServers.remove(name)
        serverInstructions[name] = nil
        prompts[name] = nil
        publishPrompts()
        if let c = clients.removeValue(forKey: name) { await c.close() }
        if forget { statuses[name] = nil }
    }

    /// Trusts a project server (for its exact command) and starts it.
    public func approve(_ name: String) async throws {
        guard let entry = statuses[name]?.entry, let workspace else { return }
        try approvals.approve(entry, workspace: workspace)
        await start(entry)
    }

    public func restart(_ name: String) async {
        guard let entry = statuses[name]?.entry else { return }
        await stop(name, forget: false)
        await startIfAllowed(entry)
    }

    /// Waits (up to `timeout`) while any server is still starting, so the first request sees its tools.
    public func waitForStartup(timeout: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(timeout)
        while statuses.values.contains(where: { $0.state == .starting }), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    public func shutdown() async {
        for name in Array(clients.keys) { await stop(name, forget: false) }
    }
}

/// Lists what the MCP servers offer as resources (documents, records), by server.
struct MCPResourceList: Tool {
    let servers: [String: MCPClient]
    let name = MCPHub.resourceTools[0]
    let description = "List the resources MCP servers offer: their URIs, names and descriptions. Read one with mcp_read_resource."
    let parameters: JSONValue = ["type": "object", "properties": .object([:])]
    let risk = ToolRisk.execute

    func summary(_ args: ToolArguments) -> String { "List MCP resources" }

    func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        var lines: [String] = []
        for (name, client) in servers.sorted(by: { $0.key < $1.key }) {
            do {
                for r in try await client.listResources() {
                    lines.append("\(name)  \(r.uri)  \(r.name)" + (r.description.isEmpty ? "" : ": " + r.description))
                }
            } catch { lines.append("\(name): \(error.localizedDescription)") }
        }
        let (text, truncated) = BashTool.capHeadTail(lines.isEmpty ? "No resources." : lines.joined(separator: "\n"), maxBytes: context.maxOutputBytes)
        return ToolOutput(text: text, truncated: truncated)
    }
}

/// Reads one MCP resource.
struct MCPResourceRead: Tool {
    let servers: [String: MCPClient]
    let name = MCPHub.resourceTools[1]
    let description = "Read a resource from an MCP server, by the server's name and the resource's URI (see mcp_list_resources)."
    let parameters: JSONValue = [
        "type": "object",
        "properties": ["server": ["type": "string"], "uri": ["type": "string"]],
        "required": ["server", "uri"],
    ]
    let risk = ToolRisk.execute

    func summary(_ args: ToolArguments) -> String { "Read \(args.string("uri") ?? "?") from \(args.string("server") ?? "?")" }

    func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        let server = try args.require("server")
        guard let client = servers[server] else { throw ToolFailure("there's no MCP server called \(server) with resources") }
        let text = try await client.readResource(try args.require("uri"))
        let (capped, truncated) = BashTool.capHeadTail(text.isEmpty ? "(empty)" : text, maxBytes: context.maxOutputBytes)
        return ToolOutput(text: capped, truncated: truncated)
    }
}

/// The prompt commands, behind a lock so they can be read without waiting on the hub.
final class PromptList: @unchecked Sendable {
    let lock = NSLock()
    var commands: [SlashCommand] = []
}
