import Foundation
import Testing
@testable import AgentCore

/// CACHING_PLAN.md 3.1: the Responses API, as the ChatGPT plan's route takes it.
struct ResponsesWireTests {
    static func body(_ r: ChatRequest, plan: Bool = true) throws -> [String: JSONValue] {
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: try ResponsesWire.encodeRequest(r, plan: plan)) else { return [:] }
        return o
    }

    static let readTool = ToolDefinition(name: "read_file", description: "Reads a file", parameters: ["type": "object"])

    @Test func thePlansRouteGetsWhatItTakes() throws {
        var call = ChatMessage(role: .assistant, content: "")
        call.toolCalls = [ToolCall(id: "call_1", name: "read_file", arguments: #"{"path":"a"}"#)]
        var r = ChatRequest(model: "gpt-6.1-sol", messages: [.system("RULES"), .user("Read a."), call,
                                                             ChatMessage(role: .tool, content: "text of a", toolCallID: "call_1")],
                            tools: [Self.readTool], maxTokens: 4000, temperature: 0.2)
        r.reasoningEffort = "medium"
        r.cacheKey = "s1"
        let o = try Self.body(r)
        #expect(o["store"] == false && o["stream"] == true && o["instructions"] == "RULES")
        #expect(o["include"] == ["reasoning.encrypted_content"] && o["prompt_cache_key"] == "s1")
        #expect(o["reasoning"] == ["effort": "medium", "summary": "auto"])
        // Refused on the plan's route: not sent.
        #expect(o["max_output_tokens"] == nil && o["temperature"] == nil && o["prompt_cache_retention"] == nil)
        // Tools in a namespace.
        guard case .array(let tools)? = o["tools"], case .object(let ns) = tools[0] else { Issue.record("tools"); return }
        #expect(ns["type"] == "namespace" && ns["name"] == "functions")
        #expect(String(describing: ns["tools"]).contains("read_file"))
        // The history as items; no system item (the route refuses them).
        guard case .array(let input)? = o["input"] else { Issue.record("input"); return }
        #expect(input.count == 3)
        #expect(input[0] == ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Read a."]]])
        #expect(input[1] == ["type": "function_call", "call_id": "call_1", "name": "read_file", "arguments": #"{"path":"a"}"#,
                             "namespace": "functions"])
        #expect(input[2] == ["type": "function_call_output", "call_id": "call_1", "output": "text of a"])
        #expect(!String(decoding: try ResponsesWire.encodeRequest(r, plan: true), as: UTF8.self).contains("\"system\""))
        // With an API key: an output cap, plain function tools.
        let api = try Self.body(r, plan: false)
        #expect(api["max_output_tokens"] == 4000)
        guard case .array(let plain)? = api["tools"], case .object(let t) = plain[0] else { Issue.record("plain"); return }
        #expect(t["type"] == "function" && t["name"] == "read_file")
    }

    @Test func aReplyGoesBackAsItCameWithItsReasoning() throws {
        let items: JSONValue = [
            ["type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "ENC"],
            ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "read_file", "arguments": "{}", "namespace": "functions"],
        ]
        var reply = ChatMessage(role: .assistant, content: "")
        reply.toolCalls = [ToolCall(id: "call_1", name: "read_file", arguments: "{}")]
        reply.native = NativeContent(api: .responses, model: "gpt-6.1-sol", blocks: items)
        let same = ResponsesWire.assistantItems(reply, model: "gpt-6.1-sol", plan: true)
        #expect(JSONValue.array(same) == items)
        #expect(NativeWire.carriesReasoning(reply, api: .responses, model: "gpt-6.1-sol"))
        // Another model can't read this one's reasoning: the call goes back without it.
        let other = ResponsesWire.assistantItems(reply, model: "gpt-6-luna", plan: true)
        #expect(other.count == 1 && ResponsesWire.kind(other[0]) == "function_call")
        // A call the loop renamed no longer matches the items: rebuilt.
        reply.toolCalls = [ToolCall(id: "call_1", name: "read_files", arguments: "{}")]
        let rebuilt = ResponsesWire.assistantItems(reply, model: "gpt-6.1-sol", plan: true)
        #expect(rebuilt == [["type": "function_call", "call_id": "call_1", "name": "read_files", "arguments": "{}", "namespace": "functions"]])
    }

    static func sse(_ events: [[String: JSONValue]]) throws -> [Data] {
        try events.map { e in
            let json = String(decoding: try JSONEncoder().encode(JSONValue.object(e)), as: UTF8.self)
            return Data("event: \(NativeWire.string(e["type"]) ?? "")\ndata: \(json)\n\n".utf8)
        }
    }

    @Test func aStreamedReplyWithReasoningTextAndACall() async throws {
        let chunks = try Self.sse([
            ["type": "response.created", "response": ["id": "resp_1", "model": "gpt-6.1-sol"]],
            ["type": "response.reasoning_summary_text.delta", "delta": "Looking at a."],
            ["type": "response.output_item.done", "output_index": 0,
             "item": ["type": "reasoning", "id": "rs_1", "summary": [["type": "summary_text", "text": "Looking at a."]], "encrypted_content": "ENC"]],
            ["type": "response.output_text.delta", "delta": "Reading it."],
            ["type": "response.output_item.done", "output_index": 1,
             "item": ["type": "message", "id": "msg_1", "role": "assistant", "content": [["type": "output_text", "text": "Reading it."]]]],
            ["type": "response.output_item.added", "output_index": 2,
             "item": ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "read_file", "arguments": ""]],
            ["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": #"{"path""#],
            ["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": #":"a"}"#],
            ["type": "response.output_item.done", "output_index": 2,
             "item": ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "read_file", "arguments": #"{"path":"a"}"#,
                      "namespace": "functions"]],
            ["type": "response.completed", "response": ["id": "resp_1", "usage": [
                "input_tokens": 1000, "input_tokens_details": ["cached_tokens": 600, "cache_write_tokens": 300],
                "output_tokens": 50, "output_tokens_details": ["reasoning_tokens": 20]]]],
        ])
        var (client, _) = MockServer.client(.init(chunks: chunks), api: .responses)
        client.chatGPTPlan = true
        client.bearer = { "AT" }
        let reply = await TurnRunner.run(client: client, request: ChatRequest(model: "gpt-6.1-sol", messages: [.user("Read a.")], maxTokens: 100),
                                         limits: TurnLimits()) { _ in }
        #expect(reply.content == "Reading it." && reply.reasoning == "Looking at a.")
        #expect(reply.toolCalls == [ToolCall(id: "call_1", name: "read_file", arguments: #"{"path":"a"}"#)])
        let u = try #require(reply.meta?.usage)
        #expect(u.promptTokens == 1000 && u.cacheReadTokens == 600 && u.cacheWriteTokens == 300 && u.reasoningTokens == 20)
        #expect(reply.meta?.stopReason == .completed)
        guard case .array(let items)? = reply.native?.blocks else { Issue.record("native"); return }
        #expect(items.count == 3 && reply.native?.api == .responses)
    }

    @Test func thePlansLimitStopsTheReplyWithItsAdvice() async throws {
        let failed = try Self.sse([
            ["type": "response.created", "response": ["id": "resp_2"]],
            ["type": "response.failed", "response": ["id": "resp_2", "status": "failed",
             "error": ["code": "subscription_sharing_usage_limit_exceeded", "message": "Usage limit reached."]]],
        ])
        var (client, _) = MockServer.client(.init(chunks: failed), api: .responses)
        client.bearer = { "AT" }
        let reply = await TurnRunner.run(client: client, request: ChatRequest(model: "gpt-6.1-sol", messages: [.user("hi")], maxTokens: 100),
                                         limits: TurnLimits()) { _ in }
        let error = reply.meta?.error ?? ""
        #expect(error.contains("subscription_sharing_usage_limit_exceeded") && error.contains("Settings → Usage"), "\(error)")
        // Before a stream, as an HTTP 429: not retried (it would only repeat).
        let body = Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"limit"}}"#.utf8)
        var (limited, host) = MockServer.client(.init(status: 429, chunks: [body]), api: .responses)
        limited.bearer = { "AT" }
        _ = await TurnRunner.run(client: limited, request: ChatRequest(model: "gpt-6.1-sol", messages: [.user("hi")], maxTokens: 100),
                                 limits: TurnLimits()) { _ in }
        #expect(MockServer.requestBodies(host).count == 1)
        #expect(ChatClient.isFinalPlanError(body) && !ChatClient.isFinalPlanError(Data(#"{"error":{"code":"subscription_sharing_usage_unavailable"}}"#.utf8)))
    }

    /// Decision 3: at the plan's limit the run goes on with the next pool model, and says so.
    @Test func atThePlansLimitTheRunGoesOnWithTheFallback() async throws {
        let failed = try Self.sse([["type": "response.failed", "response": ["id": "r", "status": "failed",
                                     "error": ["code": "subscription_sharing_usage_limit_exceeded", "message": "limit"]]]])
        var (plan, planHost) = MockServer.client(.init(chunks: failed), api: .responses)
        plan.chatGPTPlan = true
        plan.bearer = { "AT" }
        let (paid, paidHost) = MockServer.client(.init(turns: [SSE.content("Done on the paid model.")]))
        var config = AgentConfig(tools: ReadTools.all)
        config.planLimitFallback = FallbackModel(client: paid, model: "paid-model")
        final class Box: @unchecked Sendable { let lock = NSLock(); var statuses: [String] = []; var replies: [ChatMessage] = []; var stop: AgentStop? }
        let box = Box()
        await AgentLoop.run(client: plan, model: "gpt-6.1-sol", systemPrompt: "S", history: [.user("go")], config: config,
                            workspace: try makeProject()) { e in
            box.lock.withLock {
                switch e {
                case .status(let s): box.statuses.append(s)
                case .assistant(let m): box.replies.append(m)
                case .finished(let s): box.stop = s
                default: break
                }
            }
        }
        #expect(box.stop == .completed)
        #expect(box.replies.last?.content == "Done on the paid model.")
        #expect(box.statuses.contains { $0.contains("plan's limit") && $0.contains("paid-model") })
        #expect(MockServer.requestBodies(planHost).count == 1 && MockServer.requestBodies(paidHost).count == 1)
        // Without a fallback, the run stops on the plan's notice.
        var (plan2, _) = MockServer.client(.init(chunks: failed), api: .responses)
        plan2.bearer = { "AT" }
        let box2 = Box()
        await AgentLoop.run(client: plan2, model: "gpt-6.1-sol", systemPrompt: "S", history: [.user("go")], config: AgentConfig(tools: ReadTools.all),
                            workspace: try makeProject()) { e in if case .finished(let s) = e { box2.lock.withLock { box2.stop = s } } }
        #expect(box2.stop != .completed)
    }

    @Test func theTokenGoesAsTheBearer() async throws {
        var (client, host) = MockServer.client(.init(chunks: try Self.sse([["type": "response.completed", "response": ["id": "r"]]])), api: .responses)
        client.bearer = { "TOKEN-1" }
        _ = await TurnRunner.run(client: client, request: ChatRequest(model: "gpt-6-luna", messages: [.user("hi")], maxTokens: 10),
                                 limits: TurnLimits()) { _ in }
        #expect(MockServer.lastHeaders(host)?["Authorization"] == "Bearer TOKEN-1")
        #expect(MockServer.lastHeaders(host)?["originator"] == "kurtkode")
        // Found live: without the session-id header the plan's route read its cache on 1 request in 6; with it, 96%.
        var keyed = ChatRequest(model: "gpt-6-luna", messages: [.user("hi")], maxTokens: 10)
        keyed.cacheKey = "session-1"
        let state = TurnState()
        state.received("STATE-1")
        state.received("STATE-2")                      // a turn keeps the first token it was given
        keyed.turnState = state
        _ = await TurnRunner.run(client: client, request: keyed, limits: TurnLimits()) { _ in }
        #expect(MockServer.lastHeaders(host)?["session-id"] == "session-1")
        #expect(MockServer.lastHeaders(host)?["x-codex-turn-state"] == "STATE-1")
        #expect(MockServer.lastURL(host)?.path == "/v1/responses")
    }

    @Test func thePlansModelsAreListedFromItsCatalog() async throws {
        let list = Data(#"{"models":[{"slug":"gpt-6.1-sol","display_name":"GPT-6.1 Sol","visibility":"list"},{"slug":"internal","visibility":"hide"}]}"#.utf8)
        var (client, _) = MockServer.client(.init(chunks: [list]), api: .responses)
        client.bearer = { "AT" }
        let models = try await client.models()
        #expect(models.map(\.id) == ["gpt-6.1-sol"] && models.first?.displayName == "GPT-6.1 Sol")
    }

    @Test func aChatGPTPlanEndpointIsSavedSoOlderBuildsStillReadTheList() throws {
        let e = Endpoint(name: "ChatGPT", kind: .chatgpt, baseURL: ChatGPTPlan.baseURL)
        let data = try JSONEncoder().encode(e)
        #expect(String(decoding: data, as: UTF8.self).contains(#""kind":"openai""#))
        #expect(try JSONDecoder().decode(Endpoint.self, from: data).kind == .chatgpt)
        let client = ChatClient(endpoint: e)
        #expect(client.chatGPTPlan && client.bearer != nil && client.api == .responses)
        #expect(PriceList.price(api: .responses, model: "gpt-6.1-sol")?.cacheRead == 0.10)
    }
}
