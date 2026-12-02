import Foundation
import Testing
@testable import AgentCore

private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [ChatMessage] = []
    func add(_ m: ChatMessage) { lock.withLock { messages.append(m) } }
    var all: [ChatMessage] { lock.withLock { messages } }
}

/// U6: MCP tools behind mcp_search and mcp_call.
@Suite struct MCPDeferredTests {
    /// A tool that's never called (its client never connects).
    static func tool(_ server: String, _ name: String, _ about: String = "", schema: JSONValue? = nil, readOnly: Bool = false) -> MCPTool {
        let info = MCPClient.ToolInfo(name: name, description: about,
                                      inputSchema: schema ?? ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]],
                                      readOnly: readOnly)
        return MCPTool(server: server, info: info, client: MCPClient(transport: StdioTransport(command: "/usr/bin/false")))
    }

    static let github: [MCPTool] = [
        tool("github", "create_issue", "Create a new issue in a GitHub repository."),
        tool("github", "list_issues", "List issues in a GitHub repository. Supports filters.", readOnly: true),
        tool("github", "searchCode", "Search code across repositories."),
        tool("github", "get_file_contents", "Get the contents of a file or directory."),
    ]

    /// Many tools with long descriptions: past the threshold.
    static var big: [MCPTool] {
        (0..<40).map { i in tool("big", "tool_\(i)", String(repeating: "This tool does a particular thing with records. ", count: 12)) }
    }

    @Test func automaticDefersPastTheThresholdAndThenStays() {
        let small = MCPOffer.offer(Self.github, mode: .automatic, history: [], configured: true)
        #expect(small.tools.map(\.name).contains("mcp__github__create_issue") && small.note == nil)
        #expect(MCPOffer.schemaTokens(Self.github) < MCPOffer.threshold && MCPOffer.schemaTokens(Self.big) > MCPOffer.threshold)

        let large = MCPOffer.offer(Self.github + Self.big, mode: .automatic, history: [], configured: true)
        #expect(large.tools.map(\.name) == ["mcp_search", "mcp_call"])
        let note = try! #require(large.note)
        #expect(note.contains("[MCP server github's tools, reached through mcp_search and mcp_call:]\n- create_issue(text): Create a new issue"))
        #expect(note.contains("- list_issues(text): List issues in a GitHub repository.\n"))     // the first sentence
        #expect(MCPOffer.signature(["type": "object", "properties": ["b": [:], "a": [:], "n": [:]], "required": ["n", "missing"]]) == "(n, a?, b?)")
        #expect(MCPOffer.signature(["type": "object"]) == "()")
        #expect(note.contains("[MCP server big's tools"))

        // Once the session has the note, it stays deferred: with the big server gone, and with none running.
        let history: [ChatMessage] = [.user("go"), FrozenSystemPrompt.noteMessage(note)]
        let later = MCPOffer.offer(Self.github, mode: .automatic, history: history, configured: true)
        #expect(later.tools.map(\.name) == ["mcp_search", "mcp_call"] && later.note == nil)
        #expect(MCPOffer.offer([], mode: .automatic, history: history, configured: true).tools.map(\.name) == ["mcp_search", "mcp_call"])
        // An mcp_call in the history counts too (the note may have gone with a compaction).
        let called = ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "1", name: "mcp_call", arguments: "{}")])
        #expect(MCPOffer.wasDeferred([called]))

        // A server that starts later gets its own note; the tool list doesn't change.
        let more = MCPOffer.offer(Self.github + [Self.tool("db", "query", "Run SQL.")], mode: .automatic, history: history, configured: true)
        #expect(more.tools.map(\.name) == ["mcp_search", "mcp_call"])
        #expect(more.note?.hasPrefix("[MCP server db's tools") == true && more.note?.contains("github") == false)
    }

    @Test func theSettingOverridesTheThreshold() {
        #expect(MCPOffer.offer(Self.big, mode: .native, history: [], configured: true).tools.count == 40)
        #expect(MCPOffer.offer(Self.github, mode: .deferred, history: [], configured: true).tools.map(\.name) == ["mcp_search", "mcp_call"])
        // Deferred with a server set up but not running yet: the same two tools, so its start costs no cache miss.
        #expect(MCPOffer.offer([], mode: .deferred, history: [], configured: true).tools.map(\.name) == ["mcp_search", "mcp_call"])
        // No server set up: nothing.
        #expect(MCPOffer.offer([], mode: .deferred, history: [], configured: false).tools.isEmpty)
        // Other tools (the resource tools) stay as they are.
        let resources = MCPResourceList(servers: [:])
        #expect(MCPOffer.offer(Self.github + [resources], mode: .deferred, history: [], configured: true).tools.map(\.name)
                == ["mcp_list_resources", "mcp_search", "mcp_call"])
    }

    @Test func searchRanksByNameThenServerThenDescription() {
        let catalog = MCPCatalog(tools: Self.github + [Self.tool("jira", "create_ticket", "Open an issue in Jira.")])
        #expect(catalog.search("create issue").prefix(2).map(\.toolName) == ["create_issue", "create_ticket"])
        #expect(catalog.search("list_issues").map(\.toolName) == ["list_issues"])                 // an exact name: just it
        #expect(catalog.search("mcp__github__searchCode").map(\.toolName) == ["searchCode"])
        #expect(catalog.search("search code").first?.toolName == "searchCode")                     // camelCase split
        #expect(catalog.search("issue", server: "jira").map(\.toolName) == ["create_ticket"])
        #expect(catalog.search("file").first?.toolName == "get_file_contents")
        #expect(catalog.search("weather forecast").isEmpty)
        #expect(MCPCatalog.words("listIssues, list-issues for the repo") == ["list", "issues", "list", "issues", "repo"])
    }

    @Test func searchShowsSchemasAndSaysWhatsLeft() async throws {
        let catalog = MCPCatalog(tools: Self.big)
        let search = MCPSearchTool(catalog: catalog)
        let out = try await search.run(ToolArguments(["query": "records"]), context: ToolContext(workspace: try makeProject()))
        #expect(out.text.components(separatedBy: "arguments schema: ").count - 1 == MCPSearchTool.shown)
        #expect(out.text.contains("server: big\ntool: tool_0\n"))
        #expect(out.text.contains("34 more match: big: tool_6, big: tool_7"))
        #expect(out.text.contains("Call one with mcp_call"))
        let none = try await MCPSearchTool(catalog: MCPCatalog(tools: [])).run(ToolArguments(["query": "x"]),
                                                                                 context: ToolContext(workspace: try makeProject()))
        #expect(none.text.contains("No MCP server is running now"))
        #expect(search.risk == .read)
    }

    @Test func resolvesCallsToTheToolAndChecksTheirArguments() throws {
        let catalog = MCPCatalog(tools: Self.github + [Self.tool("open", "anything", schema: ["type": "object", "properties": ["a": ["type": "string"]]]),
                                                       Self.tool("strict", "closed", schema: ["type": "object", "properties": ["a": ["type": "string"]], "additionalProperties": false])])
        let offered: [String: any Tool] = ["mcp_call": MCPCallTool(catalog: catalog), "mcp_search": MCPSearchTool(catalog: catalog)]
        func resolve(_ args: String, name: String = "mcp_call") -> MCPCatalog.Resolution? {
            MCPCatalog.resolve(ToolCall(id: "c1", name: name, arguments: args), offered: offered)
        }
        guard case .resolved(let call, let tool)? = resolve(#"{"server":"github","tool":"create_issue","arguments":{"text":"bug"}}"#) else {
            Issue.record("should resolve"); return
        }
        #expect(call.id == "c1" && call.name == "mcp__github__create_issue" && call.arguments == #"{"text":"bug"}"#)
        #expect(tool.toolName == "create_issue" && tool.server == "github")
        // The arguments written out as a string, as some models send them; the server left out when the name is unique.
        guard case .resolved(let c2, _)? = resolve(#"{"tool":"list_issues","arguments":"{\"text\": \"x\"}"}"#) else { Issue.record("string args"); return }
        #expect(c2.name == "mcp__github__list_issues")
        // The tool's exposed name works as its name.
        guard case .resolved? = resolve(#"{"server":"github","tool":"mcp__github__searchCode","arguments":{"text":"x"}}"#) else { Issue.record("exposed"); return }
        // A call by the tool's own name, as if it were offered.
        guard case .resolved(let c3, _)? = resolve(#"{"text":"x"}"#, name: "mcp__github__get_file_contents") else { Issue.record("direct"); return }
        #expect(c3.name == "mcp__github__get_file_contents" && MCPCatalog.isDeferredName(c3.name, offered: offered))
        #expect(resolve("{}", name: "read_file") == nil)

        func refusal(_ args: String) -> String {
            if case .refused(let why)? = resolve(args) { return why }
            return "resolved"
        }
        #expect(refusal(#"{"server":"gitlab","tool":"x","arguments":{}}"#).contains("no MCP server called \"gitlab\" running. Running: github, open, strict."))
        #expect(refusal(#"{"server":"github","tool":"create_issues","arguments":{}}"#).contains("Closest: github: create_issue"))
        #expect(refusal(#"{"server":"github","arguments":{}}"#).contains("needs \"tool\""))
        let missing = refusal(#"{"server":"github","tool":"create_issue","arguments":{}}"#)
        #expect(missing.contains("missing required \"text\"") && missing.contains(#"Its schema: {"properties":{"text""#))
        #expect(refusal(#"{"server":"github","tool":"create_issue","arguments":{"text":3}}"#).contains("\"text\" should be string"))
        #expect(refusal(#"{"server":"github","tool":"create_issue","arguments":[1]}"#).contains("should be an object"))
        // Extra arguments: fine unless the schema says there are no others.
        #expect(refusal(#"{"server":"open","tool":"anything","arguments":{"a":"x","b":1}}"#) == "resolved")
        #expect(refusal(#"{"server":"strict","tool":"closed","arguments":{"a":"x","b":1}}"#).contains("unknown argument \"b\""))
    }

    @Test func callsShowTheToolTheyReach() {
        #expect(MCPTool.summary(forCallNamed: "mcp_call", arguments: #"{"server":"github","tool":"create_issue","arguments":{"text":"bug"}}"#)
                == #"github: create_issue {"text":"bug"}"#)
        #expect(MCPTool.summary(forCallNamed: "mcp_search", arguments: #"{"query":"issues"}"#) == "Search MCP tools: issues")
    }

    @Test func subagentsReachOnlyTheServersTheyList() {
        let catalog = MCPCatalog(tools: Self.github + [Self.tool("db", "query")])
        var parent = AgentConfig(tools: ReadTools.all + [MCPSearchTool(catalog: catalog), MCPCallTool(catalog: catalog)])
        parent.policy = PermissionPolicy(mode: .ask)
        func reach(_ tools: [String]?) -> [String]? {
            let agent = AgentDefinition(name: "a", description: "", instructions: "", tools: tools)
            return (AgentLoop.subagentTools(agent, parent: parent).first { $0 is MCPCallTool } as? MCPCallTool)?.catalog.tools.map(\.name)
        }
        #expect(reach(nil)?.count == 5)
        #expect(reach(["mcp"])?.count == 5)
        #expect(reach(["read_file", "mcp__db"]) == ["mcp__db__query"])
        #expect(reach(["mcp__github__list_issues"]) == ["mcp__github__list_issues"])
        #expect(reach(["read_file"]) == nil)
        // Plan mode offers mcp_call only when some tool it reaches says it only reads.
        #expect(PermissionPolicy(mode: .plan).offered([MCPCallTool(catalog: catalog)]).count == 1)
        #expect(PermissionPolicy(mode: .plan).offered([MCPCallTool(catalog: MCPCatalog(tools: [Self.tool("db", "query")]))]).isEmpty)
    }

    /// The real mock server behind a hub, reached through the two tools in a loop run.
    private func deferredHub() async throws -> (MCPHub, Workspace) {
        let home = FileManager.default.temporaryDirectory.appending(path: "kk-mcpd-\(UUID().uuidString.prefix(8))")
        let mock = try #require(Bundle.module.url(forResource: "mock_mcp_server", withExtension: "py", subdirectory: "Fixtures")).path
        let file = MCPConfigFile.userFile(home: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(MCPConfigFile.File(mcpServers: ["mock": MCPServerConfig(command: "/usr/bin/python3", args: [mock])])).write(to: file)
        let ws = try makeProject()
        let hub = MCPHub(workspace: ws.root, approvals: MCPApprovals(fileURL: home.appending(path: "a.json")), home: home, token: { _ in nil })
        await hub.reload()
        await hub.waitForStartup()
        return (hub, ws)
    }

    @Test func aCallThroughMcpCallIsAskedAndRuledAsTheToolItself() async throws {
        let (hub, ws) = try await deferredHub()
        defer { Task { await hub.shutdown() } }
        let offer = await hub.offer(mode: .deferred, history: [])
        #expect(offer.tools.map(\.name).suffix(2) == ["mcp_search", "mcp_call"])
        #expect(offer.note?.contains("- echo(text): Echo the text back") == true)
        let (client, host) = MockServer.client(.init(turns: [
            SSE.toolCall("s1", "mcp_search", #"{"query":"echo text"}"#),
            SSE.toolCalls([("c1", "mcp_call", #"{"server":"mock","tool":"echo","arguments":{"text":"hi"}}"#),
                           ("c2", "mcp_call", #"{"server":"mock","tool":"add","arguments":{"a":2,"b":3}}"#),
                           ("c3", "mcp_call", #"{"server":"mock","tool":"fail","arguments":{}}"#),
                           ("c4", "mcp__mock__echo", #"{"text":"direct"}"#)]),
            SSE.content("Done."),
        ]))
        final class Asked: @unchecked Sendable { let lock = NSLock(); var requests: [ApprovalRequest] = [] }
        let asked = Asked()
        var config = AgentConfig(tools: ReadTools.all + offer.tools, approve: { r in asked.lock.withLock { asked.requests.append(r) }; return .allow })
        config.policy = PermissionPolicy(mode: .ask, rules: [.tool("mcp__mock__add")])
        config.permissionRules = PermissionRules(rules: [PermissionRule(action: .deny, tool: "mcp__mock__fail", specifier: nil, source: "test")])
        let collected = Results()
        await AgentLoop.run(client: client, model: "m", systemPrompt: nil, history: [.user("go")], config: config, workspace: ws) { e in
            if case .toolFinished(let m) = e { collected.add(m) }
        }
        let results = collected.all
        let byID = Dictionary(uniqueKeysWithValues: results.map { ($0.toolCallID ?? "", $0) })
        #expect(byID["s1"]?.content.contains("tool: echo (the server says it only reads)") == true)
        #expect(byID["c1"]?.content == "hi" && byID["c1"]?.toolResult?.toolName == "mcp_call")
        #expect(byID["c2"]?.content == "5")                                           // allowed by its rule, not asked
        #expect(byID["c3"]?.content.contains("rule") == true && byID["c3"]?.toolResult?.isError == true)   // denied by its rule
        #expect(byID["c4"]?.content == "direct")
        let requests = asked.lock.withLock { asked.requests }
        #expect(requests.map(\.call.name) == ["mcp__mock__echo", "mcp__mock__echo"])
        #expect(requests.first?.suggestedRule == .tool("mcp__mock__echo"))
        #expect(requests.first?.summary == #"mock: echo {"text":"hi"}"#)
        // The model saw only the two tools, never the server's own.
        let body = try #require(MockServer.requestBodies(host).first)
        let names = ((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["tools"] as? [[String: Any]])?
            .compactMap { ($0["function"] as? [String: Any])?["name"] as? String } ?? []
        #expect(names.contains("mcp_call") && !names.contains { $0.hasPrefix("mcp__") })
    }

    @Test func planModeRunsOnlyToolsThatSayTheyRead() async throws {
        let (hub, ws) = try await deferredHub()
        defer { Task { await hub.shutdown() } }
        let offer = await hub.offer(mode: .deferred, history: [])
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCalls([("c1", "mcp_call", #"{"server":"mock","tool":"echo","arguments":{"text":"hi"}}"#),
                           ("c2", "mcp_call", #"{"server":"mock","tool":"add","arguments":{"a":2,"b":3}}"#)]),
            SSE.content("Done."),
        ]))
        var config = AgentConfig(tools: ReadTools.all + offer.tools, approve: { _ in .allow })
        config.policy = PermissionPolicy(mode: .plan)
        config.sameToolsInEveryMode = true
        let collected = Results()
        await AgentLoop.run(client: client, model: "m", systemPrompt: nil, history: [.user("go")], config: config, workspace: ws) { e in
            if case .toolFinished(let m) = e { collected.add(m) }
        }
        let results = collected.all
        #expect(results.first { $0.toolCallID == "c1" }?.content == "hi")
        #expect(results.first { $0.toolCallID == "c2" }?.content.contains("plan mode doesn't change anything") == true)
    }
}
