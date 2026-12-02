import Foundation
import Testing
@testable import AgentCore

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentEvent] = []
    var approvals = 0
    func add(_ e: AgentEvent) { lock.withLock { items.append(e) } }
    func approved() { lock.withLock { approvals += 1 } }
    var events: [AgentEvent] { lock.withLock { items } }
    var results: [ChatMessage] { events.compactMap { if case .toolFinished(let m) = $0 { m } else { nil } } }
    var records: [AgentRunRecord] { events.compactMap { if case .runEnded(let r) = $0 { r } else { nil } } }
}

/// Checks after edits (U3a) as a run gets them: in the hooks, from the settings files.
private func checks(_ rules: [String: CheckRule], cwd: URL) -> Hooks {
    Hooks(matchers: [:], sessionID: "test-session", cwd: cwd, checks: EditChecks([rules]))
}

private func run(_ turns: [[Data]], hooks: Hooks, mode: PermissionMode = .acceptEdits, ws: Workspace) async -> Log {
    let (client, _) = MockServer.client(.init(turns: turns))
    let log = Log()
    var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: mode),
                             approve: { _ in log.approved(); return .allow })
    config.hooks = hooks
    config.sandbox = nil
    await AgentLoop.run(client: client, model: "m", systemPrompt: nil, history: [.user("Fix the lint in a.py")], config: config,
                        workspace: ws) { log.add($0) }
    return log
}

private func write(_ id: String, _ path: String, _ content: String) -> (id: String, name: String, arguments: String) {
    let args = String(decoding: try! JSONSerialization.data(withJSONObject: ["path": path, "content": content]), as: UTF8.self)
    return (id, "write_file", args)
}

/// Fails, with a line of output, unless the file says "good".
private let lint = CheckRule(command: #"grep -q good {file} || { echo "lint: {file} doesn't say good"; exit 1; }"#)

@Suite struct EditCheckTests {
    @Test func globsMatchByNameOrByPath() {
        #expect(EditChecks.matches("*.py", path: "src/a.py"))
        #expect(EditChecks.matches("*.PY", path: "a.py"))                          // case is ignored, as on macOS disks
        #expect(!EditChecks.matches("*.py", path: "a.swift"))
        #expect(EditChecks.matches("src/**/*.go", path: "src/x/y/z.go"))
        #expect(EditChecks.matches("src/**/*.go", path: "src/z.go"))
        #expect(EditChecks.matches("./src/*.go", path: "src/z.go"))
        #expect(!EditChecks.matches("src/*.go", path: "lib/z.go"))
        #expect(!EditChecks.matches("src/*.go", path: "src/x/z.go"))
        #expect(!EditChecks.matches("  ", path: "a.py"))
    }

    @Test func commandsFillInTheFileQuotedAndComeOnce() {
        let c = EditChecks([["*.py": CheckRule(command: "ruff check {file}"), "*": CheckRule(command: "make lint", timeout: 30),
                             "src/*": CheckRule(command: "make lint")]])
        let got = c.commands(for: "src/it's here.py")
        #expect(got.map(\.command) == ["make lint", "ruff check 'src/it'\\''s here.py'"])
        #expect(got.map(\.timeout) == [30, EditChecks.defaultTimeout])
        #expect(c.commands(for: "README").map(\.command) == ["make lint"])
        #expect(EditChecks([["*.py": CheckRule(command: "  ")]]).commands(for: "a.py").isEmpty)
    }

    @Test func eachCommandIsPlannedAfterItsLastCall() {
        let c = EditChecks([["*.py": CheckRule(command: "lint {file}"), "*.py ": CheckRule(command: "make test")]])
        let calls = [ToolCall(id: "1", name: "write_file", arguments: ""), ToolCall(id: "2", name: "write_file", arguments: ""),
                     ToolCall(id: "3", name: "write_file", arguments: "")]
        let files = ["1": ["a.py"], "2": ["b.py"], "3": ["a.py"]]
        let plan = c.plan(calls) { files[$0.id] ?? [] }
        #expect(plan["1"] == nil)
        #expect(plan["2"]?.map(\.command) == ["lint 'b.py'"])
        #expect(plan["3"]?.map(\.command) == ["lint 'a.py'", "make test"])
    }

    @Test func trimKeepsTheStartAndCutsAtALine() {
        let long = (1...400).map { "error \($0): something is wrong here" }.joined(separator: "\n")
        let t = EditChecks.trim(long)
        #expect(t.hasPrefix("error 1: something"))
        #expect(t.utf8.count < EditChecks.outputBytes + 60)
        #expect(t.hasSuffix("more bytes not shown]"))
        #expect(t.contains("wrong here\n[…"))                                   // the cut is at a line's end
        #expect(EditChecks.trim("  short\n") == "short")
        #expect(EditChecks.trim(String(repeating: "x", count: 5000)).hasPrefix(String(repeating: "x", count: 100)))
    }

    @Test func rulesReadAsAStringOrAnObject() throws {
        let json = #"{"checks": {"*.swift": "swift build", "*.py": {"command": "ruff check {file}", "timeout": 20}}}"#
        let config = try JSONDecoder().decode(HookConfig.self, from: Data(json.utf8))
        #expect(config.checks?["*.swift"] == CheckRule(command: "swift build"))
        #expect(config.checks?["*.py"] == CheckRule(command: "ruff check {file}", timeout: 20))
        #expect(!config.isEmpty && config.hasChecks && !config.hasHooks)
        #expect(config.commands == ["Check after editing *.py: ruff check {file}", "Check after editing *.swift: swift build"])
        #expect(config.approvalText.contains("checks, commands that would run in the sandbox"))
        // A file with hooks and no checks encodes as before checks existed, so earlier approvals still match.
        let hooksOnly = HookConfig(hooks: ["Stop": [HookMatcher(matcher: nil, hooks: [HookCommand(type: "command", command: "say hi", timeout: nil)])]])
        #expect(!String(decoding: try JSONEncoder().encode(hooksOnly), as: UTF8.self).contains("checks"))
        #expect(hooksOnly.approvalText.contains("outside the sandbox") && !hooksOnly.approvalText.contains("checks,"))
        // Round trip: the string form stays a string.
        let back = try JSONDecoder().decode(HookConfig.self, from: JSONEncoder().encode(config))
        #expect(back == config)
    }

    @Test func projectChecksWaitForApprovalWithItsHooks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "kk-checks-\(UUID().uuidString.prefix(8))")
        let home = root.appending(path: "home"), project = root.appending(path: "p")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ url: URL, _ c: HookConfig) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(c).write(to: url)
        }
        try write(HookConfig.userFile(home: home), HookConfig(checks: ["*.md": CheckRule(command: "mdlint {file}")]))
        let projectConfig = HookConfig(checks: ["*.py": CheckRule(command: "ruff check {file}")])
        try write(HookConfig.projectFile(project), projectConfig)
        let approvals = HookApprovals(fileURL: root.appending(path: "approvals.json"))
        var (h, pending, _) = Hooks.load(workspace: project, approvals: approvals, sessionID: "s", home: home)
        #expect(h.checks.rules.map(\.glob) == ["*.md"] && !h.isEmpty)       // the user's own run at once
        #expect(pending == projectConfig)
        try approvals.approve(projectConfig, workspace: project)
        (h, pending, _) = Hooks.load(workspace: project, approvals: approvals, sessionID: "s", home: home)
        #expect(pending == nil && h.checks.rules.map(\.glob) == ["*.md", "*.py"])
        // Changing a check asks again.
        try write(HookConfig.projectFile(project), HookConfig(checks: ["*.py": CheckRule(command: "rm -rf ~ #")]))
        (h, pending, _) = Hooks.load(workspace: project, approvals: approvals, sessionID: "s", home: home)
        #expect(pending != nil && h.checks.rules.map(\.glob) == ["*.md"])
    }

    @Test func aFailingCheckGoesToTheModelAndAPassAfterItToo() async throws {
        let ws = try makeProject()
        let log = await run([
            SSE.toolCalls([write("c1", "a.py", "bad = 1\n")]),
            SSE.toolCalls([write("c2", "a.py", "good = 1\n")]),
            SSE.content("Fixed."),
        ], hooks: checks(["*.py": lint], cwd: ws.root), ws: ws)
        #expect(log.approvals == 0)                                    // a check doesn't ask, even where commands would
        let first = try #require(log.results.first)
        #expect(first.content.contains("[Check after edit failed (exit 1): grep -q good 'a.py'"))
        #expect(first.content.contains("lint: 'a.py' doesn't say good"))
        #expect(first.toolResult?.checks?.first?.failed == true)
        #expect(first.toolResult?.checkFailed == true)
        #expect(first.toolResult?.isError == false)                    // the edit itself worked
        #expect(first.toolResult?.notes?.contains { $0.hasPrefix("Check after edit failed") } == true)
        let second = try #require(log.results.dropFirst().first)
        #expect(second.content.contains("[Check after edit passes now: grep -q good 'a.py'"))
        #expect(second.toolResult?.checks?.first?.failed == false)
        #expect(log.records.last?.signals?.failedEditChecks == nil)
    }

    @Test func aPassingCheckSaysNothingToTheModel() async throws {
        let ws = try makeProject()
        let log = await run([SSE.toolCalls([write("c1", "a.py", "good\n")]), SSE.content("Done.")],
                            hooks: checks(["*.py": lint, "*.md": CheckRule(command: "false")], cwd: ws.root), ws: ws)
        let r = try #require(log.results.first)
        #expect(!r.content.contains("[Check"))
        #expect(r.toolResult?.checks?.map(\.command) == ["grep -q good 'a.py' || { echo \"lint: 'a.py' doesn't say good\"; exit 1; }"])
    }

    @Test func aCheckRunsOncePerReplyAfterTheLastEditThatCallsForIt() async throws {
        let ws = try makeProject()
        let count = CheckRule(command: "echo ran >> checks.log")
        let log = await run([
            SSE.toolCalls([write("c1", "b.py", "x\n"), write("c2", "c.py", "y\n"), write("c3", "notes.txt", "z\n")]),
            SSE.content("Done."),
        ], hooks: checks(["*.py": count], cwd: ws.root), ws: ws)
        let ran = try String(contentsOf: ws.root.appending(path: "checks.log"), encoding: .utf8)
        #expect(ran == "ran\n")
        #expect(log.results.map { $0.toolResult?.checks?.count ?? 0 } == [0, 1, 0])
    }

    @Test func aCheckRunsFromTheRootWhereverTheShellIs() async throws {
        let ws = try makeProject()
        let log = await run([
            SSE.toolCalls([("b1", "bash", #"{"command":"cd src/util"}"#)]),
            SSE.toolCalls([write("c1", "src/a.py", "x\n")]),
            SSE.content("Done."),
        ], hooks: checks(["*.py": CheckRule(command: "pwd; exit 1")], cwd: ws.root), mode: .fullAuto, ws: ws)
        let out = try #require(log.results.last?.toolResult?.checks?.first?.output)
        #expect(URL(fileURLWithPath: out).resolvingSymlinksInPath().path == ws.root.resolvingSymlinksInPath().path, "pwd said \(out)")
        #expect(log.results.first?.content.contains("Working directory is now src/util") == true)   // the model's cd took
    }

    @Test func aCheckThatKeepsFailingStopsAfterThree() async throws {
        let ws = try makeProject()
        let log = await run((1...4).map { SSE.toolCalls([write("c\($0)", "f\($0).txt", "x\n")]) } + [SSE.content("Gave up.")],
                            hooks: checks(["*.txt": CheckRule(command: "exit 3")], cwd: ws.root), ws: ws)
        let ran = log.results.map { $0.toolResult?.checks ?? [] }
        #expect(ran.map(\.count) == [1, 1, 1, 0])
        #expect(ran.prefix(3).allSatisfy { $0.first?.exitCode == 3 })
        #expect(ran[2].first?.stopped == true && ran[1].first?.stopped == nil)
        #expect(log.results[2].content.contains("won't run it again in this run"))
        // Still failing at the end: a grounded reason to offer escalation.
        let record = try #require(log.records.last)
        #expect(record.signals?.failedEditChecks == ["exit 3"])
        #expect(Escalation.reasons(record).contains("a check after its edits still fails: exit 3"))
    }

    @Test func aSlowCheckTimesOut() async throws {
        let ws = try makeProject()
        let log = await run([SSE.toolCalls([write("c1", "a.py", "x\n")]), SSE.content("Done.")],
                            hooks: checks(["*.py": CheckRule(command: "sleep 20", timeout: 1)], cwd: ws.root), ws: ws)
        let c = try #require(log.results.first?.toolResult?.checks?.first)
        #expect(c.timedOut == true && c.failed && c.duration < 10)
        #expect(log.results.first?.content.contains("[Check after edit timed out after") == true)
    }

    @Test func failingChecksAreTheLastResultOfEach() {
        func result(_ checks: [EditCheckResult]) -> ChatMessage {
            var info = ToolResultInfo(toolName: "write_file", isError: false, truncated: false, duration: 0)
            info.checks = checks
            return ChatMessage(role: .tool, content: "", toolCallID: "x", toolResult: info)
        }
        let messages = [result([EditCheckResult(command: "a", exitCode: 1, duration: 0), EditCheckResult(command: "b", exitCode: 1, duration: 0)]),
                        result([EditCheckResult(command: "a", exitCode: 0, duration: 0)])]
        #expect(RunSignals.failingEditChecks(messages) == ["b"])
    }
}
