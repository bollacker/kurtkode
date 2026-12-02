import Foundation

/// How a session's MCP tools reach the model (U6): each as a tool of its own, or through two fixed tools, `mcp_search`
/// and `mcp_call`, so the tool list (which leads the cached prompt) stays the same while servers come and go.
public enum MCPToolMode: String, Sendable, CaseIterable {
    /// Through the two tools once the servers' schemas pass `MCPOffer.threshold`, and from then on in that session.
    case automatic
    /// Always each as a tool of its own.
    case native
    /// Always through `mcp_search` and `mcp_call`.
    case deferred
}

/// The running servers' tools when they're reached through `mcp_search` and `mcp_call`.
public struct MCPCatalog: Sendable {
    /// Unique names, as `MCPHub.allTools` gives them.
    public let tools: [MCPTool]

    public init(tools: [MCPTool]) { self.tools = tools }

    public var servers: [String] {
        var seen = Set<String>()
        return tools.map(\.server).filter { seen.insert($0).inserted }
    }

    public var hasReadOnly: Bool { tools.contains { $0.readOnly } }

    /// The tool by server and name. The name may also be the one the model would call it (`mcp__server__tool`), and the
    /// server may be left out when only one server has a tool by that name.
    public func tool(server: String?, name: String) -> MCPTool? {
        let candidates = tools.filter { server == nil || $0.server == server || MCPTool.cleanName($0.server) == server }
        return candidates.first { $0.toolName == name } ?? candidates.first { $0.name == name }
            ?? (server == nil ? nil : tools.first { $0.name == name && $0.server == server })
    }

    /// The tools matching `query`, best first: a word in the tool's name counts most, then in its server's name, then in
    /// its description. Every word of the query that matches adds to a tool's score.
    public func search(_ query: String, server: String? = nil) -> [MCPTool] {
        let pool = server.map { s in tools.filter { $0.server == s || MCPTool.cleanName($0.server) == s } } ?? tools
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return pool }
        if let exact = pool.first(where: { $0.toolName.lowercased() == q || $0.name.lowercased() == q }) { return [exact] }
        let words = Self.words(q)
        let scored = pool.enumerated().compactMap { i, t -> (MCPTool, Int, Int)? in
            let name = Self.words(t.toolName), serverWords = Self.words(t.server), text = Set(Self.words(t.description))
            var score = 0
            for w in words {
                if name.contains(w) { score += 6 }
                else if name.contains(where: { $0.hasPrefix(w) || w.hasPrefix($0) && $0.count >= 4 }) { score += 4 }
                if serverWords.contains(w) { score += 3 }
                if text.contains(w) { score += 2 }
                else if w.count >= 4, text.contains(where: { $0.hasPrefix(w) }) { score += 1 }
            }
            return score > 0 ? (t, score, i) : nil
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }.map(\.0)
    }

    /// Lowercased words, split at anything not a letter or digit and between a lower and an upper case letter
    /// (`listIssues`, `list_issues` and `list-issues` all give "list", "issues").
    static func words(_ s: String) -> [String] {
        var out: [String] = [], current = ""
        var previousLower = false
        for ch in s {
            if ch.isLetter || ch.isNumber {
                if ch.isUppercase, previousLower, !current.isEmpty { out.append(current); current = "" }
                current.append(contentsOf: ch.lowercased())
                previousLower = ch.isLowercase || ch.isNumber
            } else {
                if !current.isEmpty { out.append(current); current = "" }
                previousLower = false
            }
        }
        if !current.isEmpty { out.append(current) }
        return out.filter { !stopWords.contains($0) }
    }

    static let stopWords: Set<String> = ["a", "an", "the", "of", "to", "for", "in", "on", "and", "or", "with", "by", "from",
                                         "is", "it", "its", "that", "this", "tool", "tools", "mcp", "me", "my"]

    /// What a subagent may reach, by its definition's tool list: `mcp` for all, `mcp__server` for a server's tools,
    /// `mcp__server__tool` for one (`AgentLoop.subagentTools`, as for native MCP tools).
    func restricted(to names: Set<String>) -> MCPCatalog {
        if names.contains("mcp") { return self }
        return MCPCatalog(tools: tools.filter { t in names.contains { $0.hasPrefix("mcp__") && (t.name == $0 || t.name.hasPrefix($0 + "__")) } })
    }

    /// A deferred tool's call, from here on handled as a call of that tool: the same rules, hooks, approval and mode
    /// check as when the model calls the tool by its own name. Its result goes back under the call the model made.
    public enum Resolution: Sendable {
        case resolved(ToolCall, MCPTool)
        /// The call can't reach a tool, or its arguments don't fit the tool's schema: what the model is told.
        case refused(String)
    }

    /// What `call` reaches, when it's an `mcp_call` or names a catalog tool that isn't offered by name (a model that
    /// saw the name in an earlier part of the session, or guesses it); nil for every other call.
    public static func resolve(_ call: ToolCall, offered tools: [String: any Tool]) -> Resolution? {
        guard let caller = tools[MCPCallTool.toolName] as? MCPCallTool else { return nil }
        if call.name != MCPCallTool.toolName {
            guard tools[call.name] == nil, let tool = caller.catalog.tools.first(where: { $0.name == call.name }) else { return nil }
            return .resolved(call, tool)
        }
        switch caller.catalog.target(call.arguments) {
        case .failure(let refusal): return .refused(refusal.message)
        case .success(let (tool, arguments)):
            return .resolved(ToolCall(id: call.id, name: tool.name, arguments: TextToolCalls.encode(arguments)), tool)
        }
    }

    /// Whether `name` is a deferred tool's own name (`mcp__server__tool`) while the run reaches them through mcp_call.
    public static func isDeferredName(_ name: String, offered tools: [String: any Tool]) -> Bool {
        (tools[MCPCallTool.toolName] as? MCPCallTool)?.catalog.tools.contains { $0.name == name } ?? false
    }

    /// The tool an `mcp_call`'s arguments name, and the arguments for it once they're checked against its schema.
    func target(_ json: String) -> Result<(MCPTool, JSONValue), ToolFailure> {
        guard let args = try? ToolArguments(json: json) else {
            return .failure(ToolFailure("not run: mcp_call's arguments aren't a JSON object with \"server\", \"tool\" and \"arguments\"."))
        }
        guard let name = args.string("tool"), !name.isEmpty else {
            return .failure(ToolFailure("not run: mcp_call needs \"tool\", the tool's name as mcp_search shows it, with its \"server\"."))
        }
        let server = args.string("server").flatMap { $0.isEmpty ? nil : $0 }
        if let server, !servers.contains(server), !servers.contains(where: { MCPTool.cleanName($0) == server }) {
            return .failure(ToolFailure("not run: there's no MCP server called \"\(server)\" running. "
                + (servers.isEmpty ? "No MCP server is running now." : "Running: " + servers.joined(separator: ", ") + ".")))
        }
        guard let tool = tool(server: server, name: name) else {
            let close = search(name, server: server).prefix(3).map { "\($0.server): \($0.toolName)" }
            if server == nil, tools.filter({ $0.toolName == name }).count > 1 {
                return .failure(ToolFailure("not run: more than one server has a tool called \"\(name)\"; say which with \"server\"."))
            }
            return .failure(ToolFailure("not run: " + (server.map { "the \($0) MCP server has" } ?? "no MCP server has")
                + " a tool called \"\(name)\"." + (close.isEmpty ? " Find tools with mcp_search." : " Closest: " + close.joined(separator: ", ") + ".")))
        }
        // The tool's own arguments: an object, or (as some models send it) that object written out as a string.
        var arguments = args.values["arguments"] ?? .object([:])
        if case .string(let s) = arguments {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { arguments = .object([:]) }
            else if let data = trimmed.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: data) { arguments = v }
        }
        if arguments == .null { arguments = .object([:]) }
        guard case .object = arguments else {
            return .failure(ToolFailure("not run: \"arguments\" should be an object with \(tool.toolName)'s arguments. Its schema: "
                + TextToolCalls.encode(tool.parameters)))
        }
        let problems = Self.problems(TextToolCalls.encode(arguments), schema: tool.parameters)
        guard problems.isEmpty else {
            return .failure(ToolFailure("not run: the arguments don't fit \(tool.toolName)'s schema: " + problems.joined(separator: "; ")
                + ". Its schema: " + TextToolCalls.encode(tool.parameters)))
        }
        return .success((tool, arguments))
    }

    /// The schema problems that stop a call. An argument the schema doesn't name stops it only when the schema says
    /// there are no others (`additionalProperties: false`); servers often take more than they describe.
    static func problems(_ json: String, schema: JSONValue) -> [String] {
        var closed = false
        if case .object(let o) = schema, o["additionalProperties"] == .bool(false) { closed = true }
        return ArgumentCheck.problems(json, schema: schema).filter { closed || !$0.hasPrefix("unknown argument") }
    }
}

/// Finds MCP tools by words, and shows each one's description and the schema of its arguments.
public struct MCPSearchTool: Tool {
    public static let toolName = "mcp_search"
    /// How many tools a search shows with their schemas.
    static let shown = 6
    public let catalog: MCPCatalog
    public let name = MCPSearchTool.toolName
    public let description = "Find tools on the connected MCP servers (outside services such as issue trackers, databases or "
        + "browsers). The servers and their tools' names are listed in the conversation. Give words for what you want to do, "
        + "or a tool's exact name; you get each matching tool's description and the JSON schema of its arguments. Then call "
        + "it with mcp_call."
    public let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "query": ["type": "string", "description": "Words for what the tool should do, or a tool's exact name."],
            "server": ["type": "string", "description": "Only this server's tools (optional)."],
        ],
        "required": ["query"],
    ]
    public let risk = ToolRisk.read

    public init(catalog: MCPCatalog) { self.catalog = catalog }

    public func summary(_ args: ToolArguments) -> String {
        "Search MCP tools: " + (args.string("query") ?? "") + (args.string("server").map { " (\($0))" } ?? "")
    }

    public func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        guard !catalog.tools.isEmpty else {
            return ToolOutput(text: "No MCP server is running now, so there are no MCP tools to search.")
        }
        let server = args.string("server").flatMap { $0.isEmpty ? nil : $0 }
        if let server, !catalog.servers.contains(server), !catalog.servers.contains(where: { MCPTool.cleanName($0) == server }) {
            throw ToolFailure("there's no MCP server called \"\(server)\" running. Running: " + catalog.servers.joined(separator: ", ") + ".")
        }
        let found = catalog.search(args.string("query") ?? "", server: server)
        guard !found.isEmpty else {
            return ToolOutput(text: "No MCP tool matches. Try other words, or one of these servers' tools by name: "
                + catalog.servers.joined(separator: ", ") + ".")
        }
        var text = found.prefix(Self.shown).map(Self.entry).joined(separator: "\n\n")
        if found.count > Self.shown {
            text += "\n\n\(found.count - Self.shown) more match: " + found.dropFirst(Self.shown).prefix(20).map { "\($0.server): \($0.toolName)" }
                .joined(separator: ", ") + (found.count > Self.shown + 20 ? ", …" : "") + ". Search by a name to see its schema."
        }
        text += "\n\nCall one with mcp_call: {\"server\": \"…\", \"tool\": \"…\", \"arguments\": {…}}."
        let (capped, truncated) = BashTool.capHeadTail(text, maxBytes: context.maxOutputBytes)
        return ToolOutput(text: capped, truncated: truncated)
    }

    static func entry(_ t: MCPTool) -> String {
        let about = t.description.replacingOccurrences(of: "[\(t.server) MCP server] ", with: "")
        return "server: \(t.server)\ntool: \(t.toolName)" + (t.readOnly ? " (the server says it only reads)" : "")
            + "\n\(about)\narguments schema: " + TextToolCalls.encode(t.parameters)
    }
}

/// Calls one MCP tool by server and name. The loop resolves the call to that tool before anything else
/// (`MCPCatalog.resolve`), so `run` is reached only without a workspace.
public struct MCPCallTool: Tool {
    public static let toolName = "mcp_call"
    public let catalog: MCPCatalog
    public let name = MCPCallTool.toolName
    public let description = "Call a tool on an MCP server: the server, the tool's name as mcp_search shows it, and the "
        + "tool's own arguments as an object matching its schema. Look the tool up with mcp_search first unless you already "
        + "have its schema. The call is checked and approved as that tool."
    public let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "server": ["type": "string", "description": "The MCP server's name."],
            "tool": ["type": "string", "description": "The tool's name on that server."],
            "arguments": ["type": "object", "description": "The tool's arguments, matching its schema."],
        ],
        "required": ["server", "tool", "arguments"],
    ]
    public let risk = ToolRisk.execute

    public init(catalog: MCPCatalog) { self.catalog = catalog }

    public func summary(_ args: ToolArguments) -> String {
        MCPTool.summary(server: args.string("server") ?? "?", tool: args.string("tool") ?? "?", Self.inner(args))
    }

    /// The called tool's arguments, for showing the call.
    static func inner(_ args: ToolArguments) -> ToolArguments {
        if case .object(let o)? = args.values["arguments"] { return ToolArguments(o) }
        if case .string(let s)? = args.values["arguments"], let a = try? ToolArguments(json: s) { return a }
        return ToolArguments()
    }

    public func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        switch catalog.target(TextToolCalls.encode(.object(args.values))) {
        case .failure(let f): throw f
        case .success(let (tool, arguments)):
            guard case .object(let o) = arguments else { throw ToolFailure("not run: \"arguments\" should be an object.") }
            return try await tool.run(ToolArguments(o), context: context)
        }
    }
}

/// Which MCP tools a run offers, and what the model is told about deferred ones.
public enum MCPOffer {
    /// Above this many tokens of MCP tool schemas, `automatic` reaches them through `mcp_search` and `mcp_call`.
    public static let threshold = 5000
    /// Starts the note that lists a server's deferred tools (`note`); one in a session's history means the session
    /// reaches MCP tools that way, and keeps doing so.
    static let notePrefix = "[MCP server "
    static let noteMiddle = "'s tools, reached through mcp_search and mcp_call:]"

    /// The tools a run offers from the hub's (`MCPHub.allTools`), and a note for the model about servers it hasn't
    /// been told of yet when they're deferred. Deferred, the list is the same whichever servers are running (the
    /// resource tools aside), so a server that starts late costs no cache miss. `configured`: some MCP server is set
    /// up and enabled, even if none is running yet.
    public static func offer(_ all: [any Tool], mode: MCPToolMode, history: [ChatMessage], configured: Bool) -> (tools: [any Tool], note: String?) {
        let native = all.compactMap { $0 as? MCPTool }
        guard isDeferred(native, mode: mode, history: history, configured: configured) else { return (all, nil) }
        let catalog = MCPCatalog(tools: native)
        let others = all.filter { !($0 is MCPTool) }
        return (others + [MCPSearchTool(catalog: catalog), MCPCallTool(catalog: catalog)], note(catalog, alreadySent: history))
    }

    static func isDeferred(_ tools: [MCPTool], mode: MCPToolMode, history: [ChatMessage], configured: Bool) -> Bool {
        switch mode {
        case .native: return false
        case .deferred: return configured || !tools.isEmpty
        case .automatic: return wasDeferred(history) || schemaTokens(tools) > threshold
        }
    }

    /// Whether the session already reached MCP tools through the two tools: switching back would change the tool list.
    static func wasDeferred(_ history: [ChatMessage]) -> Bool {
        history.contains { m in
            (m.contextNote == true && m.content.contains(noteMiddle))
                || m.toolCalls.contains { $0.name == MCPSearchTool.toolName || $0.name == MCPCallTool.toolName }
        }
    }

    static func schemaTokens(_ tools: [MCPTool]) -> Int {
        tools.isEmpty ? 0 : TokenEstimator().tokens([], tools: tools.map(\.definition))
    }

    /// For each server the history doesn't list yet: its tools' names, each with the start of its description.
    static func note(_ catalog: MCPCatalog, alreadySent history: [ChatMessage]) -> String? {
        let sent = history.filter { $0.contextNote == true }.map(\.content)
        let new = catalog.servers.filter { s in !sent.contains { $0.contains(notePrefix + s + noteMiddle) } }
        guard !new.isEmpty else { return nil }
        return new.map { server in
            notePrefix + server + noteMiddle + "\n" + catalog.tools.filter { $0.server == server }.map { t in
                let about = firstSentence(t.description.replacingOccurrences(of: "[\(server) MCP server] ", with: ""))
                return "- " + t.toolName + signature(t.parameters) + (about.isEmpty || about == t.toolName ? "" : ": " + about)
            }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// The arguments' names, required ones first and the rest marked with `?`: `(project, number, body, state?)`. Small
    /// models guessing a name (`comment` for `body`) was the commonest failed call in the live check.
    static func signature(_ schema: JSONValue) -> String {
        guard case .object(let o) = schema, case .object(let props)? = o["properties"], !props.isEmpty else { return "()" }
        var required: [String] = []
        if case .array(let r)? = o["required"] { required = r.compactMap { if case .string(let s) = $0, props[s] != nil { s } else { nil } } }
        let optional = props.keys.filter { !required.contains($0) }.sorted().map { $0 + "?" }
        return "(" + (required + optional).joined(separator: ", ") + ")"
    }

    static func firstSentence(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let sentence = line.range(of: ". ").map { String(line[..<$0.lowerBound]) + "." } ?? line
        return sentence.count > 100 ? String(sentence.prefix(99)) + "…" : sentence
    }
}
