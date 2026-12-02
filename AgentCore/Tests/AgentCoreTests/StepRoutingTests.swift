import Foundation
import Testing
@testable import AgentCore

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AgentEvent] = []
    func add(_ e: AgentEvent) { lock.withLock { events.append(e) } }
    var replies: [ChatMessage] { lock.withLock { events.compactMap { if case .assistant(let m) = $0 { m } else { nil } } } }
    var costs: [CostEntry] { lock.withLock { events.compactMap { if case .cost(let c) = $0 { c } else { nil } } } }
}

private func result(_ name: String, error: Bool = false, exit: Int32? = nil) -> ChatMessage {
    ChatMessage(role: .tool, content: "", toolCallID: "c",
                toolResult: ToolResultInfo(toolName: name, isError: error, truncated: false, duration: 0, exitCode: exit))
}

private let call = ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "c", name: "bash", arguments: "{}")])

/// Runs the loop with a main model and a worker on one mock server; returns the events and each request's model and tools.
private func run(_ turns: [[Data]], routing: StepRouting, ws: Workspace) async throws -> (Events, models: [String], tools: [String]) {
    let (client, host) = MockServer.client(.init(turns: turns))
    let events = Events()
    var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: .fullAuto))
    config.worker = WorkerModel(client: client, model: "worker-m")
    config.routing = routing
    await AgentLoop.run(client: client, model: "main-m", systemPrompt: "S", history: [.user("fix it")],
                        config: config, workspace: ws) { events.add($0) }
    var models: [String] = [], tools: [String] = []
    for body in MockServer.requestBodies(host) {
        let o = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        models.append(o["model"] as? String ?? "?")
        let t = try JSONSerialization.data(withJSONObject: o["tools"] ?? [], options: .sortedKeys)
        tools.append(String(decoding: t, as: UTF8.self))
    }
    return (events, models, tools)
}


/// An Anthropic stream for one reply: a bash call with `command`, or text when `command` is nil.
private func claude(_ command: String?, model: String) -> [Data] {
    var lines = [#"{"type":"message_start","message":{"id":"msg_\#(UUID().uuidString.prefix(6))","model":"\#(model)","usage":{"input_tokens":10,"output_tokens":1}}}"#]
    if let command {
        let args = String(decoding: try! JSONEncoder().encode(String(decoding: try! JSONSerialization.data(withJSONObject: ["command": command]), as: UTF8.self)), as: UTF8.self)
        lines += [#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_\#(UUID().uuidString.prefix(6))","name":"bash","input":{}}}"#,
                  #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":\#(args)}}"#,
                  #"{"type":"content_block_stop","index":0}"#,
                  #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}"#]
    } else {
        lines += [#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"done"}}"#,
                  #"{"type":"content_block_stop","index":0}"#,
                  #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}"#]
    }
    return (lines + [#"{"type":"message_stop"}"#]).map { Data("data: \($0)\n\n".utf8) }
}

/// The blocks of a sent Anthropic body that carry a breakpoint, as (message, block).
private func marks(_ body: Data) throws -> [[Int]] {
    let o = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let messages = try #require(o["messages"] as? [[String: Any]])
    var out: [[Int]] = []
    for (i, m) in messages.enumerated() {
        for (j, b) in ((m["content"] as? [[String: Any]]) ?? []).enumerated() where b["cache_control"] != nil { out.append([i, j]) }
    }
    return out
}

@Suite struct StepRoutingTests {
    @Test func outcomeOfTheMessagesSinceTheLastReply() {
        #expect(StepOutcome.of([.user("hi")]) == .start)
        #expect(StepOutcome.of([.user("hi"), call, result("bash", exit: 0)]) == .ok)
        #expect(StepOutcome.of([.user("hi"), call, result("bash", exit: 2)]) == .trouble("bash exited 2"))
        #expect(StepOutcome.of([.user("hi"), call, result("edit_file", error: true)]) == .trouble("edit_file failed"))
        #expect(StepOutcome.of([.user("hi"), call, result("bash"), .user("and also")]) == .start)
        #expect(StepOutcome.of([.user("hi"), call, FrozenSystemPrompt.noteMessage("try again")]) == .trouble("the loop nudged the model"))
    }

    @Test func followThroughGoesBackToTheMainModelOnTrouble() {
        var r = StepRouter(policy: .followThrough)
        r.maxWorkerStreak = 2
        #expect(r.choose(after: .start).0 == .main)
        #expect(r.choose(after: .ok).0 == .worker("the last step's calls all succeeded"))
        let (back, note) = r.choose(after: .trouble("bash exited 1"))
        #expect(back == .main)
        #expect(note == "Back on the main model: bash exited 1.")
        #expect(r.choose(after: .ok).0 != .main)
        #expect(r.choose(after: .ok).0 != .main)
        let (limit, limitNote) = r.choose(after: .ok)       // the streak's limit: the main model looks
        #expect(limit == .main)
        #expect(limitNote == "Back on the main model after 2 worker steps in a row.")
        #expect(r.choose(after: .trouble("x")).1 == nil)    // already on the main model: nothing to say
    }

    @Test func checkedSendsAWorkersFinishBackToTheMainModel() {
        var r = StepRouter(policy: .checked)
        #expect(r.mainEndsTurn && !StepRouter(policy: .followThrough).mainEndsTurn)
        #expect(r.choose(after: .start).0 == .main)
        #expect(r.choose(after: .ok).0 == .worker("the last step's calls all succeeded"))
        r.workerWouldFinish()
        #expect(r.choose(after: .ok) == (.main, "Back on the main model: the worker's reply would have ended the turn."))
        #expect(r.choose(after: .ok).0 != .main)            // the main model's step went well: the worker again
    }

    @Test func checkedInTheLoop() async throws {
        let ws = try makeProject()
        let (client, host) = MockServer.client(.init(turns: [
            SSE.toolCalls([("c1", "bash", #"{"command":"true"}"#)]),
            SSE.content("worker says done"),
            SSE.toolCalls([("c2", "bash", #"{"command":"true"}"#)]),
            SSE.content("worker says done again"),
            SSE.content("main says done"),
        ]))
        let events = Events()
        var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: .fullAuto))
        config.worker = WorkerModel(client: client, model: "worker-m")
        config.routing = .checked
        await AgentLoop.run(client: client, model: "main-m", systemPrompt: "S", history: [.user("fix it")],
                            config: config, workspace: ws) { events.add($0) }
        let bodies = MockServer.requestBodies(host)
        let models = try bodies.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any])["model"] as? String }
        #expect(models == ["main-m", "worker-m", "main-m", "worker-m", "main-m"])
        // The worker's finish is stored, paid for and noted, but never sent: the main model goes on from the same history.
        let replies = events.replies
        #expect(replies.map { $0.meta?.unsent == true } == [false, true, false, true, false])
        #expect(replies[1].meta?.notes?.contains("The worker's reply would have ended the turn; the main model takes the step instead.") == true)
        #expect(replies[2].meta?.notes?.contains("Back on the main model: the worker's reply would have ended the turn.") == true)
        #expect(bodies.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("worker says done") })
        #expect(events.costs.map(\.purpose) == [.reply, .workerReply, .reply, .workerReply, .reply])
    }

    @Test func alternateAndOff() {
        var a = StepRouter(policy: .alternate)
        #expect([StepOutcome.start, .ok, .ok, .ok].map { a.choose(after: $0).0 == .main } == [true, false, true, false])
        var off = StepRouter(policy: .off)
        #expect([StepOutcome.start, .ok, .ok].allSatisfy { off.choose(after: $0).0 == .main })
    }

    @Test func handOffLastsUntilHandBackOrTrouble() {
        var r = StepRouter(policy: .handOff)
        #expect(r.choose(after: .start).0 == .main)
        #expect(r.choose(after: .ok).0 == .main)                       // nothing handed off yet
        #expect(r.handle("hand_back", onWorker: false, worker: "w")?.isError == true)
        #expect(r.handle("hand_off", onWorker: false, worker: "w")?.isError == false)
        #expect(r.choose(after: .ok).0 == .worker("handed off"))
        #expect(r.handle("hand_off", onWorker: true, worker: "w")?.isError == true)
        #expect(r.choose(after: .ok).0 == .worker("handed off"))
        #expect(r.handle("hand_back", onWorker: true, worker: "w")?.isError == false)
        #expect(r.choose(after: .ok).0 == .main)
        _ = r.handle("hand_off", onWorker: false, worker: "w")
        #expect(r.choose(after: .ok).0 != .main)
        #expect(r.choose(after: .trouble("go vet exited 1")) == (.main, "Back on the main model: go vet exited 1."))
        #expect(r.choose(after: .ok).0 == .main)                       // trouble ends the hand-off
        #expect(r.handle("read_file", onWorker: false, worker: "w") == nil)
    }

    @Test func followThroughInTheLoop() async throws {
        let ws = try makeProject()
        let (events, models, tools) = try await run([
            SSE.toolCalls([("c1", "bash", #"{"command":"true"}"#)]),
            SSE.toolCalls([("c2", "bash", #"{"command":"exit 3"}"#)]),
            SSE.content("done"),
        ], routing: .followThrough, ws: ws)
        #expect(models == ["main-m", "worker-m", "main-m"])
        // One tool list for both models from the start: a switch reads each model's cache, never rewrites it.
        #expect(Set(tools).count == 1)
        #expect(events.costs.map(\.purpose) == [.reply, .workerReply, .reply])
        let replies = events.replies
        #expect(replies[1].meta?.notes?.contains { $0.hasPrefix("Routed to the worker model worker-m") } == true)
        #expect(replies[2].meta?.notes?.contains("Back on the main model: bash exited 3.") == true)
    }

    @Test func handOffInTheLoop() async throws {
        let ws = try makeProject()
        let (events, models, tools) = try await run([
            SSE.toolCalls([("c1", "hand_off", #"{"instructions":"run the tests"}"#)]),
            SSE.toolCalls([("c2", "bash", #"{"command":"true"}"#)]),
            SSE.toolCalls([("c3", "hand_back", #"{"reason":"they pass"}"#)]),
            SSE.content("done"),
        ], routing: .handOff, ws: ws)
        #expect(models == ["main-m", "worker-m", "worker-m", "main-m"])
        #expect(Set(tools).count == 1)
        #expect(tools[0].contains("\"hand_off\"") && tools[0].contains("\"hand_back\""))
        let results = events.replies.flatMap(\.toolCalls).map(\.name)
        #expect(results == ["hand_off", "bash", "hand_back"])
    }

    @Test func offWithAWorkerKeepsEveryStepOnTheMainModel() async throws {
        let ws = try makeProject()
        let (_, models, tools) = try await run([
            SSE.toolCalls([("c1", "bash", #"{"command":"true"}"#)]), SSE.content("done"),
        ], routing: .off, ws: ws)
        #expect(models == ["main-m", "main-m"])
        #expect(!tools[0].contains("hand_off"))
    }

    @Test func switchNoteSaysAWarmModelComesBackCheaply() throws {
        let note = try #require(PriceList.switchNote(promptTokens: 50_000, api: .anthropic, model: "claude-haiku-5-5", fromThinking: false))
        #expect(note.contains("switching back costs only what was added since"))
        #expect(!note.contains("costs as much again."))
    }

    @Test func aBreakpointGoesWhereTheModelsOwnLastRequestEnded() throws {
        let t = ToolCall(id: "c1", name: "bash", arguments: "{}")
        let history: [ChatMessage] = [.system("S"), .user("go"), ChatMessage(role: .assistant, content: "", toolCalls: [t]),
                                      ChatMessage(role: .tool, content: "ok", toolCallID: "c1"), .user("more")]
        var r = ChatRequest(model: "claude-sonnet-5-5", messages: history, maxTokens: 100)
        #expect(try marks(AnthropicWire.encodeRequest(r)).isEmpty)
        r.cacheMark = 3                                        // after the tool result, which shares a turn with "more"
        #expect(try marks(AnthropicWire.encodeRequest(r)) == [[2, 0]])
        r.cacheMark = 4                                        // the end: the automatic breakpoint is there already
        #expect(try marks(AnthropicWire.encodeRequest(r)).isEmpty)
        r.cacheMark = 3
        r.oneOff = true
        #expect(try marks(AnthropicWire.encodeRequest(r)).isEmpty)
    }

    @Test func aReturningModelMarksItsOwnLastRequest() async throws {
        let ws = try makeProject()
        let (client, host) = MockServer.client(.init(turns: [
            claude("true", model: "main-m"), claude("true", model: "worker-m"), claude("exit 3", model: "worker-m"), claude(nil, model: "main-m"),
        ]), api: .anthropic)
        var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: .fullAuto))
        config.worker = WorkerModel(client: client, model: "worker-m")
        config.routing = .followThrough
        await AgentLoop.run(client: client, model: "main-m", systemPrompt: "S", history: [.user("fix it")], config: config, workspace: ws) { _ in }
        let bodies = MockServer.requestBodies(host)
        #expect(bodies.count == 4)
        let models = try bodies.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any])["model"] as? String }
        #expect(models == ["main-m", "worker-m", "worker-m", "main-m"])
        #expect(try marks(bodies[0]).isEmpty && marks(bodies[1]).isEmpty)  // first visits
        #expect(try marks(bodies[2]) == [[2, 0]])            // the worker's last request ended at the first tool result
        #expect(try marks(bodies[3]) == [[0, 0]])            // the main model's ended at the user's message
    }
}
