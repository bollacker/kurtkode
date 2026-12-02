import Foundation
import Testing
@testable import AgentCore

/// CACHING_PLAN.md 1.3 and 1.5: cache keys and provider stickiness, and no cache writes for one-off requests.
struct CacheRoutingTests {
    static func body(_ base: String, api: WireAPI = .openai, model: String, key: String? = nil, oneOff: Bool = false,
                     system: String = "SYSTEM") throws -> [String: JSONValue] {
        var r = ChatRequest(model: model, messages: [.system(system), .user("hi")], maxTokens: 100)
        r.cacheKey = key
        r.oneOff = oneOff
        let data = try ChatClient(baseURL: URL(string: base)!, api: api).encode(r)
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        return o
    }

    @Test func theCacheKeyGoesWhereEachServerTakesIt() throws {
        // OpenAI's models send a key taken from the prompt instead of the session's (`CrossRunCacheTests`).
        let openAI = try Self.body("https://api.openai.com/v1", model: "gpt-6.1-sol", key: "s1")
        #expect(CrossRunCacheTests.isPromptKey(openAI["prompt_cache_key"]) && openAI["session_id"] == nil)
        let router = try Self.body("https://openrouter.ai/api/v1", model: "deepseek/deepseek-v4-flash", key: "s1")
        #expect(router["session_id"] == "s1" && router["prompt_cache_key"] == nil)
        // Other servers (LM Studio, a LAN server) get neither, nor does a request without a key.
        let local = try Self.body("http://127.0.0.1:1234/v1", model: "qwen3", key: "s1")
        #expect(local["prompt_cache_key"] == nil && local["session_id"] == nil)
        #expect(try Self.body("https://api.openai.com/v1", model: "gpt-6.1-sol")["prompt_cache_key"] == nil)
    }

    @Test func gptModelsFromFiveSixBillCacheWrites() {
        #expect(WireFormat.billsCacheWrites("gpt-5.6-sol") && WireFormat.billsCacheWrites("gpt-6.1-terra"))
        #expect(WireFormat.billsCacheWrites("gpt-6-luna") && WireFormat.billsCacheWrites("openai/gpt-6.1-sol"))
        #expect(!WireFormat.billsCacheWrites("gpt-5.5") && !WireFormat.billsCacheWrites("gpt-5") && !WireFormat.billsCacheWrites("gpt-4.1"))
        #expect(!WireFormat.billsCacheWrites("o3") && !WireFormat.billsCacheWrites("anthropic/claude-haiku-4.5"))
    }

    @Test func aOneOffRequestWritesNoCache() throws {
        let explicit: JSONValue = ["mode": "explicit"]
        #expect(try Self.body("https://api.openai.com/v1", model: "gpt-6.1-sol", oneOff: true)["prompt_cache_options"] == explicit)
        #expect(try Self.body("https://openrouter.ai/api/v1", model: "openai/gpt-6.1-sol", oneOff: true)["prompt_cache_options"] == explicit)
        // Free writes before GPT-5.6: nothing to turn off. And an ordinary request leaves caching on.
        #expect(try Self.body("https://api.openai.com/v1", model: "gpt-5.5", oneOff: true)["prompt_cache_options"] == nil)
        #expect(try Self.body("https://api.openai.com/v1", model: "gpt-6.1-sol")["prompt_cache_options"] == nil)

        // Claude through OpenRouter: no breakpoints.
        let routed = try Self.body("https://openrouter.ai/api/v1", model: "anthropic/claude-haiku-4.5", oneOff: true)
        #expect(!String(describing: routed["messages"]).contains("cache_control"))

        // Claude: no automatic breakpoint; a short system prompt goes as plain text, a long fixed one stays cached.
        let claude = try Self.body("https://api.anthropic.com/v1", api: .anthropic, model: "claude-haiku-5-5", oneOff: true)
        #expect(claude["cache_control"] == nil && claude["system"] == "SYSTEM")
        let long = String(repeating: "Grade the run by its evidence. ", count: 300)
        let grader = try Self.body("https://api.anthropic.com/v1", api: .anthropic, model: "claude-haiku-5-5", oneOff: true, system: long)
        #expect(grader["cache_control"] == nil)
        #expect(String(describing: grader["system"]).contains("ephemeral"))
        let ordinary = try Self.body("https://api.anthropic.com/v1", api: .anthropic, model: "claude-haiku-5-5")
        #expect(ordinary["cache_control"] == ["type": "ephemeral"])
    }
}

/// CACHING_PLAN.md 4.1: OpenAI's models keep the system text and tools the same across runs, with the changing facts
/// in the first user message and a cache key taken from the rest.
struct CrossRunCacheTests {
    static let stable = "You are kurtkode.\n\n- Rules."
    static func system(_ folder: String) -> String {
        stable + "\n\n" + SystemPromptBuilder.volatileHeading + "\n- Project root: \(folder)\n- Date: Saturday"
    }

    static func request(_ folder: String, model: String = "gpt-6.1-sol", tools: [ToolDefinition] = [], key: String? = "session-1") -> ChatRequest {
        var r = ChatRequest(model: model, messages: [.system(system(folder)), .user("How many lines?"), ChatMessage(role: .assistant, content: "37"), .user("Thanks")],
                            tools: tools, maxTokens: 100)
        r.cacheKey = key
        return r
    }

    static func isPromptKey(_ v: JSONValue?) -> Bool {
        if case .string(let k)? = v { return k.hasPrefix("kk-") }
        return false
    }

    static func sent(_ base: String, api: WireAPI = .openai, plan: Bool = false, _ r: ChatRequest) throws -> [String: JSONValue] {
        var client = ChatClient(baseURL: URL(string: base)!, api: api)
        client.chatGPTPlan = plan
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: client.encode(r)) else { return [:] }
        return o
    }

    @Test func theFactsMoveToTheFirstUserMessage() {
        let moved = SystemPromptBuilder.movingVolatileToFirstUser(Self.request("/a").messages)
        #expect(moved[0].content == Self.stable)
        #expect(moved[1].content.hasPrefix(SystemPromptBuilder.volatileHeading + "\n- Project root: /a"))
        #expect(moved[1].content.hasSuffix("\n\nHow many lines?"))
        #expect(moved[3].content == "Thanks")
        // Without a changing section, nothing moves.
        let plain: [ChatMessage] = [.system("Only rules."), .user("hi")]
        #expect(SystemPromptBuilder.movingVolatileToFirstUser(plain).map(\.content) == ["Only rules.", "hi"])
    }

    @Test func runsInOtherFoldersSendTheSameSystemTextAndKey() throws {
        for (base, model, field) in [("https://api.openai.com/v1", "gpt-6.1-sol", "prompt_cache_key"),
                                     ("https://openrouter.ai/api/v1", "openai/gpt-6-luna", "session_id")] {
            let a = try Self.sent(base, Self.request("/a", model: model))
            let b = try Self.sent(base, Self.request("/b", model: model))
            guard case .array(let ma)? = a["messages"], case .array(let mb)? = b["messages"] else { Issue.record("no messages"); continue }
            #expect(ma[0] == mb[0])
            #expect(String(describing: ma[0]).contains("Project root") == false)
            #expect(String(describing: ma[1]).contains("/a") && String(describing: mb[1]).contains("/b"))
            #expect(a[field] == b[field] && Self.isPromptKey(a[field]))
        }
    }

    @Test func theKeyChangesWithTheModelToolsOrRules() {
        let tool = ToolDefinition(name: "read_file", description: "Reads a file.", parameters: ["type": "object"])
        let key = ChatClient.crossRunCacheKey
        func moved(_ r: ChatRequest) -> ChatRequest {
            var r = r
            r.messages = SystemPromptBuilder.movingVolatileToFirstUser(r.messages)
            return r
        }
        let base = key(moved(Self.request("/a", tools: [tool])))
        #expect(base == key(moved(Self.request("/b", tools: [tool]))))
        #expect(base != key(moved(Self.request("/a", model: "gpt-6.1-terra", tools: [tool]))))
        #expect(base != key(moved(Self.request("/a"))))
        var other = moved(Self.request("/a", tools: [tool]))
        other.messages[0].content += "\n- Another rule."
        #expect(base != key(other))
    }

    @Test func otherServersAndThePlanAreUnchanged() throws {
        // Not OpenAI's models through OpenRouter, Claude with its breakpoint, Gemini, local servers, or the ChatGPT plan.
        for (base, api, model, plan) in [("https://openrouter.ai/api/v1", WireAPI.openai, "deepseek/deepseek-v4-flash", false),
                                         ("https://openrouter.ai/api/v1", .openai, "anthropic/claude-haiku-5-5", false),
                                         ("http://127.0.0.1:1234/v1", .openai, "gpt-oss-20b", false),
                                         ("https://generativelanguage.googleapis.com/v1beta", .gemini, "gemini-3.8-flash", false),
                                         ("https://chatgpt.com/backend-api/codex", .responses, "gpt-6.1-sol", true)] {
            let o = try Self.sent(base, api: api, plan: plan, Self.request("/a", model: model))
            #expect(String(describing: o).contains("session-1") || base.hasPrefix("http://") || api == .gemini, "\(model)")
            let text = String(describing: o["messages"] ?? o["systemInstruction"] ?? o["instructions"] ?? .null)
            #expect(text.contains("Project root: /a"), "\(model): the facts stay in the system text")
        }
    }

    @Test func openAIsResponsesAPIMovesThemToo() throws {
        let a = try Self.sent("https://api.openai.com/v1", api: .responses, Self.request("/a"))
        let b = try Self.sent("https://api.openai.com/v1", api: .responses, Self.request("/b"))
        #expect(a["instructions"] == b["instructions"] && a["instructions"] == .string(Self.stable))
        #expect(a["prompt_cache_key"] == b["prompt_cache_key"] && a["prompt_cache_key"] != "session-1")
    }
}

/// CACHING_PLAN.md 1.1: an hour's cache where someone may pause, five minutes for the rest.
struct PromptCacheTTLTests {
    @Test func autoGivesAnHourToInteractiveMainRunsOnly() {
        var s = RunSettings()
        #expect(s.promptCacheTTL == .auto)
        #expect(s.cacheHour(interactive: true) == (main: true, subagents: false))
        #expect(s.cacheHour(interactive: false) == (main: false, subagents: false))
        s.promptCacheTTL = .hour
        #expect(s.cacheHour(interactive: false) == (main: true, subagents: true))
        s.promptCacheTTL = .fiveMinutes
        #expect(s.cacheHour(interactive: true) == (main: false, subagents: false))
    }

    @Test func theOldHourSwitchReadsAsAnHourForAll() throws {
        let d = try #require(UserDefaults(suiteName: "kk-ttl-\(UUID().uuidString)"))
        #expect(RunSettings(defaults: d).promptCacheTTL == .auto)
        d.set(true, forKey: RunSettings.Key.promptCacheHour)
        #expect(RunSettings(defaults: d).promptCacheTTL == .hour)
        d.set("5m", forKey: RunSettings.Key.promptCacheTTL)
        #expect(RunSettings(defaults: d).promptCacheTTL == .fiveMinutes)
    }

    @Test func aRunRecordsTheLifetimeItAskedFor() async throws {
        for hour in [true, false] {
            let (client, _) = MockServer.client(.init(turns: [SSE.content("Done.")]))
            var config = AgentConfig(tools: ReadTools.all)
            config.promptCacheHour = hour
            final class Box: @unchecked Sendable { var prints: [PromptPrint] = []; let lock = NSLock() }
            let box = Box()
            await AgentLoop.run(client: client, model: "m", systemPrompt: "S", history: [.user("go")], config: config,
                                workspace: try makeProject()) { e in
                if case .cost(let c) = e, let p = c.prompt { box.lock.withLock { box.prints.append(p) } }
            }
            #expect(box.prints.map(\.ttl) == [hour ? "1h" : nil])
        }
    }
}

/// CACHING_PLAN.md 1.4: a fan-out's siblings start once the first of their kind has begun replying. Checked by the
/// order of events, not by wall-clock bounds: under the full suite's load the cooperative pool runs late.
struct CacheWarmupTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    @Test func theFirstGoesAtOnceAndTheRestWaitForIt() async {
        let w = CacheWarmup()
        // With a minute's limit, a leader or another kind that waited would make this test take a minute.
        let clock = ContinuousClock(), t = clock.now
        await w.admit("explore|m", limit: .seconds(60))
        await w.admit("general|m", limit: .seconds(60))
        #expect(clock.now - t < .seconds(30))
        let warmed = Flag()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            warmed.set()
            await w.warmed("explore|m")
        }
        await w.admit("explore|m", limit: .seconds(60))
        #expect(warmed.isSet)                     // it waited for the first run's reply
        let u = clock.now
        await w.admit("explore|m", limit: .seconds(60))   // once warm, at once
        #expect(clock.now - u < .seconds(30))
    }

    @Test func aSiblingStopsWaitingAtTheLimit() async {
        let w = CacheWarmup()
        await w.admit("k")
        let clock = ContinuousClock(), t = clock.now
        await w.admit("k", limit: .milliseconds(300))      // nobody calls warmed: it returns at the limit
        #expect(clock.now - t >= .milliseconds(250))
    }
}

/// Found in the live check: OpenRouter reports Claude's cache writes without their lifetime and lists one write price.
struct HourCachePricingTests {
    @Test func anHourCacheRequestIsKnownByWhereItGoes() {
        var r = ChatRequest(model: "anthropic/claude-haiku-5.5", messages: [.user("hi")], maxTokens: 10)
        r.cacheForAnHour = true
        #expect(ChatClient(baseURL: URL(string: "https://openrouter.ai/api/v1")!).sendsHourCache(r))
        #expect(ChatClient(baseURL: URL(string: "https://api.anthropic.com/v1")!, api: .anthropic).sendsHourCache(r))
        var gpt = r
        gpt.model = "openai/gpt-6-luna"                       // OpenRouter drops a TTL for OpenAI models
        #expect(!ChatClient(baseURL: URL(string: "https://openrouter.ai/api/v1")!).sendsHourCache(gpt))
        r.oneOff = true
        #expect(!ChatClient(baseURL: URL(string: "https://openrouter.ai/api/v1")!).sendsHourCache(r))
    }

    @Test func openRoutersClaudeListingGetsTheHourWriteRate() throws {
        func listing(_ id: String) -> [String: JSONValue] {
            ["id": .string(id), "pricing": ["prompt": "0.0000001", "completion": "0.0000005",
                                             "input_cache_read": "0.00000001", "input_cache_write": "0.000000125"]]
        }
        let claude = try #require(RemotePrices.price(listing("anthropic/claude-haiku-5.5")))
        #expect(abs(claude.standard.cacheWrite5m - 0.125) < 1e-9 && abs(claude.standard.cacheWrite1h - 0.2) < 1e-9)
        let gpt = try #require(RemotePrices.price(listing("openai/gpt-6-luna")))
        #expect(abs(gpt.standard.cacheWrite1h - 0.125) < 1e-9)
    }
}
