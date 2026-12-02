import AgentCore
import Darwin
import Foundation

/// U17: `kurtkode acp`, the agent behind the Agent Client Protocol (v1) for editors such as Zed. One process serves
/// many sessions; each is a `CLISession` for its folder, so runs, tools, sandbox, MCP, hooks and session files are the
/// CLI's. See USABILITY_PLAN.md, "U17 design".
public final class ACPServer: @unchecked Sendable {
    public static let protocolVersion = 1
    /// Built-in commands that make sense from an editor: they answer in text or send a message.
    static let builtInsOverACP: Set<String> = ["compact", "context", "skills", "memory", "agents", "good", "bad", "rename",
                                               "init", "research", "retry"]

    let settings: AppSettings
    let options: CLIOptions
    let makeClient: CLISession.ClientFactory
    let wire: ACPWire
    private let lock = NSLock()
    private var initialized = false
    private var clientNotices = false
    private var sessions: [String: ACPSession] = [:]

    public init(settings: AppSettings, options: CLIOptions, wire: ACPWire,
                makeClient: @escaping CLISession.ClientFactory = { ChatClient(endpoint: $0, apiKey: $1) }) {
        self.settings = settings
        var o = options
        o.printMode = true
        o.continueLast = false
        o.resume = nil
        self.options = o
        self.wire = wire
        self.makeClient = makeClient
    }

    // MARK: Messages

    /// One message from the client. Requests are answered here, except `session/prompt`, which runs in a task of its
    /// own so `session/cancel` and other requests get through while it runs.
    public func handle(_ message: JSONValue) async {
        guard let method = message["method"]?.text else {
            wire.deliver(message)
            return
        }
        let id = message["id"]
        let params = message["params"] ?? [:]
        guard let id else {
            await notification(method, params)
            return
        }
        guard method == "initialize" || lock.withLock({ initialized }) else {
            wire.fail(id, code: -32600, "Call initialize first.")
            return
        }
        do {
            switch method {
            case "initialize": wire.respond(id, initialize(params))
            case "authenticate": wire.respond(id, [:])
            // The session's commands go out after its id does: a client may drop updates for a session it doesn't know.
            case "session/new":
                let (result, s) = try await newSession(params)
                wire.respond(id, result)
                s.relay.update(["sessionUpdate": "available_commands_update", "availableCommands": commands(s.cli)])
            case "session/load", "session/resume":
                let (result, s) = try await openSession(params, replay: method == "session/load")
                wire.respond(id, result)
                s.relay.update(["sessionUpdate": "available_commands_update", "availableCommands": commands(s.cli)])
            case "session/prompt": try startPrompt(id, params)
            case "session/set_mode": wire.respond(id, try await setMode(params))
            case "session/close": wire.respond(id, await close(params["sessionId"]?.text ?? ""))
            case "session/list": wire.respond(id, try await list(params))
            default: wire.fail(id, code: -32601, "kurtkode doesn't have \(method).")
            }
        } catch let e as ACPError {
            wire.fail(id, code: e.code, e.message, data: e.data)
        } catch {
            wire.fail(id, code: -32603, (error as? CLISession.Failure)?.message ?? error.localizedDescription)
        }
    }

    func notification(_ method: String, _ params: JSONValue) async {
        switch method {
        case "session/cancel":
            session(params["sessionId"]?.text)?.cancel()
        case "$/cancel_request":
            break   // Requests here end quickly; a prompt is cancelled with session/cancel.
        default:
            break
        }
    }

    struct ACPError: Error {
        var code: Int
        var message: String
        var data: JSONValue?
        static func params(_ m: String) -> ACPError { ACPError(code: -32602, message: m) }
        static func unknown(_ sid: String) -> ACPError {
            ACPError(code: -32002, message: "No session \(sid) here.", data: ["sessionId": .string(sid)])
        }
    }

    func session(_ id: String?) -> ACPSession? { id.flatMap { id in lock.withLock { sessions[id] } } }

    // MARK: initialize

    func initialize(_ params: JSONValue) -> JSONValue {
        let notices = params["clientCapabilities"]?["session"]?["notices"]
        lock.withLock {
            initialized = true
            clientNotices = notices?.object != nil
        }
        return [
            "protocolVersion": .number(Double(Self.protocolVersion)),
            "agentInfo": ["name": "kurtkode", "title": "kurtkode", "version": "0.1"],
            "agentCapabilities": [
                "loadSession": true,
                "promptCapabilities": ["image": true, "audio": false, "embeddedContext": true],
                "mcpCapabilities": ["http": true, "sse": false],
                "sessionCapabilities": ["list": [:], "resume": [:], "close": [:]],
            ],
            "authMethods": [],
        ]
    }

    // MARK: Sessions

    func folder(_ params: JSONValue) throws -> URL {
        guard let cwd = params["cwd"]?.text, cwd.hasPrefix("/") else { throw ACPError.params("cwd must be an absolute path.") }
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &dir), dir.boolValue else {
            throw ACPError.params("\(cwd) isn't a folder.")
        }
        return URL(fileURLWithPath: cwd, isDirectory: true)
    }

    /// The editor's MCP servers (`mcpServers`): stdio, or http with headers.
    static func clientServers(_ params: JSONValue) throws -> [MCPServerEntry] {
        try (params["mcpServers"]?.array ?? []).map { s in
            guard let name = s["name"]?.text, !name.isEmpty else { throw ACPError.params("An MCP server needs a name.") }
            func pairs(_ v: JSONValue?) -> [String: String]? {
                guard let list = v?.array, !list.isEmpty else { return nil }
                return Dictionary(list.compactMap { p in p["name"]?.text.map { ($0, p["value"]?.text ?? "") } }, uniquingKeysWith: { _, b in b })
            }
            switch s["type"]?.text {
            case "http"?:
                guard let url = s["url"]?.text else { throw ACPError.params("The MCP server \(name) needs a url.") }
                return MCPServerEntry(name: name, config: MCPServerConfig(type: "http", url: url, headers: pairs(s["headers"])), scope: .client)
            case "sse"?:
                throw ACPError.params("kurtkode doesn't take SSE MCP servers (\(name)); its capabilities say so.")
            default:
                guard let command = s["command"]?.text else { throw ACPError.params("The MCP server \(name) needs a command.") }
                return MCPServerEntry(name: name, config: MCPServerConfig(command: command, args: s["args"]?.array?.compactMap(\.text) ?? [],
                                                                          env: pairs(s["env"])), scope: .client)
            }
        }
    }

    func newSession(_ params: JSONValue) async throws -> (JSONValue, ACPSession) {
        let root = try folder(params)
        let servers = try Self.clientServers(params)
        let cli = try await CLISession(settings: settings, workspace: root, options: options, makeClient: makeClient)
        let s = await start(cli, servers: servers)
        return (["sessionId": .string(s.id), "modes": ACPMapping.modes(current: cli.mode)], s)
    }

    func openSession(_ params: JSONValue, replay: Bool) async throws -> (JSONValue, ACPSession) {
        guard let sid = params["sessionId"]?.text, !sid.isEmpty else { throw ACPError.params("sessionId is missing.") }
        let root = try folder(params)
        let s: ACPSession
        if let open = session(sid) {
            s = open
        } else {
            var o = options
            o.resume = sid
            let cli: CLISession
            do { cli = try await CLISession(settings: settings, workspace: root, options: o, makeClient: makeClient) }
            catch let f as CLISession.Failure where f.message.hasPrefix("No session") { throw ACPError.unknown(sid) }
            guard cli.session.header.id.uuidString.caseInsensitiveCompare(sid) == .orderedSame else { throw ACPError.unknown(sid) }
            s = await start(cli, servers: try Self.clientServers(params))
        }
        if replay { s.relay.replay(s.cli.session.messages) }
        return (["modes": ACPMapping.modes(current: s.cli.mode)], s)
    }

    /// Wires a new session to the client: approvals, events, MCP servers.
    func start(_ cli: CLISession, servers: [MCPServerEntry]) async -> ACPSession {
        cli.interactive = true
        let sid = cli.session.header.id.uuidString
        let relay = ACPRelay(sessionID: sid, wire: wire, root: cli.root, notices: lock.withLock { clientNotices },
                             contextSize: { [weak cli] in cli?.contextLimit })
        let s = ACPSession(id: sid, cli: cli, relay: relay)
        let wire = wire, root = cli.root
        cli.onEvent = { relay.event($0) }
        cli.approve = { request in
            let r = await wire.request("session/request_permission", [
                "sessionId": .string(sid), "toolCall": ACPMapping.permissionCall(request, root: root), "options": ACPMapping.options(for: request)])
            return ACPMapping.decision(r, request: request)
        }
        cli.presentPlan = { proposal in
            var text = proposal.plan
            if let f = proposal.file { text += "\n\n(Saved in \(f.path).)" }
            let r = await wire.request("session/request_permission", [
                "sessionId": .string(sid),
                "toolCall": ["toolCallId": .string(proposal.callID ?? "plan"), "title": "Ready to carry out the plan", "kind": "switch_mode",
                             "content": [ACPMapping.textContent(text)]],
                "options": ACPMapping.planOptions()])
            return ACPMapping.planDecision(r)
        }
        if options.mcp { s.waitingMCP = await cli.startMCP(extra: servers) }
        lock.withLock { sessions[sid] = s }
        return s
    }

    func commands(_ cli: CLISession) -> JSONValue {
        let all = SlashCommands.all(workspace: cli.root, builtinSkills: cli.builtinSkills) + (cli.hub?.promptCommands ?? [])
        var seen: Set<String> = []
        let list: [JSONValue] = all.compactMap { c in
            guard !c.isBuiltIn || Self.builtInsOverACP.contains(c.name), seen.insert(c.name).inserted else { return nil }
            var o: [String: JSONValue] = ["name": .string(c.name), "description": .string(c.description)]
            if !c.argumentHint.isEmpty { o["input"] = ["hint": .string(c.argumentHint)] }
            return .object(o)
        }
        return .array(list)
    }

    func setMode(_ params: JSONValue) async throws -> JSONValue {
        let sid = params["sessionId"]?.text ?? ""
        guard let s = session(sid) else { throw ACPError.unknown(sid) }
        guard let m = params["modeId"]?.text.flatMap(PermissionMode.init(rawValue:)) else { throw ACPError.params("No such mode.") }
        try await s.cli.setMode(m)
        return [:]
    }

    func close(_ sid: String) async -> JSONValue {
        guard let s = lock.withLock({ sessions.removeValue(forKey: sid) }) else { return [:] }
        s.cancel()
        await s.task?.value
        await s.cli.hub?.shutdown()
        return [:]
    }

    static let pageSize = 100

    func list(_ params: JSONValue) async throws -> JSONValue {
        let all = try await settings.sessionStore.list()
        let filtered = params["cwd"]?.text.map { cwd in
            all.filter { CLISession.sameFolder($0.workspace, URL(fileURLWithPath: cwd).standardizedFileURL) || $0.workspace == cwd }
        } ?? all.filter { $0.workspace != nil }
        var start = 0
        if let cursor = params["cursor"]?.text {
            guard cursor.hasPrefix("kk:"), let n = Int(cursor.dropFirst(3)), n >= 0 else { throw ACPError.params("That cursor isn't one of kurtkode's.") }
            start = n
        }
        let page = filtered.dropFirst(start).prefix(Self.pageSize)
        let iso = ISO8601DateFormatter()
        var result: [String: JSONValue] = ["sessions": .array(page.map { s in
            ["sessionId": .string(s.id.uuidString), "cwd": .string(s.workspace ?? ""), "title": .string(s.title),
             "updatedAt": .string(iso.string(from: s.updatedAt)), "_meta": ["messageCount": .number(Double(s.messageCount)), "model": .string(s.model)]]
        })]
        if start + page.count < filtered.count { result["nextCursor"] = .string("kk:\(start + page.count)") }
        return .object(result)
    }

    // MARK: Prompts

    func startPrompt(_ id: JSONValue, _ params: JSONValue) throws {
        let sid = params["sessionId"]?.text ?? ""
        guard let s = session(sid) else { throw ACPError.unknown(sid) }
        guard let blocks = params["prompt"]?.array else { throw ACPError.params("prompt must be a list of content blocks.") }
        guard s.begin() else { throw ACPError.params("A prompt is already running in this session; cancel it first.") }
        let wire = wire
        s.setTask(Task {
            do {
                let stop = try await self.runPrompt(s, blocks)
                s.relay.finishTurn()
                if let note = ACPMapping.stopNote(stop) { s.relay.say("\n\n" + note) }
                s.relay.sendUsage(spent: await s.cli.spentSoFar())
                wire.respond(id, ["stopReason": .string(s.wasCancelled ? "cancelled" : ACPMapping.stopReason(stop))])
            } catch {
                s.relay.finishTurn()
                if s.wasCancelled { wire.respond(id, ["stopReason": "cancelled"]) }
                else { wire.fail(id, code: -32603, (error as? CLISession.Failure)?.message ?? error.localizedDescription) }
            }
            s.end()
        })
    }

    /// One prompt turn: what waits for approval (first turn only), the message, a command or the run.
    func runPrompt(_ s: ACPSession, _ blocks: [JSONValue]) async throws -> AgentStop? {
        let cli = s.cli
        if !s.askedStartup {
            s.askedStartup = true
            await askStartupApprovals(s)
        }
        let prompt = ACPMapping.prompt(blocks, root: cli.root)
        for note in prompt.notes { s.relay.say(note + "\n\n") }
        if !prompt.images.isEmpty {
            if cli.acceptsImages {
                let dir = settings.sessionStore.imagesDirectory(for: cli.session.header)
                cli.pendingImages += prompt.images.compactMap { try? ImageStore.save($0, in: dir) }
            } else {
                s.relay.say("\(cli.model) can't see images, so \(prompt.images.count == 1 ? "the image was" : "the images were") left out.\n\n")
            }
        }
        var text = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !cli.pendingImages.isEmpty else { return .completed }
        if text.isEmpty { text = "[An image.]" }
        if let (name, arguments) = SlashCommands.parse(text) {
            switch try await command(name, arguments, s) {
            case .reply(let answer):
                s.relay.say(answer)
                return .completed
            case .send(let message): text = message
            case .stop(let stop): return stop
            }
        }
        return try await cli.send(text)
    }

    enum CommandResult { case reply(String), send(String), stop(AgentStop?) }

    func command(_ name: String, _ arguments: String, _ s: ACPSession) async throws -> CommandResult {
        let cli = s.cli
        let all = SlashCommands.all(workspace: cli.root, builtinSkills: cli.builtinSkills) + (cli.hub?.promptCommands ?? [])
        guard let command = all.first(where: { $0.name == name }) else {
            return .reply("There's no /\(name) command here.")
        }
        switch command.kind {
        case .custom(let template, _):
            return .send(SlashCommands.expand(template, arguments: arguments))
        case .mcpPrompt(let server, let prompt, let promptArguments):
            guard let hub = cli.hub else { return .reply("MCP is off in this session.") }
            do {
                let values = try MCPPrompts.values(promptArguments, typed: arguments, command: name)
                let filled = try await hub.prompt(server: server, name: prompt, arguments: values)
                if !filled.images.isEmpty, cli.acceptsImages {
                    let dir = settings.sessionStore.imagesDirectory(for: cli.session.header)
                    cli.pendingImages += filled.images.compactMap { try? ImageStore.save($0.data, in: dir) }
                }
                guard !filled.text.isEmpty || !cli.pendingImages.isEmpty else { return .reply("The \(server) MCP server's \(prompt) prompt came back empty.") }
                return .send(filled.text.isEmpty ? "[The \(prompt) prompt's images.]" : filled.text)
            } catch let f as ToolFailure {
                return .reply(f.message)
            }
        case .builtIn:
            switch name {
            case "init": return .send(SlashCommands.initPrompt)
            case "research":
                let (run, refusal) = cli.startResearch(arguments)
                guard let run else { return .reply(refusal ?? "") }
                s.relay.say("Researching; the report goes to \(run.report).\n\n")
                return .send(run.prompt)
            case "retry": return .stop(try await cli.retry())
            case "compact": return .reply(try await cli.compact(focus: arguments))
            case "context": return .reply(cli.contextSummary)
            case "skills": return .reply(Skills.listing(root: cli.root, builtin: cli.builtinSkills))
            case "memory": return .reply(Memory.listing(root: cli.workspace.root))
            case "agents": return .reply(await cli.agentsSummary())
            case "good", "bad": return .reply(await cli.rateLatestRun(up: name == "good", note: arguments))
            case "rename":
                let title = arguments.trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty else { return .reply("Usage: /rename TITLE") }
                try await cli.rename(title)
                s.relay.update(["sessionUpdate": "session_info_update", "title": .string(title)])
                return .reply("Renamed to \"\(title)\".")
            default:
                return .reply("/\(name) is in kurtkode's command line and app; it isn't available from an editor.")
            }
        }
    }

    // MARK: What waits for approval

    struct Pending {
        var title: String
        var lines: [String]
        var approve: () async throws -> Void
        var restartsServers = false
    }

    /// Before the first message: a plugin's hooks and servers, the project's MCP servers, hooks and allow rules, each
    /// asked about as a call of its own. Allow saves the approval as the CLI's yes does; anything else skips it for
    /// this session.
    func askStartupApprovals(_ s: ACPSession) async {
        let cli = s.cli
        var items: [Pending] = []
        for plugin in Plugins.enabled(project: cli.root) where !plugin.isApproved {
            items.append(Pending(title: "Allow the plugin \(plugin.name)'s hooks and MCP servers", lines: plugin.approvalLines,
                                 approve: { try Plugins.approve(plugin) }, restartsServers: options.mcp))
        }
        for w in s.waitingMCP {
            let where_ = w.entry.config.isHTTP
                ? "A remote server: the agent's calls to its tools send their arguments to \(URL(string: w.entry.config.url ?? "")?.host() ?? "it")."
                : "It runs as a program on this Mac, outside the sandbox."
            items.append(Pending(title: "Start this project's MCP server \(w.entry.name)",
                                 lines: [w.entry.config.displayCommand] + w.entry.config.approvalDetails + [where_],
                                 approve: { try await cli.approveMCP(w.entry.name) }))
        }
        _ = cli.loadHooks()
        if let pending = cli.pendingHooks {
            items.append(Pending(title: String(pending.approvalText.dropLast()), lines: pending.commands, approve: { try cli.approveHooks() }))
        }
        _ = cli.loadPermissionRules()
        if let pending = cli.pendingRules {
            items.append(Pending(title: "Allow what this project's settings allow without asking", lines: pending.rules,
                                 approve: { try cli.approveRules() }))
        }
        var restart = false
        for (i, item) in items.enumerated() {
            let callID = "kk-setup-\(i + 1)"
            let body = ACPMapping.fenced(item.lines.joined(separator: "\n")) + "\nThese run on your Mac as you, outside the sandbox."
            s.relay.update(["sessionUpdate": "tool_call", "toolCallId": .string(callID), "title": .string(item.title), "kind": "execute",
                            "status": "pending", "content": [ACPMapping.textContent(body)]])
            let r = await wire.request("session/request_permission", [
                "sessionId": .string(s.id),
                "toolCall": ["toolCallId": .string(callID), "title": .string(item.title), "kind": "execute"],
                "options": [["optionId": "allow", "name": "Allow (saved for this project)", "kind": "allow_always"],
                            ["optionId": "skip", "name": "Not now", "kind": "reject_once"]]])
            let outcome = r["result"]?["outcome"]
            var status = "failed", note = "Skipped for this session."
            if outcome?["outcome"]?.text == "selected", outcome?["optionId"]?.text == "allow" {
                do {
                    try await item.approve()
                    status = "completed"; note = "Allowed."
                    restart = restart || item.restartsServers
                } catch {
                    note = "Couldn't save that: \(error.localizedDescription)"
                }
            }
            s.relay.update(["sessionUpdate": "tool_call_update", "toolCallId": .string(callID), "status": .string(status),
                            "content": [ACPMapping.textContent(body), ACPMapping.textContent(note)]])
        }
        if restart, let hub = cli.hub {
            await hub.reload()
            await hub.waitForStartup()
        }
    }

    // MARK: End

    public func shutdown() async {
        let all = lock.withLock { () -> [ACPSession] in defer { sessions = [:] }; return Array(sessions.values) }
        for s in all { s.cancel() }
        for s in all {
            await s.task?.value
            await s.cli.hub?.shutdown()
        }
    }
}

/// One ACP session: its `CLISession`, its relay, the running turn.
final class ACPSession: @unchecked Sendable {
    let id: String
    let cli: CLISession
    let relay: ACPRelay
    var waitingMCP: [MCPHub.Status] = []
    var askedStartup = false
    private let lock = NSLock()
    private var running = false
    private var cancelled = false
    private var current: Task<Void, Never>?

    init(id: String, cli: CLISession, relay: ACPRelay) {
        self.id = id
        self.cli = cli
        self.relay = relay
    }

    var task: Task<Void, Never>? { lock.withLock { current } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func begin() -> Bool {
        lock.withLock {
            guard !running else { return false }
            running = true
            cancelled = false
            return true
        }
    }

    func setTask(_ t: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in
            current = t
            return cancelled
        }
        if cancelNow { t.cancel() }
    }

    func end() { lock.withLock { running = false; current = nil } }

    /// `session/cancel`: as Ctrl-C, the run's task is cancelled; the prompt answers `cancelled`.
    func cancel() {
        let t = lock.withLock { () -> Task<Void, Never>? in
            guard running else { return nil }
            cancelled = true
            return current
        }
        t?.cancel()
    }
}

/// Turns kurtkode's events into `session/update`s: text and reasoning as deltas, each call's life, the plan, mode,
/// usage and notices.
final class ACPRelay: @unchecked Sendable {
    let sessionID: String
    let wire: ACPWire
    let root: URL
    let notices: Bool
    let contextSize: @Sendable () -> Int?
    private let lock = NSLock()
    private var text = ""
    private var thought = ""
    /// The last reply had text: the next one starts on a new paragraph.
    private var needsBreak = false
    private var calls: [String: ToolCall] = [:]
    private var before: [String: String] = [:]
    private var output: [String: String] = [:]
    private var lastOutput: [String: Date] = [:]
    private var used: Int?
    private var spent = 0.0

    init(sessionID: String, wire: ACPWire, root: URL, notices: Bool, contextSize: @escaping @Sendable () -> Int?) {
        self.sessionID = sessionID
        self.wire = wire
        self.root = root
        self.notices = notices
        self.contextSize = contextSize
    }

    func update(_ u: JSONValue) {
        wire.notify("session/update", ["sessionId": .string(sessionID), "update": u])
    }

    /// Text for the user, in the reply.
    func say(_ s: String) {
        guard !s.isEmpty else { return }
        update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(s)]])
    }

    func notice(_ title: String, severity: String) {
        if notices {
            update(["sessionUpdate": "notice", "severity": .string(severity), "title": .string(String(title.prefix(200))),
                    "description": title.count > 200 ? .string(title) : .null])
        } else if severity != "info" {
            say("\n\n> " + title.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n")
        }
    }

    private func chunk(_ kind: String, _ s: String) {
        update(["sessionUpdate": .string(kind), "content": ["type": "text", "text": .string(s)]])
    }

    /// What's new in the streamed text and reasoning since the last call.
    private func stream(content: String, reasoning: String) {
        let (t, r) = lock.withLock { () -> (String?, String?) in
            var t: String?, r: String?
            if reasoning.count > thought.count, reasoning.hasPrefix(thought) {
                r = String(reasoning.dropFirst(thought.count))
                thought = reasoning
            }
            if content.count > text.count, content.hasPrefix(text) {
                t = String(content.dropFirst(text.count))
                if text.isEmpty, needsBreak { t = "\n\n" + t!; needsBreak = false }
                text = content
            }
            return (t, r)
        }
        if let r { chunk("agent_thought_chunk", r) }
        if let t { chunk("agent_message_chunk", t) }
    }

    func finishTurn() {
        lock.withLock { text = ""; thought = ""; needsBreak = false }
    }

    func event(_ e: AgentEvent) {
        switch e {
        case .streaming(let snap):
            stream(content: snap.content, reasoning: snap.reasoning)
        case .assistant(let m):
            stream(content: m.content, reasoning: m.reasoning ?? "")
            lock.withLock {
                if !text.isEmpty { needsBreak = true }
                text = ""
                thought = ""
            }
            if let error = m.meta?.error { notice(error, severity: "error") }
            for call in m.toolCalls {
                var old: String?
                if ACPMapping.fileEditors.contains(call.name), let p = ACPMapping.path(of: call, root: root) { old = ACPMapping.fileText(p) }
                lock.withLock {
                    calls[call.id] = call
                    if let old { before[call.id] = old }
                }
                var o = ACPMapping.toolCall(call, root: root)
                o["sessionUpdate"] = "tool_call"
                update(.object(o))
            }
        case .toolStarted(let call):
            update(["sessionUpdate": "tool_call_update", "toolCallId": .string(call.id), "status": "in_progress"])
        case .toolProgress(let id, let more):
            let send = lock.withLock { () -> String? in
                output[id, default: ""] += more
                if output[id]!.count > 20_000 { output[id] = String(output[id]!.suffix(10_000)) }
                let now = Date()
                guard now.timeIntervalSince(lastOutput[id] ?? .distantPast) > 0.3 else { return nil }
                lastOutput[id] = now
                return output[id]
            }
            if let send {
                update(["sessionUpdate": "tool_call_update", "toolCallId": .string(id),
                        "content": [ACPMapping.textContent(ACPMapping.fenced(ACPMapping.tail(send, limit: 4_000)))]])
            }
        case .toolFinished(let m):
            let id = m.toolCallID ?? ""
            let (call, old) = lock.withLock { () -> (ToolCall?, String?) in
                defer { output[id] = nil; lastOutput[id] = nil; before[id] = nil }
                return (calls.removeValue(forKey: id), before[id])
            }
            var o = ACPMapping.result(m, call: call, before: old, root: root)
            o["sessionUpdate"] = "tool_call_update"
            update(.object(o))
            if let call, call.name == "todo_write", m.toolResult?.isError != true, let entries = ACPMapping.plan(fromTodoArguments: call.arguments) {
                update(["sessionUpdate": "plan", "entries": entries])
            }
        case .modeChanged(let mode):
            update(["sessionUpdate": "current_mode_update", "currentModeId": .string(mode.rawValue)])
        case .promptSize(let tokens):
            lock.withLock { used = tokens }
            sendUsage(spent: nil)
        case .cost(let entry):
            lock.withLock { spent += entry.spent ?? 0 }
        case .hookNotice(let s):
            notice(s, severity: "warning")
        case .retrying(let s):
            notice(s, severity: "info")
        case .status(let s):
            notice(s, severity: "info")
        case .compacted:
            notice("Summarized the start of the conversation to free context.", severity: "info")
        default:
            break
        }
    }

    /// `usage_update`: the context in use and, when known, the session's spending so far.
    func sendUsage(spent total: Double?) {
        guard let size = contextSize(), size > 0 else { return }
        let (u, s) = lock.withLock { () -> (Int?, Double) in
            if let total { spent = total }
            return (used, spent)
        }
        guard let u else { return }
        update(["sessionUpdate": "usage_update", "used": .number(Double(u)), "size": .number(Double(size)),
                "cost": ["amount": .number((s * 10_000).rounded() / 10_000), "currency": "USD"]])
    }

    /// `session/load`: the conversation again, as updates. kurtkode's own notes (the environment, hook context,
    /// subagent reports) stay out; calls come back finished.
    func replay(_ messages: [ChatMessage]) {
        var names: [String: ToolCall] = [:]
        for m in messages {
            switch m.role {
            case .user:
                guard m.contextNote != true, m.subagentReport == nil, !m.content.hasPrefix("[Context from a hook]") else { continue }
                let shown = m.userCommand.map { "!" + $0.command } ?? m.content
                update(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": .string(shown)]])
            case .assistant:
                if let r = m.reasoning, !r.isEmpty { chunk("agent_thought_chunk", r) }
                if !m.content.isEmpty { chunk("agent_message_chunk", m.content) }
                for call in m.toolCalls {
                    names[call.id] = call
                    var o = ACPMapping.toolCall(call, root: root)
                    o["sessionUpdate"] = "tool_call"
                    update(.object(o))
                }
            case .tool:
                var o = ACPMapping.result(m, call: names[m.toolCallID ?? ""].flatMap { ACPMapping.fileEditors.contains($0.name) ? nil : $0 },
                                          before: nil, root: root)
                o["sessionUpdate"] = "tool_call_update"
                update(.object(o))
            default:
                continue
            }
        }
    }
}
