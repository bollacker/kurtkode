import Foundation

// OpenAI's Responses API (`POST /v1/responses`), stateless: every request carries the whole history in `input`, with
// `store: false`, and the reasoning items a reply returned (encrypted) go back verbatim, so the model keeps its
// reasoning between turns and the server's prompt cache sees one growing prefix. Used for the ChatGPT plan
// (`Endpoint.Kind.chatgpt`, CACHING_PLAN.md 3.1), whose route takes only this API. Shapes as Codex sends them
// (openai/codex `codex-rs/protocol/src/models.rs`, `codex-rs/tools/src/responses_api.rs`).

enum ResponsesWire {
    /// The namespace kurtkode's tools go in on the plan's route, which requires one (Codex's default name).
    static let namespace = "functions"

    /// - Parameter plan: the ChatGPT plan's route, which refuses `max_output_tokens`, `temperature` and
    ///   `prompt_cache_retention`, and takes function tools only grouped in a namespace.
    static func encodeRequest(_ r: ChatRequest, plan: Bool) throws -> Data {
        var system: [String] = []
        var rest = r.messages[...]
        while let first = rest.first, first.role == .system {
            if !first.content.isEmpty { system.append(first.content) }
            rest = rest.dropFirst()
        }
        var body: [String: JSONValue] = [
            "model": .string(r.model),
            "stream": true,
            "store": false,
            "input": .array(encodeInput(Array(rest), model: r.model, images: r.sendImages, plan: plan)),
            "include": ["reasoning.encrypted_content"],
            "parallel_tool_calls": true,
        ]
        if !system.isEmpty { body["instructions"] = .string(system.joined(separator: "\n\n")) }
        if takesReasoning(r.model) {
            var reasoning: [String: JSONValue] = ["summary": "auto"]
            if let e = r.reasoningEffort?.lowercased() { reasoning["effort"] = .string(e) }
            body["reasoning"] = .object(reasoning)
        }
        if !plan {
            body["max_output_tokens"] = .number(Double(r.maxTokens))
            if let t = r.temperature, !takesReasoning(r.model) { body["temperature"] = .number(t) }
        }
        if let k = r.cacheKey { body["prompt_cache_key"] = .string(k) }
        if r.oneOff, WireFormat.billsCacheWrites(r.model) { body["prompt_cache_options"] = ["mode": "explicit"] }
        var tools: [JSONValue] = r.tools.map { t in
            ["type": "function", "name": .string(t.name), "description": .string(t.description), "strict": false,
             "parameters": t.parameters]
        }
        if plan, !tools.isEmpty {
            tools = [["type": "namespace", "name": .string(namespace), "description": "", "tools": .array(tools)]]
        }
        if r.webSearch { tools.append(["type": "web_search"]) }
        if !tools.isEmpty {
            body["tools"] = .array(tools)
            body["tool_choice"] = "auto"
        }
        return try NativeWire.encoder().encode(JSONValue.object(body))
    }

    /// GPT-5 and later and the o-series reason (and refuse `temperature`).
    static func takesReasoning(_ model: String) -> Bool {
        let m = model.lowercased()
        if m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4") { return true }
        guard m.hasPrefix("gpt-") else { return false }
        let major = m.dropFirst(4).prefix { $0.isNumber }
        return (Int(major) ?? 0) >= 5
    }

    /// The history as input items. A reply goes back as the server returned it (reasoning included) when its model
    /// is this request's and it still matches the message; otherwise it's rebuilt from its text and calls.
    static func encodeInput(_ messages: [ChatMessage], model: String, images: Bool, plan: Bool) -> [JSONValue] {
        var out: [JSONValue] = []
        for m in messages {
            switch m.role {
            case .system:
                // Mid-conversation system text: the plan's route refuses system items; a developer message is allowed.
                out.append(message("developer", [["type": "input_text", "text": .string(m.content)]]))
            case .user:
                var parts: [JSONValue] = []
                var note = ""
                if let attached = m.images, !attached.isEmpty {
                    if images {
                        for image in attached {
                            if let (type, data) = NativeWire.imageData(image) {
                                parts.append(["type": "input_image", "image_url": .string("data:\(type);base64,\(data)"), "detail": "auto"])
                            } else {
                                parts.append(["type": "input_text", "text": .string(NativeWire.missingImage)])
                            }
                        }
                    } else {
                        note = NativeWire.imageNote(attached.count)
                    }
                }
                let words = [m.content, note].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n\n")
                if !words.isEmpty || parts.isEmpty { parts.insert(["type": "input_text", "text": .string(words)], at: 0) }
                out.append(message("user", parts))
            case .tool:
                let text = m.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(no output)" : m.content
                out.append(["type": "function_call_output", "call_id": .string(m.toolCallID ?? ""), "output": .string(text)])
            case .assistant:
                out += assistantItems(m, model: model, plan: plan)
            }
        }
        return out
    }

    static func message(_ role: String, _ content: [JSONValue]) -> JSONValue {
        ["type": "message", "role": .string(role), "content": .array(content)]
    }

    /// A reply's output items: as returned while they still match the message and its model is this request's (its
    /// reasoning can't go to another model), else rebuilt.
    static func assistantItems(_ m: ChatMessage, model: String, plan: Bool) -> [JSONValue] {
        if let n = m.native, n.api == .responses, case .array(let items) = n.blocks, matches(items, m) {
            return n.model == model ? items : items.filter { kind($0) != "reasoning" }
        }
        var out: [JSONValue] = []
        if !m.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(message("assistant", [["type": "output_text", "text": .string(m.content)]]))
        }
        for c in m.toolCalls {
            var call: [String: JSONValue] = ["type": "function_call", "call_id": .string(c.id), "name": .string(c.name),
                                             "arguments": .string(c.arguments.isEmpty ? "{}" : c.arguments)]
            if plan { call["namespace"] = .string(namespace) }
            out.append(.object(call))
        }
        return out
    }

    /// The returned items say what the message says: its text, and its calls by id, name and arguments (the loop can
    /// rename or recover a call, and then the items no longer stand for it).
    static func matches(_ items: [JSONValue], _ m: ChatMessage) -> Bool {
        var text = ""
        var calls: [[String: JSONValue]] = []
        for case .object(let i) in items {
            switch NativeWire.string(i["type"]) {
            case "message":
                if case .array(let parts)? = i["content"] {
                    for case .object(let p) in parts where NativeWire.string(p["type"]) == "output_text" { text += NativeWire.string(p["text"]) ?? "" }
                }
            case "function_call": calls.append(i)
            default: break
            }
        }
        guard text == m.content, calls.count == m.toolCalls.count else { return false }
        return zip(calls, m.toolCalls).allSatisfy { i, c in
            NativeWire.string(i["call_id"]) == c.id && NativeWire.string(i["name"]) == c.name
                && NativeWire.sameArguments(c.arguments, (try? JSONDecoder().decode(JSONValue.self, from: Data((NativeWire.string(i["arguments"]) ?? "{}").utf8))) ?? .object([:]))
        }
    }

    static func kind(_ item: JSONValue) -> String? {
        if case .object(let o) = item { return NativeWire.string(o["type"]) }
        return nil
    }

    /// The ChatGPT plan's error codes that mean "don't send this again": its limit is reached, the account or the
    /// request isn't eligible. (`subscription_sharing_usage_unavailable` and `_user_unavailable` are temporary.)
    static let finalPlanErrors = ["subscription_sharing_usage_limit_exceeded", "subscription_sharing_user_not_eligible",
                                  "subscription_sharing_unsupported_capability", "subscription_sharing_route_not_supported",
                                  "subscription_sharing_invalid_user", "chatpass_v2_scope_not_authorized",
                                  "chatpass_v2_invalid_authorization_context"]

    /// What a plan error means for the user, in words; nil for other errors.
    static func planAdvice(code: String) -> String? {
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            "Your ChatGPT plan's limit for kurtkode is reached (the plan's own, or the weekly cap you set for kurtkode): "
                + "see ChatGPT Settings → Usage (\(ChatGPTPlan.manageUsageURL.absoluteString))."
        case "subscription_sharing_user_not_eligible":
            "This ChatGPT account or workspace can't use its plan in kurtkode (Plus, Pro or Go is needed, and a "
                + "workspace's policy can forbid it)."
        case "subscription_sharing_unsupported_capability":
            "The ChatGPT plan's route doesn't take something in this request (a tool, an input, the model or its setting)."
        case "subscription_sharing_invalid_user", "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            "The ChatGPT sign-in wasn't accepted: sign in again (kurtkode endpoint login chatgpt)."
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            "ChatGPT couldn't check your plan's usage just now; try again shortly."
        default: nil
        }
    }

    /// The `code: message` of a Responses error object (`{"error": {...}}`, or the event itself), for `ChatError`.
    static func errorText(_ o: [String: JSONValue]) -> String {
        let e: [String: JSONValue] = { if case .object(let x)? = o["error"] { return x } else { return o } }()
        let code = NativeWire.string(e["code"]) ?? NativeWire.string(e["type"]) ?? "error"
        let message = NativeWire.string(e["message"]) ?? ""
        var s = code + (message.isEmpty ? "" : ": " + message)
        if let param = NativeWire.string(e["param"]) { s += " (\(param))" }
        if let advice = planAdvice(code: code) { s += " — " + advice }
        return s
    }
}

/// Folds the Responses stream into events, and keeps the reply's output items for sending back.
struct ResponsesStreamDecoder: StreamDecoder {
    let requestedModel: String
    var finished = false
    private var model: String?
    /// Output items as the server finished them, in order (the reply's native content).
    private var items: [Int: JSONValue] = [:]
    /// Function-call items by item id → the call's index among this reply's calls, and whether its arguments streamed.
    private var callIndex: [String: Int] = [:]
    private var streamedArguments = Set<String>()
    private var calls = 0
    private var reasoningParts = 0

    init(requestedModel: String) { self.requestedModel = requestedModel }

    mutating func decode(_ payload: Data) throws -> [StreamEvent] {
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: payload) else { return [] }
        var out: [StreamEvent] = []
        switch NativeWire.string(o["type"]) {
        case "response.created":
            if case .object(let r)? = o["response"] {
                if let id = NativeWire.string(r["id"]) { out.append(.requestID(id)) }
                if let m = NativeWire.string(r["model"]) { model = m; out.append(.model(m)) }
            }
        case "response.output_item.added":
            guard case .object(let item)? = o["item"], NativeWire.string(item["type"]) == "function_call" else { break }
            let id = NativeWire.string(item["id"]) ?? NativeWire.string(item["call_id"]) ?? "call\(calls)"
            callIndex[id] = calls
            out.append(.toolCallDelta(index: calls, id: NativeWire.string(item["call_id"]), name: NativeWire.string(item["name"]), arguments: nil))
            calls += 1
        case "response.function_call_arguments.delta":
            if let id = NativeWire.string(o["item_id"]), let i = callIndex[id], let d = NativeWire.string(o["delta"]), !d.isEmpty {
                streamedArguments.insert(id)
                out.append(.toolCallDelta(index: i, id: nil, name: nil, arguments: d))
            }
        case "response.output_text.delta":
            if let d = NativeWire.string(o["delta"]), !d.isEmpty { out.append(.content(d)) }
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let d = NativeWire.string(o["delta"]), !d.isEmpty { out.append(.reasoning(d)) }
        case "response.reasoning_summary_part.added":
            // Separate a reply's summary parts, as Claude's thinking blocks are.
            if reasoningParts > 0 { out.append(.reasoning("\n\n")) }
            reasoningParts += 1
        case "response.output_item.done":
            guard case .object(let item)? = o["item"] else { break }
            let index = NativeWire.int(o["output_index"]) ?? items.count
            items[index] = .object(item)
            if NativeWire.string(item["type"]) == "function_call" {
                let id = NativeWire.string(item["id"]) ?? NativeWire.string(item["call_id"]) ?? ""
                if callIndex[id] == nil {               // done without added: the call in one piece
                    callIndex[id] = calls
                    out.append(.toolCallDelta(index: calls, id: NativeWire.string(item["call_id"]), name: NativeWire.string(item["name"]), arguments: nil))
                    calls += 1
                }
                if !streamedArguments.contains(id), let i = callIndex[id], let args = NativeWire.string(item["arguments"]), !args.isEmpty {
                    out.append(.toolCallDelta(index: i, id: nil, name: nil, arguments: args))
                }
            }
        case "response.completed", "response.incomplete":
            guard case .object(let r)? = o["response"] else { break }
            if case .object(let u)? = r["usage"] {
                out.append(.usageRaw(.object(u)))
                out.append(.usage(Self.usage(u)))
            }
            finished = true
            if NativeWire.string(o["type"]) == "response.completed" {
                out.append(.finish(calls > 0 ? .toolCalls : .stop))
            } else {
                var reason = ""
                if case .object(let d)? = r["incomplete_details"] { reason = NativeWire.string(d["reason"]) ?? "" }
                switch reason {
                case "max_output_tokens": out.append(.finish(.length))
                case "content_filter": out.append(.declined); out.append(.finish(.other))
                case "interrupted": out.append(.finish(calls > 0 ? .toolCalls : .stop))
                default:
                    out.append(.note("The reply is incomplete (\(reason.isEmpty ? "no reason given" : reason))."))
                    out.append(.finish(.other))
                }
            }
        case "response.failed":
            var r: [String: JSONValue] = [:]
            if case .object(let x)? = o["response"] { r = x }
            throw ChatError.server(ResponsesWire.errorText(r))
        case "error":
            throw ChatError.server(ResponsesWire.errorText(o))
        default:
            break
        }
        return out
    }

    /// Responses usage: `input_tokens` counts the whole prompt, cached and written parts included.
    static func usage(_ u: [String: JSONValue]) -> Usage {
        var read = 0, write = 0, reasoning = 0
        if case .object(let d)? = u["input_tokens_details"] {
            read = NativeWire.int(d["cached_tokens"]) ?? 0
            write = NativeWire.int(d["cache_write_tokens"]) ?? 0
        }
        if case .object(let d)? = u["output_tokens_details"] { reasoning = NativeWire.int(d["reasoning_tokens"]) ?? 0 }
        return Usage(promptTokens: NativeWire.int(u["input_tokens"]) ?? 0, completionTokens: NativeWire.int(u["output_tokens"]) ?? 0,
                     reasoningTokens: reasoning, cacheReadTokens: read, cacheWriteTokens: write)
    }

    mutating func end() -> [StreamEvent] {
        let list = items.keys.sorted().compactMap { items[$0] }
        guard !list.isEmpty else { return [] }
        return [.native(NativeContent(api: .responses, model: model ?? requestedModel, blocks: .array(list)))]
    }
}
