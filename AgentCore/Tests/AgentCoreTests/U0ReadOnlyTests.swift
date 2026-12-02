import Foundation
import Testing
@testable import AgentCore
import KurtkodeCLI

/// U0: in Ask and Accept Edits, commands that only read run without asking, in Plan mode's sandbox and a clean shell.
@Suite struct U0ReadOnlyTests {
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    private func decide(_ command: String, mode: PermissionMode = .ask, rules: [PermissionRule] = [], on: Bool = true,
                        workspace: Workspace? = nil, repeats: Int = 0) async throws -> (AgentLoop.Authorization, ApprovalRecord?, Int) {
        let ws = try workspace ?? makeProject()
        let asked = Asked()
        var policy = PermissionPolicy(mode: mode)
        var config = AgentConfig(tools: AllTools.all, policy: policy)
        config.permissionRules = PermissionRules(rules: rules)
        config.readOnlyWithoutAsking = on
        config.approve = { _ in asked.add(); return .allow }
        let data = try JSONEncoder().encode(["command": command])
        let call = ToolCall(id: "c", name: "bash", arguments: String(decoding: data, as: UTF8.self))
        let (a, r) = await AgentLoop.authorize(call, tool: BashTool(), context: ToolContext(workspace: ws), policy: &policy,
                                               config: config, repeats: repeats) { _ in }
        return (a, r, asked.count)
    }

    private func ran(_ a: AgentLoop.Authorization) -> Bool { if case .run = a { true } else { false } }

    @Test func whatCountsAsReadOnly() {
        for c in ["git log --oneline | head -5", "ls; git status", "ls src && cat README.md", "ls 2>/dev/null",
                  "grep -rn TODO . > /dev/null", "git diff HEAD~1 -- a.swift", "cat a | wc -l",
                  // A substitution is checked as a command of its own.
                  "ls $(echo src)", "ls `pwd`"] {
            #expect(PermissionPolicy.readOnly(c), "\(c)")
        }
        for c in ["ls > files.txt", "cat a >> b", "ls $(rm -rf src)", "ls `touch x`", "cat <(rm x)", "sh -c 'ls'", "bash -c ls",
                  "git -c core.pager=sh log", "find . -exec cat {} \\;", "sed -i '' s/a/b/ f", "ls | xargs rm",
                  "xargs cat < list", "ls; touch x", "git status && git commit -m x", "eval ls"] {
            #expect(!PermissionPolicy.readOnly(c), "\(c)")
        }
    }

    @Test func askAndAcceptEditsRunReadOnlyCommandsUnasked() async throws {
        guard SandboxPolicy.isAvailable else { return }
        for mode in [PermissionMode.ask, .acceptEdits] {
            let (a, r, asked) = try await decide("git status --short && ls | head -3", mode: mode)
            #expect(ran(a) && asked == 0, "\(mode)")
            #expect(r?.decider == .mode && r?.detail == ApprovalRecord.readOnlyDetail && r?.ranReadOnly == true, "\(mode)")
        }
    }

    @Test func otherCommandsAndOtherModesAreUnchanged() async throws {
        // A command that writes is still asked about.
        var (a, r, asked) = try await decide("touch x")
        #expect(ran(a) && asked == 1 && r?.decider == .user)
        // The setting off: asked as before.
        (a, r, asked) = try await decide("git status", on: false)
        #expect(asked == 1 && r?.decider == .user)
        // Full Auto and Plan mode allow it as they did, without the U0 marker (Plan mode sets its own sandbox).
        (a, r, asked) = try await decide("git status", mode: .fullAuto)
        #expect(ran(a) && asked == 0 && r?.decider == .mode && r?.ranReadOnly == false)
        (a, r, asked) = try await decide("git status", mode: .plan)
        #expect(ran(a) && asked == 0 && r?.ranReadOnly == false)
    }

    @Test func rulesHooksAndChecksStillComeFirst() async throws {
        guard SandboxPolicy.isAvailable else { return }
        // A deny rule refuses it.
        var (a, r, asked) = try await decide("git status", rules: [PermissionRule(action: .deny, tool: "Bash", specifier: "git status", source: "t")])
        if case .result(let o) = a { #expect(o.isError && o.text.contains("denies")) } else { Issue.record("not refused") }
        #expect(asked == 0 && r?.decider == .rule && r?.allowed == false)
        // An ask rule asks.
        (a, r, asked) = try await decide("ls src", rules: [PermissionRule(action: .ask, tool: "Bash", specifier: "ls:*", source: "t")])
        #expect(asked == 1 && r?.decider == .user)
        // The user's allow rule allows it as before, in the mode's own sandbox.
        (a, r, asked) = try await decide("git status", rules: [PermissionRule(action: .allow, tool: "Bash", specifier: "git status", source: "t")])
        #expect(ran(a) && asked == 0 && r?.decider == .rule && r?.ranReadOnly == false)
        // The same call made again and again is asked about.
        (a, r, asked) = try await decide("git status", repeats: 3)
        #expect(asked == 1)
    }

    @Test func hiddenFilesAsk() async throws {
        guard SandboxPolicy.isAvailable else { return }
        // Read deny rules don't cover bash, so a read-only command is asked about.
        var ws = try makeProject()
        ws.readDenied = PermissionRules(rules: [PermissionRule(action: .deny, tool: "Read", specifier: "secrets/**", source: "t")])
        var (a, r, asked) = try await decide("cat README.md", workspace: ws)
        #expect(asked == 1 && r?.decider == .user)
        // Files withheld from a remote model: the sandbox makes them unreadable, so it runs.
        ws.readDenied = nil
        ws.withheld = WithheldFiles(patterns: WithheldFiles.defaults, host: "api.example.com")
        (a, r, asked) = try await decide("cat README.md", workspace: ws)
        #expect(ran(a) && asked == 0 && r?.ranReadOnly == true)
    }

    @Test func theyRunInPlanModesSandboxAndACleanShell() async throws {
        guard SandboxPolicy.isAvailable else { return }
        var ws = try makeProject()
        try "API_KEY=sk-live-u0\n".write(to: ws.root.appending(path: ".env"), atomically: true, encoding: .utf8)
        ws.withheld = WithheldFiles(patterns: WithheldFiles.defaults, host: "api.example.com")
        let shell = ShellState(cwd: ws.root, exported: ["KK_U0_CARRIED": "yes"])
        let context = AgentLoop.readOnlyContext(ToolContext(workspace: ws, shell: shell))
        #expect(context.cleanShell)
        #expect(context.sandbox?.readOnly.contains(ws.root.path) == true)
        let out = try await BashTool().run(ToolArguments(["command": "echo \"[${KK_U0_CARRIED:-none}]\"; cat .env; touch made.txt"]),
                                           context: context)
        #expect(out.text.hasPrefix("[none]"), "\(out.text)")
        #expect(!out.text.contains("sk-live-u0"), "\(out.text)")
        #expect(!FileManager.default.fileExists(atPath: ws.root.appending(path: "made.txt").path))
    }

    @Test func throughTheLoopInAskMode() async throws {
        guard SandboxPolicy.isAvailable else { return }
        let ws = try makeProject(git: true)
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("b1", "bash", #"{"command":"git status --short && ls"}"#),
            SSE.toolCall("b2", "bash", #"{"command":"echo \"[${KK_U0_LOOP:-none}]\""}"#),
            SSE.toolCall("b3", "bash", #"{"command":"touch made.txt"}"#),
            SSE.content("done"),
        ]))
        let asked = Asked()
        var config = AgentConfig(tools: AllTools.all, policy: PermissionPolicy(mode: .ask))
        config.shell = ShellState(cwd: ws.root, exported: ["KK_U0_LOOP": "carried"])
        config.approve = { _ in asked.add(); return .deny(feedback: "not now") }
        final class Results: @unchecked Sendable { var list: [ChatMessage] = []; let lock = NSLock() }
        let results = Results()
        await AgentLoop.run(client: client, model: "m", systemPrompt: "S", history: [.user("look")], config: config, workspace: ws) { e in
            if case .toolFinished(let m) = e { results.lock.withLock { results.list.append(m) } }
        }
        let list = results.lock.withLock { results.list }
        #expect(list.count == 3)
        #expect(list[0].toolResult?.isError == false && list[0].toolResult?.approval?.ranReadOnly == true, "\(list[0].content)")
        let echoed = PermissionPolicy.readOnly(#"echo "[${KK_U0_LOOP:-none}]""#)
        if echoed { #expect(list[1].content.contains("[none]"), "\(list[1].content)") }
        #expect(asked.count == (echoed ? 1 : 2))
        #expect(list[2].content.contains("denied"))
        #expect(!FileManager.default.fileExists(atPath: ws.root.appending(path: "made.txt").path))
    }

    @Test func theCommandLineAndSettingsCanTurnItOff() throws {
        #expect(try CLIOptions.parse(["-p", "hi"]).readOnlyWithoutAsking)
        #expect(try !CLIOptions.parse(["--no-readonly-auto", "-p", "hi"]).readOnlyWithoutAsking)
        let suite = "u0-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        #expect(RunSettings(defaults: d).readOnlyWithoutAsking)
        d.set(false, forKey: RunSettings.Key.readOnlyWithoutAsking)
        #expect(!RunSettings(defaults: d).readOnlyWithoutAsking)
    }
}
