import Foundation
import Testing
@testable import AgentCore

// USABILITY_PLAN.md U2: research runs. The searcher cap, the run's own limit (D4) and its wrap-up, the report's
// finishing (cut-short mark, U2c check), on the mock server with recorded pages.

/// A turn calling `calls` whose reply cost `dollars` (OpenRouter-style reported cost).
private func costly(_ calls: [(id: String, name: String, arguments: String)], _ dollars: Double) -> [Data] {
    let turn = SSE.toolCalls(calls)
    return turn.dropLast(2) + [SSE.line(#"{"model":"m","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5,"cost":\#(dollars)}}"#),
                               turn.last!]
}

private func searcherTask(_ id: String, _ question: String = "a sub-question") -> (id: String, name: String, arguments: String) {
    (id, "task", #"{"description":"Search","prompt":"\#(question)","agent":"searcher"}"#)
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [AgentEvent] = []
    func add(_ e: AgentEvent) { lock.withLock { list.append(e) } }
    var all: [AgentEvent] { lock.withLock { list } }
    var stop: AgentStop? { all.compactMap { if case .finished(let s) = $0 { s } else { nil } }.last }
    var started: Int { all.filter { if case .subagentStarted = $0 { true } else { false } }.count }
    var ends: [SubagentEnd] { all.compactMap { if case .subagentFinished(_, let e) = $0 { e } else { nil } } }
    var results: [ChatMessage] { all.compactMap { if case .toolFinished(let m) = $0 { m } else { nil } } }
    var injected: [ChatMessage] { all.compactMap { if case .injected(let m) = $0 { m } else { nil } } }
    var statuses: [String] { all.compactMap { if case .status(let s) = $0 { s } else { nil } } }
}

/// Recorded pages for the citation check.
private struct Pages: CitationCheck.Fetcher {
    var pages: [String: String]
    func fetch(_ url: URL) async -> CitationCheck.Page {
        pages[url.absoluteString].map { .text($0, finalURL: url) } ?? .unreachable("HTTP 404")
    }
}

private struct StubSearch: SearchBackend {
    var name = "Stub Search"
    var host = "search.invalid"
    var perSearch = 0.005
    func search(_ query: SearchQuery) async throws -> [SearchResult] {
        [SearchResult(title: "A page", url: "https://example.org/a", date: nil, snippet: "about \(query.query)")]
    }
}

@Suite struct ResearchTests {
    @Test func theCommandsArgumentsAndTheReportsPath() throws {
        #expect(ResearchRun.parse("--limit 5 why is the sky blue")! == ("why is the sky blue", 5))
        #expect(ResearchRun.parse("why is the sky blue --limit=$0.50")! == ("why is the sky blue", 0.5))
        #expect(ResearchRun.parse("how tall is Everest")! == ("how tall is Everest", nil))
        #expect(ResearchRun.parse("--limit lots of money") == nil)
        #expect(ResearchRun.parse("--limit 3") == nil)
        #expect(ResearchRun.parse("   ") == nil)

        #expect(ResearchRun.slug("What changed in Swift 6.2?") == "what-changed-in-swift-6-2")
        #expect(ResearchRun.slug("¿?") == "report")
        #expect(ResearchRun.slug(String(repeating: "word ", count: 30)).count <= 50)
        let root = try makeProject().root
        let day = try #require(ISO8601DateFormatter().date(from: "2026-11-11T12:00:00Z"))
        let first = ResearchRun.reportPath(question: "Swift 6.2", root: root, date: day)
        #expect(first == "research/2026-11-11-swift-6-2.md")
        try FileManager.default.createDirectory(at: root.appending(path: "research"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appending(path: first))
        #expect(ResearchRun.reportPath(question: "Swift 6.2", root: root, date: day) == "research/2026-11-11-swift-6-2-2.md")

        let run = ResearchRun(question: "Swift 6.2", report: first, limit: 2)
        #expect(run.prompt.hasPrefix("Research: Swift 6.2\n"))
        #expect(run.prompt.contains("`\(first)`") && run.prompt.contains("at most 4") && run.prompt.contains("$2.00"))
        #expect(!ResearchRun(question: "q", report: "r.md", limit: 0).prompt.contains("spending limit"))
    }

    @Test func itNeedsAProjectSubagentsAWritingModeAndWebSearch() {
        let root = URL(fileURLWithPath: "/tmp")
        var s = RunSettings()
        s.searchBackend = nil
        s.webSearch = false
        let none: [String: String] = [:]
        #expect(ResearchRun.unavailable(workspace: nil, settings: s, api: .openai, mode: .ask, subagents: true, environment: none)?.contains("project") == true)
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .openai, mode: .ask, subagents: false, environment: none)?.contains("subagents") == true)
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .openai, mode: .plan, subagents: true, environment: none)?.contains("plan mode") == true)
        let noSearch = ResearchRun.unavailable(workspace: root, settings: s, api: .openai, mode: .ask, subagents: true, environment: none)
        #expect(noSearch?.contains("needs web search") == true && noSearch?.contains("provider's own") == false)
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .anthropic, mode: .ask, subagents: true, environment: none)?
            .contains("provider's own") == true)
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .openai, mode: .ask, subagents: true,
                                        environment: ["BRAVE_API_KEY": "k"]) == nil)
        s.searchBackend = "brave"
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .openai, mode: .fullAuto, subagents: true, environment: none) == nil)
        s.searchBackend = nil
        s.webSearch = true
        #expect(ResearchRun.unavailable(workspace: root, settings: s, api: .anthropic, mode: .ask, subagents: true, environment: none) == nil)
    }

    @Test func theSearcherIsBuiltInWithWebToolsOnTheSessionsModel() {
        let searcher = AgentDefinition.searcher
        #expect(AgentDefinition.builtIns.map(\.name) == ["explore", "general", "searcher"])
        #expect(searcher.tools == ["web_search", "web_fetch", "read_file"])
        #expect(!SubagentRouting.routed(searcher, settings: RunSettings()))
        #expect(SubagentRouting.routed(AgentDefinition.explore, settings: RunSettings()))
        // It gets only those of the parent's tools.
        var parent = AgentConfig(tools: AllTools.all + [WebSearchTool(backend: StubSearch())])
        parent.subagents = SubagentSetup()
        #expect(AgentLoop.subagentTools(searcher, parent: parent).map(\.name).sorted() == ["read_file", "web_fetch", "web_search"])
    }

    /// Five searchers asked for in one reply: four run, the fifth is refused; other agents aren't counted.
    @Test func theSearchersAreCapped() async throws {
        let ws = try makeProject()
        let (lead, _) = MockServer.client(.init(turns: [
            SSE.toolCalls((1...5).map { searcherTask("s\($0)", "question \($0)") } + [("e1", "task", #"{"description":"Look","prompt":"Read","agent":"explore"}"#)]),
            SSE.content("Done."),
        ]))
        let (sub, subHost) = MockServer.client(.init(turns: [SSE.content("claim: x\nurl: https://example.org/a\nquote: \"y\"")]))
        var config = AgentConfig(tools: AllTools.all, approve: { _ in .allow })
        config.subagents = SubagentSetup(resolveModel: { _, _ in SubagentModel(client: sub, model: "s") })
        let research = ResearchRun(question: "q", report: "research/r.md")
        config.research = research
        let events = Events()
        await AgentLoop.run(client: lead, model: "m", systemPrompt: nil, history: [.user(research.prompt)], config: config, workspace: ws) {
            events.add($0)
        }
        #expect(events.stop == .completed)
        #expect(events.started == 5)                                    // four searchers and the explore run
        #expect(research.state.searchersStarted == 4 && research.state.searchersRefused == 1)
        #expect(MockServer.requestBodies(subHost).count == 5)
        let refused = events.results.filter { $0.content.contains("allows 4 searchers") }
        #expect(refused.count == 1)
    }

    /// At the run's own limit the searcher stops, the lead is told to write the report and may no longer search or
    /// start searchers, and the report is written within the replies it's given.
    @Test func atTheLimitTheSearchersStopAndTheLeadWritesTheReport() async throws {
        let ws = try makeProject()
        let report = "research/r.md"
        let body = "# Rain\n\nIt rained in the valley [1].\n\n## References\n[1] https://example.org/a \"it rained all day\"\n"
        let write = String(decoding: try JSONEncoder().encode(["path": report, "content": body]), as: UTF8.self)
        let (lead, leadHost) = MockServer.client(.init(turns: [
            costly([searcherTask("s1")], 0.3),
            SSE.toolCalls([searcherTask("s2"), ("w1", "web_search", #"{"query":"more rain"}"#)]),
            SSE.toolCall("w2", "write_file", write),
            SSE.content("The report is at research/r.md."),
        ]))
        // The searcher's first reply pushes the run over $1; it stops before its next request.
        let (sub, subHost) = MockServer.client(.init(turns: [
            costly([("r1", "read_file", #"{"path":"README.md"}"#)], 0.8),
            SSE.content("Should not be reached."),
        ]))
        var config = AgentConfig(tools: AllTools.all + [WebSearchTool(backend: StubSearch())], approve: { _ in .allow })
        config.policy = PermissionPolicy(mode: .fullAuto)
        config.subagents = SubagentSetup(resolveModel: { _, _ in SubagentModel(client: sub, model: "s") })
        config.costMeter = CostMeter(runLimit: 1.0, sessionLimit: nil, sessionBefore: 0)
        let research = ResearchRun(question: "Did it rain?", report: report, limit: 1.0)
        config.research = research
        let events = Events()
        await AgentLoop.run(client: lead, model: "m", systemPrompt: nil, history: [.user(research.prompt)], config: config, workspace: ws) {
            events.add($0)
        }
        #expect(events.stop == .completed)
        #expect(MockServer.requestBodies(subHost).count == 1)
        #expect(events.ends.first?.stop == "costLimit")
        #expect(research.state.limitReached)
        #expect(events.injected.contains { $0.content.contains("reached its spending limit of $1.00") && $0.contextNote == true })
        #expect(events.statuses.contains { $0.contains("The searchers have stopped") })
        let refused = events.results.filter { $0.content.contains("research run reached its spending limit") }
        #expect(refused.count == 2)                                     // the second searcher and the search
        #expect(research.state.searchersStarted == 1)
        #expect(MockServer.requestBodies(leadHost).count == 4)

        // Finishing: marked as cut short, under its title, and its citation checked against the recorded page.
        let pages = Pages(pages: ["https://example.org/a": "Weather log. It rained all day, then cleared."])
        let outcome = await research.finish(root: ws.root, stop: events.stop, judge: nil, costs: nil, limits: TurnLimits(), fetcher: pages)
        let text = try String(contentsOf: ws.root.appending(path: report), encoding: .utf8)
        #expect(text.hasPrefix("# Rain\n\n" + ResearchRun.cutShortMark + " this research run reached its $1.00 spending limit"))
        #expect(outcome.cutShort && outcome.citations?.summary == "1 citation: 1 verified")
        #expect(outcome.text.contains("research/r.md (cut short at the limit)") && outcome.exitCode == 1)
        // A second finish doesn't mark it twice.
        _ = await research.finish(root: ws.root, stop: events.stop, judge: nil, costs: nil, limits: TurnLimits(), fetcher: pages)
        let again = try String(contentsOf: ws.root.appending(path: report), encoding: .utf8)
        #expect(again.components(separatedBy: ResearchRun.cutShortMark).count == 2)
    }

    /// The wrap-up has an end: after its replies the run stops at the limit. And a session limit stops it outright.
    @Test func theWrapUpEndsAndOtherLimitsStopAtOnce() async throws {
        let read = ("r", "read_file", #"{"path":"README.md"}"#)
        let (lead, leadHost) = MockServer.client(.init(turns: [costly([read], 1.5), SSE.toolCall("r2", "read_file", #"{"path":"x"}"#)]))
        var config = AgentConfig(tools: ReadTools.all)
        config.costMeter = CostMeter(runLimit: 1.0, sessionLimit: nil, sessionBefore: 0)
        let research = ResearchRun(question: "q", report: "research/r.md", limit: 1.0)
        config.research = research
        let events = Events()
        await AgentLoop.run(client: lead, model: "m", systemPrompt: nil, history: [.user("go")], config: config, workspace: try makeProject()) {
            events.add($0)
        }
        #expect(events.stop == .costLimit)
        #expect(MockServer.requestBodies(leadHost).count == 1 + ResearchRun.wrapUpReplies)

        let (lead2, lead2Host) = MockServer.client(.init(turns: [costly([read], 1.5), SSE.content("Done.")]))
        var config2 = AgentConfig(tools: ReadTools.all)
        config2.costMeter = CostMeter(runLimit: 1.0, sessionLimit: 3.0, sessionBefore: 2.0)
        config2.research = ResearchRun(question: "q", report: "research/r.md", limit: 1.0)
        let events2 = Events()
        await AgentLoop.run(client: lead2, model: "m", systemPrompt: nil, history: [.user("go")], config: config2, workspace: try makeProject()) {
            events2.add($0)
        }
        #expect(events2.stop == .costLimit && MockServer.requestBodies(lead2Host).count == 1)
        #expect(config2.costMeter?.onlyRunLimitReached == false)
    }

    @Test func searchesCountTowardTheLimits() async throws {
        let (client, _) = MockServer.client(.init(turns: [SSE.toolCall("w", "web_search", #"{"query":"rain"}"#), SSE.content("Done.")]))
        var config = AgentConfig(tools: ReadTools.all + [WebFetchTool(), WebSearchTool(backend: StubSearch())], approve: { _ in .allow })
        config.policy = PermissionPolicy(mode: .fullAuto, rules: [.tool("web_search")])
        let meter = CostMeter(runLimit: 1.0, sessionLimit: nil, sessionBefore: 0)
        config.costMeter = meter
        await AgentLoop.run(client: client, model: "m", systemPrompt: nil, history: [.user("go")], config: config, workspace: try makeProject()) { _ in }
        // The mock's replies count at the unpriced rate; the search at its list price.
        #expect(abs(meter.run - meter.estimatedPart - 0.005) < 1e-9)
    }

    @Test func finishingAReport() async throws {
        let ws = try makeProject()
        let run = ResearchRun(question: "q", report: "research/q.md", limit: 2)
        let missing = await run.finish(root: ws.root, stop: .completed, judge: nil, costs: nil, limits: TurnLimits(), fetcher: Pages(pages: [:]))
        #expect(missing.report == nil && missing.exitCode == 2 && missing.text.contains("without a report at research/q.md"))

        try FileManager.default.createDirectory(at: ws.root.appending(path: "research"), withIntermediateDirectories: true)
        try Data("Snow fell in the hills [1].\n\n## References\n[1] https://example.org/s \"snow fell overnight\"\n".utf8)
            .write(to: ws.root.appending(path: run.report))
        let ok = await run.finish(root: ws.root, stop: .completed, judge: nil, costs: nil, limits: TurnLimits(),
                                  fetcher: Pages(pages: ["https://example.org/s": "Snow fell overnight in the hills."]))
        #expect(!ok.cutShort && ok.exitCode == 0 && ok.text == "Research report: research/q.md. Citation check: 1 citation: 1 verified.")
        // No title: the mark goes at the top.
        #expect(ResearchRun.markingCutShort("Text.", limit: 0).hasPrefix(ResearchRun.cutShortMark + " this research run reached a spending limit"))
    }

    /// A lead that would finish with a report citing nothing checkable (Qwen3-Coder copied the searchers' lists) is told
    /// once, and rewrites it.
    @Test func aReportWithNothingToCheckIsSentBackOnce() async throws {
        let ws = try makeProject()
        let report = "research/r.md"
        func write(_ body: String) throws -> String {
            String(decoding: try JSONEncoder().encode(["path": report, "content": body]), as: UTF8.self)
        }
        let lists = "# R\n\n**Claim**: It rained all day.\n**url**: https://example.org/a\n\n## References\n[1] https://example.org/a \"it rained\"\n"
        let cited = "# R\n\nIt rained all day in the valley [1].\n\n## References\n[1] https://example.org/a \"it rained\"\n"
        let (lead, host) = MockServer.client(.init(turns: [
            SSE.content("Nothing written yet."),
            SSE.toolCall("w1", "write_file", try write(lists)), SSE.content("Done."),
            SSE.toolCall("w2", "write_file", try write(cited)), SSE.content("Done again."),
        ]))
        var config = AgentConfig(tools: AllTools.all, approve: { _ in .allow })
        config.policy = PermissionPolicy(mode: .fullAuto)
        let research = ResearchRun(question: "Did it rain?", report: report)
        config.research = research
        let events = Events()
        await AgentLoop.run(client: lead, model: "m", systemPrompt: nil, history: [.user(research.prompt)], config: config, workspace: ws) {
            events.add($0)
        }
        // Told once that there's no report; after that, a report with nothing to check would end the run.
        #expect(events.injected.filter { $0.content.contains("there's no report at `research/r.md` yet") }.count == 1)
        #expect(!events.injected.contains { $0.content.contains("has no citation kurtkode can check") })
        #expect(MockServer.requestBodies(host).count == 3)
        #expect(research.reportNudge(root: ws.root)?.contains("has no citation kurtkode can check") == true)
        try Data(cited.utf8).write(to: ws.root.appending(path: report))
        #expect(research.reportNudge(root: ws.root) == nil)
    }

    @Test func theRunningTotalShowsEachTenth() {
        let state = ResearchRun.State()
        #expect(state.progressNote(spent: 0.1, limit: 2) == nil)
        #expect(state.progressNote(spent: 0.2, limit: 2) == "Research so far: $0.20 of its $2.00 limit")
        #expect(state.progressNote(spent: 0.3, limit: 2) == nil)
        #expect(state.progressNote(spent: 1.1, limit: 2) != nil)
        #expect(state.progressNote(spent: 5, limit: 0) == nil)
    }
}
