import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

private func u17Settings() throws -> AppSettings {
    let support = FileManager.default.temporaryDirectory.appending(path: "kk-u17s-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    let mock = Endpoint(name: "Mock", kind: .openai, baseURL: URL(string: "http://mock.invalid/v1")!)
    try EndpointStore(fileURL: support.appending(path: "endpoints.json")).save([mock])
    let defaults = try #require(UserDefaults(suiteName: "kk-u17-tests-\(UUID().uuidString.prefix(8))"))
    defaults.set(mock.id.uuidString, forKey: "defaultEndpointID")
    defaults.set("test-model", forKey: "defaultModel")
    defaults.set(SkillRouting.off.rawValue, forKey: RunSettings.Key.skillRouting)
    return AppSettings(support: support, defaults: defaults, environment: [:])
}

/// Plays the editor: sends requests to an `ACPServer`, keeps every line it writes, and answers its requests.
private final class Editor: @unchecked Sendable {
    let lock = NSLock()
    private(set) var lines: [JSONValue] = []
    private var raw: [String] = []
    var wire: ACPWire!
    var server: ACPServer!
    private var nextID = 100
    /// The answer to a request from the agent (`session/request_permission`); nil: hold it (`held`).
    var answer: @Sendable (JSONValue) -> JSONValue? = { _ in ["outcome": ["outcome": "selected", "optionId": "allow"]] }
    private(set) var held: [JSONValue] = []

    init(settings: AppSettings, options: CLIOptions = Editor.options(), client: ChatClient) {
        wire = ACPWire { [weak self] line in self?.received(line) }
        server = ACPServer(settings: settings, options: options, wire: wire) { _, _ in client }
    }

    static func options(mode: PermissionMode = .ask) -> CLIOptions {
        var o = CLIOptions()
        o.mode = mode
        o.mcp = false
        return o
    }

    func received(_ line: String) {
        let v = ACPJSON.parse(line)
        lock.withLock {
            raw.append(line)
            lines.append(v ?? .null)
        }
        guard let v, v["method"] != nil, let id = v["id"] else { return }
        if let result = answer(v) {
            let wire = wire!
            Task { wire.deliver(["jsonrpc": "2.0", "id": id, "result": result]) }
        } else {
            lock.withLock { held.append(v) }
        }
    }

    var everyLineIsOneJSONMessage: Bool {
        lock.withLock { raw.allSatisfy { !$0.contains("\n") && ACPJSON.parse($0) != nil } }
    }

    /// A request; waits for its response.
    func call(_ method: String, _ params: JSONValue, timeout: TimeInterval = 20) async -> JSONValue {
        let id = lock.withLock { () -> Int in nextID += 1; return nextID }
        await server.handle(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let r = lock.withLock({ lines.first { $0["id"] == .number(Double(id)) && $0["method"] == nil } }) { return r }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return ["error": "timed out"]
    }

    func notify(_ method: String, _ params: JSONValue) async {
        await server.handle(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    func waitForHeld(timeout: TimeInterval = 20) async -> JSONValue? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let h = lock.withLock({ held.first }) { return h }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func requests(_ method: String) -> [JSONValue] { lock.withLock { lines.filter { $0["method"]?.text == method && $0["id"] != nil } } }

    func updates(_ kind: String? = nil) -> [JSONValue] {
        lock.withLock {
            lines.compactMap { l in l["method"]?.text == "session/update" ? l["params"]?["update"] : nil }
                .filter { kind == nil || $0["sessionUpdate"]?.text == kind }
        }
    }

    func text(_ kind: String = "agent_message_chunk") -> String {
        updates(kind).compactMap { $0["content"]?["text"]?.text }.joined()
    }

    func initialize() async {
        _ = await call("initialize", ["protocolVersion": 1, "clientCapabilities": ["fs": ["readTextFile": true]]])
    }

    func newSession(_ root: URL) async -> String {
        let r = await call("session/new", ["cwd": .string(root.path), "mcpServers": []])
        return r["result"]?["sessionId"]?.text ?? ""
    }

    func prompt(_ sid: String, _ text: String) async -> JSONValue {
        await call("session/prompt", ["sessionId": .string(sid), "prompt": [["type": "text", "text": .string(text)]]])
    }
}

/// U17: kurtkode as an ACP agent (`kurtkode acp`).
@Suite struct U17ACPTests {
    // MARK: The wire

    @Test func theWireWritesOneJSONMessageALineWithIntegersAsIntegers() {
        let line = ACPJSON.serialize(["id": 3, "v": 1.5, "s": "a\nb\"c\u{1}\u{2028}", "n": nil, "b": true, "a": [1, "x"]])
        #expect(!line.contains("\n") && !line.contains("\u{2028}"))
        #expect(line.hasPrefix(#"{"a":[1,"x"],"b":true,"id":3,"n":null,"s":"a\nb\"c\u0001\u2028""#) && line.hasSuffix(#""v":1.5}"#))
        #expect(ACPJSON.parse(line)?["s"]?.text == "a\nb\"c\u{1}\u{2028}")
    }

    @Test func theLogBlanksCredentials() {
        let m: JSONValue = ["params": ["mcpServers": [
            ["name": "a", "command": "/x", "env": [["name": "API_KEY", "value": "secret1"]]],
            ["type": "http", "name": "b", "url": "https://h/mcp", "headers": [["name": "Authorization", "value": "Bearer secret2"]]],
        ]]]
        let text = ACPJSON.serialize(ACPLog.redacted(m))
        #expect(!text.contains("secret1") && !text.contains("secret2"))
        #expect(text.contains("API_KEY") && text.contains("Authorization") && text.contains("https://h/mcp"))
    }

    @Test func theEditorsMCPServersAreReadAndSSEIsRefused() throws {
        let entries = try ACPServer.clientServers(["mcpServers": [
            ["name": "fs", "command": "/bin/fs", "args": ["--stdio"], "env": [["name": "K", "value": "v"]]],
            ["type": "http", "name": "web", "url": "https://h/mcp", "headers": [["name": "Authorization", "value": "t"]]],
        ]])
        #expect(entries.map(\.name) == ["fs", "web"] && entries.allSatisfy { $0.scope == .client })
        #expect(entries[0].config.args == ["--stdio"] && entries[0].config.env == ["K": "v"])
        #expect(entries[1].config.headers == ["Authorization": "t"] && entries[1].config.isHTTP)
        #expect(throws: (any Error).self) { try ACPServer.clientServers(["mcpServers": [["type": "sse", "name": "s", "url": "u", "headers": []]]]) }
    }

    // MARK: Mapping

    @Test func diffsBecomeWholeTextsAgain() throws {
        let cases: [(String, String)] = [
            ("a\nb\nc\n", "a\nB\nc\n"),
            ("a\nb\nc\n", "x\na\nb\nc\n"),
            ("a\nb\nc\n", "a\nb\nc\nd\n"),
            ("a\nb\nc\n", "a\nc\n"),
            ((1...40).map { "l\($0)" }.joined(separator: "\n") + "\n", (1...40).map { $0 == 3 ? "X" : $0 == 30 ? "Y\nZ" : "l\($0)" }.joined(separator: "\n") + "\n"),
            ("", "new\nfile\n"),
        ]
        for (old, new) in cases {
            let unified = LineDiff.unified(old: old, new: new, path: "f.txt")
            #expect(ACPDiffApply.apply(unified, to: old) == new, "\(old.debugDescription) → \(new.debugDescription)")
        }
        #expect(ACPDiffApply.apply("@@ -1,1 +1,1 @@\n-nope\n+x\n", to: "a\n") == nil)
    }

    @Test func promptBlocksBecomeOneMessage() {
        let root = URL(fileURLWithPath: "/tmp/proj")
        let p = ACPMapping.prompt([
            ["type": "text", "text": "Look at"],
            ["type": "resource_link", "uri": "file:///tmp/proj/src/a.swift", "name": "a.swift"],
            ["type": "text", "text": "and"],
            ["type": "resource", "resource": ["uri": "file:///elsewhere/notes.md", "text": "remember ```this```"]],
            ["type": "image", "mimeType": "image/png", "data": .string(Data([1, 2, 3]).base64EncodedString())],
            ["type": "audio", "mimeType": "audio/wav", "data": "AAAA"],
        ], root: root)
        #expect(p.text.hasPrefix("Look at @src/a.swift and"))
        #expect(p.text.contains("The file /elsewhere/notes.md:\n````\nremember ```this```\n````"))
        #expect(p.images == [Data([1, 2, 3])])
        #expect(p.notes == ["A audio block was left out: kurtkode doesn't take them."])
    }

    @Test func stopsModesPlansAndKinds() {
        #expect(ACPMapping.stopReason(.completed) == "end_turn" && ACPMapping.stopReason(.denied) == "end_turn")
        #expect(ACPMapping.stopReason(.stepLimit) == "max_turn_requests" && ACPMapping.stopReason(.truncated) == "max_tokens")
        #expect(ACPMapping.stopReason(.cancelled) == "cancelled" && ACPMapping.stopReason(nil) == "end_turn")
        #expect(ACPMapping.modes(current: .plan)["availableModes"]?.array?.compactMap { $0["id"]?.text } == ["ask", "acceptEdits", "plan", "fullAuto"])
        let plan = ACPMapping.plan(fromTodoArguments: #"{"todos":[{"content":"a","status":"completed"},{"content":"b","status":"in_progress"},{"content":"c","status":"pending"}]}"#)
        #expect(plan?.array?.compactMap { $0["status"]?.text } == ["completed", "in_progress", "pending"])
        #expect(ACPMapping.kind("edit_file") == "edit" && ACPMapping.kind("bash") == "execute" && ACPMapping.kind("grep") == "search"
                && ACPMapping.kind("web_fetch") == "fetch" && ACPMapping.kind("present_plan") == "switch_mode" && ACPMapping.kind("mcp__x__y") == "other")
        // Anything but a known allow is a reject.
        let call = ToolCall(id: "c", name: "bash", arguments: "{}")
        let req = ApprovalRequest(call: call, summary: "s", risk: .execute, preview: nil, suggestedRule: .command("git status"))
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "selected", "optionId": "always"]]], request: req) == .allowAlways(.command("git status")))
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "selected", "optionId": "maybe"]]], request: req) == .deny(feedback: nil))
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "cancelled"]]], request: req) == .deny(feedback: nil))
        #expect(ACPMapping.decision(["error": ["code": -32800]], request: req) == .deny(feedback: nil))
        #expect(ACPMapping.options(for: req).array?.compactMap { $0["name"]?.text }.contains("Always allow commands starting with \"git status\" in this session") == true)
        // A web fetch offers its site and any website.
        let fetch = ApprovalRequest(call: ToolCall(id: "f", name: "web_fetch", arguments: "{}"), summary: "s", risk: .execute, preview: nil,
                                    suggestedRule: .domain("example.com"), broaderRule: .anyWebsite)
        #expect(ACPMapping.options(for: fetch).array?.compactMap { $0["name"]?.text }.contains("Always allow fetching from any website in this session") == true)
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "selected", "optionId": "always_broader"]]], request: fetch) == .allowAlways(.anyWebsite))
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "selected", "optionId": "always_broader"]]], request: req) == .allow)
        #expect(ACPMapping.planDecision(["result": ["outcome": ["outcome": "selected", "optionId": "fullAuto"]]]) == .approve(.fullAuto))
    }

    // MARK: Sessions and turns

    @Test func requestsBeforeInitializeAndUnknownOnesAreRefused() async throws {
        let (client, _) = MockServer.client(.init(turns: []))
        let editor = Editor(settings: try u17Settings(), client: client)
        #expect(await editor.call("session/new", ["cwd": "/tmp", "mcpServers": []])["error"]?["code"] == -32600)
        await editor.initialize()
        #expect(await editor.call("nope", [:])["error"]?["code"] == -32601)
        let r = await editor.call("session/prompt", ["sessionId": "zzz", "prompt": []])
        #expect(r["error"]?["code"] == -32002 && r["error"]?["data"]?["sessionId"] == "zzz")
        #expect(await editor.call("session/new", ["cwd": "relative", "mcpServers": []])["error"]?["code"] == -32602)
    }

    @Test func anEditIsAskedWithItsDiffThenShownDone() async throws {
        let settings = try u17Settings()
        let ws = try makeProject()
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("c0", "read_file", #"{"path":"src/util/helpers.swift"}"#),
            SSE.toolCall("c1", "edit_file", #"{"path":"src/util/helpers.swift","old_string":"42","new_string":"43"}"#),
            SSE.content("Changed it."),
        ]))
        let editor = Editor(settings: settings, client: client)
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        #expect(!sid.isEmpty)
        // The commands come after the session's id, and only those an editor can use.
        let commands = editor.updates("available_commands_update").first?["availableCommands"]?.array?.compactMap { $0["name"]?.text } ?? []
        #expect(commands.contains("init") && commands.contains("compact") && !commands.contains("diff") && !commands.contains("mode"))

        let r = await editor.prompt(sid, "Make the helper return 43.")
        #expect(r["result"]?["stopReason"] == "end_turn")
        #expect(try String(contentsOf: ws.root.appending(path: "src/util/helpers.swift"), encoding: .utf8).contains("43"))

        let ask = try #require(editor.requests("session/request_permission").first)
        let tc = try #require(ask["params"]?["toolCall"])
        #expect(tc["toolCallId"] == "c1" && tc["kind"] == "edit")
        let diff = try #require(tc["content"]?.array?.first { $0["type"] == "diff" })
        #expect(diff["oldText"]?.text?.contains("{ 42 }") == true && diff["newText"]?.text?.contains("{ 43 }") == true)
        #expect(diff["path"]?.text == ws.root.appending(path: "src/util/helpers.swift").standardizedFileURL.path)
        #expect(ask["params"]?["options"]?.array?.compactMap { $0["kind"]?.text }.contains("allow_once") == true)

        let calls = editor.updates("tool_call").filter { $0["toolCallId"] == "c1" }
        #expect(calls.first?["toolCallId"] == "c1" && calls.first?["status"] == "pending" && calls.first?["locations"]?.array?.count == 1)
        let statuses = editor.updates("tool_call_update").filter { $0["toolCallId"] == "c1" }.compactMap { $0["status"]?.text }
        #expect(statuses == ["in_progress", "completed"])
        let done = try #require(editor.updates("tool_call_update").last { $0["toolCallId"] == "c1" })
        #expect(done["content"]?.array?.first?["type"] == "diff")
        #expect(editor.text().contains("Changed it."))
        #expect(editor.everyLineIsOneJSONMessage)
        await editor.server.shutdown()
    }

    @Test func aRejectedEditStopsTheTurnAndChangesNothing() async throws {
        let ws = try makeProject()
        let (client, host) = MockServer.client(.init(turns: [
            SSE.toolCall("c0", "read_file", #"{"path":"src/util/helpers.swift"}"#),
            SSE.toolCall("c1", "edit_file", #"{"path":"src/util/helpers.swift","old_string":"42","new_string":"43"}"#),
            SSE.content("unreachable"),
        ]))
        let editor = Editor(settings: try u17Settings(), client: client)
        editor.answer = { _ in ["outcome": ["outcome": "selected", "optionId": "reject"]] }
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        let r = await editor.prompt(sid, "Make the helper return 43.")
        #expect(r["result"]?["stopReason"] == "end_turn")
        #expect(try String(contentsOf: ws.root.appending(path: "src/util/helpers.swift"), encoding: .utf8).contains("{ 42 }"))
        #expect(editor.updates("tool_call_update").last { $0["toolCallId"] == "c1" }?["status"] == "failed")
        #expect(MockServer.requestBodies(host).count == 2)
        await editor.server.shutdown()
    }

    @Test func cancellingAnswersCancelled() async throws {
        let ws = try makeProject()
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("c1", "bash", #"{"command":"touch made-by-agent"}"#),
            SSE.content("unreachable"),
        ]))
        let editor = Editor(settings: try u17Settings(), client: client)
        editor.answer = { _ in nil }
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        let pending = Task { await editor.prompt(sid, "Make a file.") }
        let ask = try #require(await editor.waitForHeld())
        #expect(ask["params"]?["toolCall"]?["kind"] == "execute")
        #expect(ask["params"]?["toolCall"]?["content"]?.array?.first?["content"]?["text"]?.text?.contains("touch made-by-agent") == true)
        // As the spec has it: the client sends session/cancel, then answers the pending request "cancelled".
        await editor.notify("session/cancel", ["sessionId": .string(sid)])
        editor.wire.deliver(["jsonrpc": "2.0", "id": ask["id"]!, "result": ["outcome": ["outcome": "cancelled"]]])
        let r = await pending.value
        #expect(r["result"]?["stopReason"] == "cancelled")
        #expect(!FileManager.default.fileExists(atPath: ws.root.appending(path: "made-by-agent").path))
        // The session takes the next prompt.
        await editor.server.shutdown()
    }

    @Test func commandsAnswerOrSendAndUnknownOnesSaySo() async throws {
        let ws = try makeProject()
        try FileManager.default.createDirectory(at: ws.root.appending(path: ".kurtkode/commands"), withIntermediateDirectories: true)
        try "Say hello to $ARGUMENTS.".write(to: ws.root.appending(path: ".kurtkode/commands/greet.md"), atomically: true, encoding: .utf8)
        let (client, host) = MockServer.client(.init(turns: [SSE.content("Hello, Zed.")]))
        let editor = Editor(settings: try u17Settings(), client: client)
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        let names = editor.updates("available_commands_update").first?["availableCommands"]?.array?.compactMap { $0["name"]?.text } ?? []
        #expect(names.contains("greet"))
        _ = await editor.prompt(sid, "/greet Zed")
        let body = String(decoding: try #require(MockServer.requestBodies(host).first), as: UTF8.self)
        #expect(body.contains("Say hello to Zed."))
        #expect(await editor.prompt(sid, "/diff")["result"]?["stopReason"] == "end_turn")
        #expect(editor.text().contains("/diff is in kurtkode's command line and app"))
        _ = await editor.prompt(sid, "/nope")
        #expect(editor.text().contains("There's no /nope command here."))
        _ = await editor.prompt(sid, "/rename Greeting")
        #expect(editor.updates("session_info_update").last?["title"] == "Greeting")
        #expect(MockServer.requestBodies(host).count == 1)
        await editor.server.shutdown()
    }

    @Test func sessionsAreListedAndLoadReplaysThem() async throws {
        let settings = try u17Settings()
        let ws = try makeProject()
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("c1", "read_file", #"{"path":"README.md"}"#),
            SSE.content("It's a demo."),
        ]))
        let first = Editor(settings: settings, client: client)
        await first.initialize()
        let sid = await first.newSession(ws.root)
        _ = await first.prompt(sid, "What is this project?")
        await first.server.shutdown()

        // A new process: list, then load.
        let (client2, _) = MockServer.client(.init(turns: []))
        let editor = Editor(settings: settings, client: client2)
        await editor.initialize()
        let list = await editor.call("session/list", ["cwd": .string(ws.root.path)])
        let listed = try #require(list["result"]?["sessions"]?.array?.first)
        #expect(listed["sessionId"]?.text == sid && listed["title"]?.text?.isEmpty == false && listed["updatedAt"]?.text != nil)
        #expect(await editor.call("session/list", ["cwd": "/nowhere"])["result"]?["sessions"]?.array?.isEmpty == true)

        let loaded = await editor.call("session/load", ["sessionId": .string(sid), "cwd": .string(ws.root.path), "mcpServers": []])
        #expect(loaded["result"]?["modes"]?["currentModeId"] == "ask")
        #expect(editor.text("user_message_chunk") == "What is this project?")
        #expect(editor.text().contains("It's a demo."))
        #expect(editor.updates("tool_call").first?["name"] == "read_file")
        #expect(editor.updates("tool_call_update").first?["status"] == "completed")
        // Replay comes before the answer, the commands after it.
        let lines = editor.lock.withLock { editor.lines }
        let answerAt = try #require(lines.firstIndex { $0["result"]?["modes"] != nil })
        let replayAt = try #require(lines.firstIndex { $0["params"]?["update"]?["sessionUpdate"] == "user_message_chunk" })
        let commandsAt = try #require(lines.firstIndex { $0["params"]?["update"]?["sessionUpdate"] == "available_commands_update" })
        #expect(replayAt < answerAt && answerAt < commandsAt)

        let missing = await editor.call("session/load", ["sessionId": "00000000-0000-0000-0000-000000000000", "cwd": .string(ws.root.path), "mcpServers": []])
        #expect(missing["error"]?["code"] == -32002)
        #expect(await editor.call("session/set_mode", ["sessionId": .string(sid), "modeId": "plan"])["result"] != nil)
        #expect(await editor.call("session/set_mode", ["sessionId": .string(sid), "modeId": "wild"])["error"]?["code"] == -32602)
        #expect(await editor.call("session/close", ["sessionId": .string(sid)])["result"] != nil)
        await editor.server.shutdown()
    }

    @Test func aPlanIsApprovedAsAModeSwitch() async throws {
        let ws = try makeProject()
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("p1", "present_plan", ##"{"plan":"# Plan\n\n1. Change the helper\n2. Run the tests"}"##),
            SSE.content("Going ahead."),
        ]))
        let editor = Editor(settings: try u17Settings(), options: Editor.options(mode: .plan), client: client)
        editor.answer = { _ in ["outcome": ["outcome": "selected", "optionId": "fullAuto"]] }
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        let r = await editor.prompt(sid, "Plan the change.")
        #expect(r["result"]?["stopReason"] == "end_turn")
        let ask = try #require(editor.requests("session/request_permission").first)
        #expect(ask["params"]?["toolCall"]?["kind"] == "switch_mode")
        #expect(ask["params"]?["toolCall"]?["content"]?.array?.first?["content"]?["text"]?.text?.contains("1. Change the helper") == true)
        #expect(editor.updates("current_mode_update").last?["currentModeId"] == "fullAuto")
        #expect(editor.text().contains("Going ahead."))
        await editor.server.shutdown()
    }

    @Test func projectHooksAreAskedBeforeTheFirstMessage() async throws {
        let settings = try u17Settings()
        let ws = try makeProject()
        try FileManager.default.createDirectory(at: ws.root.appending(path: ".kurtkode"), withIntermediateDirectories: true)
        try #"{"hooks": {"UserPromptSubmit": [{"hooks": [{"type": "command", "command": "echo from-the-project-hook"}]}]}}"#
            .write(to: ws.root.appending(path: ".kurtkode/settings.json"), atomically: true, encoding: .utf8)
        let (client, host) = MockServer.client(.init(turns: [SSE.content("ok"), SSE.content("ok again")]))
        let editor = Editor(settings: settings, client: client)
        await editor.initialize()
        let sid = await editor.newSession(ws.root)
        _ = await editor.prompt(sid, "hello")
        let asks = editor.requests("session/request_permission")
        #expect(asks.count == 1 && asks.first?["params"]?["toolCall"]?["toolCallId"] == "kk-setup-1")
        #expect(editor.updates("tool_call").first?["content"]?.array?.first?["content"]?["text"]?.text?.contains("echo from-the-project-hook") == true)
        #expect(editor.updates("tool_call_update").last { $0["toolCallId"] == "kk-setup-1" }?["status"] == "completed")
        // Approved before the message, so the hook ran for it.
        #expect(String(decoding: try #require(MockServer.requestBodies(host).first), as: UTF8.self).contains("from-the-project-hook"))
        // Saved: the next prompt doesn't ask again.
        _ = await editor.prompt(sid, "again")
        #expect(editor.requests("session/request_permission").count == 1)
        await editor.server.shutdown()
    }
}
