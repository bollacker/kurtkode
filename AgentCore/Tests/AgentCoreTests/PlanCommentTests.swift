import Foundation
import Testing
@testable import AgentCore

// USABILITY_PLAN.md U12: comments on a plan's lines, sent back as one message; the approved plan written into the project.

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AgentEvent] = []
    func add(_ e: AgentEvent) { lock.withLock { events.append(e) } }
    var results: [ChatMessage] { lock.withLock { events.compactMap { if case .toolFinished(let m) = $0 { m } else { nil } } } }
}

private func planRun(_ turns: [[Data]], ws: Workspace, decisions: [PlanDecision]) async -> Log {
    let (client, _) = MockServer.client(.init(turns: turns))
    let log = Log()
    let counter = NSLock()
    nonisolated(unsafe) var n = 0
    var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: .plan), approve: { _ in .deny(feedback: nil) })
    config.outputDirectory = ws.root.appending(path: ".outputs")
    config.presentPlan = { _ in counter.withLock { defer { n += 1 }; return decisions[min(n, decisions.count - 1)] } }
    await AgentLoop.run(client: client, model: "m", systemPrompt: "S", history: [.user("rename the greeting")], config: config,
                        workspace: ws) { log.add($0) }
    return log
}

private let plan = "# Rename the greeting\n\n1. Change greet() in src/main.swift\n2. Update docs/guide.md\n3. Run swift build"

@Suite struct PlanCommentTests {
    @Test func typedLinesBecomeCommentsAndANote() {
        let (comments, note) = PlanComment.parse(["3: also change the test", "  4. skip the docs", "keep it small",
                                                  "99: no such line", "5:", ""], plan: plan)
        #expect(comments.map(\.line) == [3, 4])
        #expect(comments[0].quote == "1. Change greet() in src/main.swift" && comments[0].text == "also change the test")
        #expect(comments[1].quote == "2. Update docs/guide.md" && comments[1].text == "skip the docs")
        #expect(note == "keep it small\n99: no such line\n5:")
    }

    @Test func commentsGoBackAsOneMessage() {
        let d = PlanDecision.revise(comments: [PlanComment(line: 4, quote: "2. Update docs/guide.md", text: "skip the docs"),
                                               PlanComment(line: 3, quote: "1. Change greet() in src/main.swift", text: "and its test")],
                                    note: "keep it small")
        guard case .revise(let text) = d else { Issue.record("not a revision"); return }
        #expect(text == """
            Comments on lines of the plan:

            Line 3: "1. Change greet() in src/main.swift"
            → and its test

            Line 4: "2. Update docs/guide.md"
            → skip the docs

            Overall: keep it small
            """)
        #expect(PlanDecision.revise(comments: [], note: " just a note ") == .revise("just a note"))
    }

    @Test func anApprovedPlanIsWrittenIntoTheProject() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "kk-plan-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let date = DateComponents(calendar: .current, year: 2026, month: 11, day: 9, hour: 21, minute: 5).date!
        let path = try #require(PresentPlanTool.saveInProject(plan, root: root, date: date))
        #expect(path == ".kurtkode/plans/2026-11-09-2105-rename-the-greeting.md")
        #expect(try String(contentsOf: root.appending(path: path), encoding: .utf8) == plan + "\n")
        #expect(PresentPlanTool.saveInProject("!!!", root: root, date: date) == ".kurtkode/plans/2026-11-09-2105.md")
    }

    @Test func approvingTellsTheModelWhereTheEditableCopyIs() async throws {
        let ws = try makeProject()
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["plan": plan]), as: UTF8.self)
        let log = await planRun([SSE.toolCall("p1", "present_plan", args), SSE.content("Done.")], ws: ws,
                                decisions: [.approve(.acceptEdits)])
        let result = try #require(log.results.first?.content)
        #expect(result.contains("The approved plan is also in the project at .kurtkode/plans/"))
        #expect(result.contains("if it changes, follow the file"))
        let files = try FileManager.default.contentsOfDirectory(atPath: ws.root.appending(path: ".kurtkode/plans").path)
        #expect(files.count == 1 && files[0].hasSuffix("-rename-the-greeting.md"))
    }

    @Test func aRevisionWithCommentsReachesTheModel() async throws {
        let ws = try makeProject()
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["plan": plan]), as: UTF8.self)
        let comments = [PlanComment(line: 5, quote: "3. Run swift build", text: "run swift test too")]
        let log = await planRun([SSE.toolCall("p1", "present_plan", args), SSE.content("Revising.")], ws: ws,
                                decisions: [.revise(comments: comments, note: "")])
        let result = try #require(log.results.first?.content)
        #expect(result.hasPrefix("The user wants changes to the plan: Comments on lines of the plan:"))
        #expect(result.contains("Line 5: \"3. Run swift build\"\n→ run swift test too"))
        #expect(result.contains("You are still in plan mode"))
        #expect(!FileManager.default.fileExists(atPath: ws.root.appending(path: ".kurtkode/plans").path))   // not approved: not written
    }
}
