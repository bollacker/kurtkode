import Foundation
import Testing
@testable import AgentCore

/// An endpoint on OpenAI's own API speaks the Responses API: Chat Completions there refuses function tools with a
/// reasoning effort on its newer models (CACHING_PLAN.md, "live checks on OpenAI's and Anthropic's own APIs").
struct OpenAIEndpointTests {
    static func endpoint(_ url: String, kind: Endpoint.Kind = .openai) -> Endpoint {
        Endpoint(name: "E", kind: kind, baseURL: URL(string: url)!)
    }

    @Test func openAIsOwnAPIGetsResponsesAndOthersKeepTheirKinds() {
        #expect(Self.endpoint("https://api.openai.com/v1").api == .responses)
        #expect(Self.endpoint("https://API.OpenAI.com/v1").api == .responses)
        #expect(Self.endpoint("https://openrouter.ai/api/v1").api == .openai)
        #expect(Self.endpoint("https://myco.openai.azure.com/openai/v1").api == .openai)
        #expect(Self.endpoint("http://127.0.0.1:1234/v1").api == .openai)
        #expect(Self.endpoint("http://127.0.0.1:1234/v1", kind: .lmstudio).api == .openai)
        #expect(Self.endpoint("https://api.anthropic.com/v1", kind: .anthropic).api == .anthropic)
        #expect(Self.endpoint("https://api.openai.com/v1", kind: .chatgpt).api == .responses)
    }

    @Test func itsClientSendsToolsWithAReasoningEffortAsResponses() throws {
        let client = ChatClient(endpoint: Self.endpoint("https://api.openai.com/v1"), apiKey: "k")
        #expect(client.api == .responses && !client.chatGPTPlan)
        var r = ChatRequest(model: "gpt-6-luna", messages: [.system("Rules."), .user("hi")],
                            tools: [ToolDefinition(name: "read_file", description: "Reads a file.", parameters: ["type": "object"])],
                            maxTokens: 1000)
        r.reasoningEffort = "medium"
        r.cacheKey = "session-1"
        guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: client.encode(r)) else {
            Issue.record("not an object"); return
        }
        #expect(o["messages"] == nil && o["input"] != nil)
        #expect(o["reasoning"] == ["summary": "auto", "effort": "medium"])
        #expect(o["max_output_tokens"] == 1000)
        // A plain function tool, not the plan's namespace, under the cross-run key (4.1).
        guard case .array(let tools)? = o["tools"], case .object(let t)? = tools.first else { Issue.record("no tools"); return }
        #expect(t["type"] == "function" && t["name"] == "read_file")
        if case .string(let k)? = o["prompt_cache_key"] { #expect(k.hasPrefix("kk-")) } else { Issue.record("no key") }
    }

    @Test func aSavedEndpointReadsBackTheSame() throws {
        let e = Self.endpoint("https://api.openai.com/v1")
        let back = try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(e))
        #expect(back.kind == .openai && back.api == .responses)
    }
}
