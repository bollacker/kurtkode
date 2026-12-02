import Foundation
import Testing
@testable import AgentCore

/// U14's gate: a handoff in place of compaction, as an eval switch (`ContextBudget.style`).

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentEvent] = []
    func add(_ e: AgentEvent) { lock.withLock { items.append(e) } }
    var all: [AgentEvent] { lock.withLock { items } }
    var results: [ChatMessage] { all.compactMap { if case .toolFinished(let m) = $0 { m } else { nil } } }
    var compactions: [Compaction] { all.compactMap { if case .compacted(let c) = $0 { c } else { nil } } }
    var stop: AgentStop? { all.compactMap { if case .finished(let s) = $0 { s } else { nil } }.last }

    func session(after history: [ChatMessage]) -> Session {
        var messages = history
        for e in all {
            switch e {
            case .assistant(let m), .toolFinished(let m), .injected(let m): messages.append(m)
            default: break
            }
        }
        return Session(header: SessionHeader(endpointID: UUID(), model: "m", workspace: "/tmp"), messages: messages, model: "m",
                       compactions: compactions)
    }
}

private func requestMessages(_ body: Data) throws -> [(role: String, content: String)] {
    guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: body), case .array(let ms)? = o["messages"] else { return [] }
    return ms.compactMap { m in
        guard case .object(let d) = m, case .string(let role)? = d["role"] else { return nil }
        if case .string(let c)? = d["content"] { return (role, c) }
        return (role, "")
    }
}

private func bigProject() throws -> Workspace {
    let ws = try makeProject()
    for i in 1...4 {
        let big = (1...400).map { "let value\($0) = compute(\($0)) // file \(i), some explanatory text to take up room" }.joined(separator: "\n")
        try Data(big.utf8).write(to: ws.root.appending(path: "Big\(i).swift"))
    }
    return ws
}

private func readBig(_ i: Int) -> [Data] { SSE.toolCall("r\(i)", "read_file", #"{"path":"Big\#(i).swift"}"#) }

@Suite struct U14HandoffTests {
    @Test func theFilesSectionIsReadInItsUsualSpellings() {
        let text = """
        ## Handoff
        ### Goal
        - not a file
        ### Files
        - `src/main.swift` — where greet is
        - docs/guide.md: the guide
        * src/util/helpers.swift (helpers)
        - src/main.swift
        ### Next step
        - also not a file
        """
        #expect(Compactor.handoffFiles(text) == ["src/main.swift", "docs/guide.md", "src/util/helpers.swift"])
    }

    @Test func theContinuationCarriesOnlyProjectFilesInItsRoom() throws {
        let ws = try makeProject()
        let text = "## Handoff\n### Files\n- README.md\n- ../outside.txt\n- /etc/hosts\n- escape/etc/hosts\n- missing.swift\n- src/main.swift\n"
        let all = Compactor.handoffContinuation(text, root: ws.root, maxBytes: 100_000)
        #expect(all.hasPrefix(Compactor.handoffLead))
        #expect(all.contains("--- README.md ---\n# Demo") && all.contains("--- src/main.swift ---"))
        #expect(!all.contains("hosts") && !all.contains("outside") && !all.contains("missing"))
        let cut = Compactor.handoffContinuation("### Files\n- src/main.swift\n- README.md\n", root: ws.root, maxBytes: 300)
        #expect(cut.contains("--- src/main.swift ---") && cut.contains("[… cut here") && !cut.contains("README"))
        #expect(Compactor.handoffContinuation(text, root: nil, maxBytes: 1000) == Compactor.handoffLead)
        #expect(AgentLoop.isContinuation(.user(all)) && AgentLoop.isContinuation(.user(Compactor.continuationText)))
    }

    @Test func atTheThresholdAHandoffKeepsNothingButTheFilesItNames() async throws {
        let ws = try bigProject()
        let user = ChatMessage.user("Describe the Big files.")
        let handoff = """
        ## Handoff
        ### Goal
        "Describe the Big files."
        ### Facts
        Big1 to Big4 each define 400 values with compute().
        ### Files
        - Big4.swift
        ### Next step
        Answer the user.
        """
        let (client, host) = MockServer.client(.init(turns: [
            readBig(1), readBig(2), readBig(3), readBig(4),
            SSE.content(handoff),
            SSE.content("They each define 400 values."),
        ]))
        let events = Events()
        let config = AgentConfig(tools: AllTools.all, context: ContextBudget(limit: 34_000, style: .handoff))
        await AgentLoop.run(client: client, model: "m", systemPrompt: "BASE PROMPT", history: [user], config: config,
                            workspace: ws) { events.add($0) }
        #expect(events.stop == .completed)
        let c = try #require(events.compactions.first)
        #expect(c.lastSummarizedID == events.results[3].id)                 // everything handed off
        let bodies = MockServer.requestBodies(host)
        #expect(bodies.count == 6)
        // The handoff request asks for a handoff, on the same prefix as the run's requests.
        #expect(try requestMessages(bodies[4]).last?.content.contains("## Handoff") == true)
        let after = try requestMessages(bodies[5])
        #expect(after.map(\.role) == ["system", "user"])
        #expect(after[0].content.hasPrefix("BASE PROMPT") && after[0].content.contains("Big1 to Big4 each define 400 values"))
        #expect(after[1].content.hasPrefix(Compactor.handoffLead) && after[1].content.contains("--- Big4.swift ---\nlet value1 = compute(1)"))
        #expect(!after[1].content.contains("Big1.swift ---"))
        // A reload rebuilds the same prompt from the session.
        let rebuilt = AgentLoop.sendable(events.session(after: [user]).modelHistory.messages).dropLast()
        #expect(rebuilt.map { "\($0.role.rawValue): \($0.content)" } == after.dropFirst().map { "\($0.role): \($0.content)" })
    }

    @Test func theDefaultIsStillASummary() {
        #expect(ContextBudget(limit: 32_768).style == .summary)
        #expect(Compactor.summaryInstruction().contains("## Summary") && Compactor.handoffInstruction().contains("### Files"))
    }
}
