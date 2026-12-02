import Foundation
import Testing
@testable import AgentCore

private let home = FileManager.default.homeDirectoryForCurrentUser.path

private func args(_ command: String) -> ToolArguments { ToolArguments(["command": .string(command)]) }

@Suite struct SafeEnvTests {
    @Test func plainAssignmentsAreLookedPast() {
        for a in ["SDL_VIDEODRIVER=dummy", "CI=1", "FOO=", "LANG=C", "RUST_BACKTRACE=1", "NODE_ENV=test", "TZ=UTC"] {
            #expect(SafeEnv.isSafe(a, home: home), "\(a)")
        }
    }

    @Test func assignmentsThatChangeWhatRunsAreNot() {
        for a in ["PYTHONPATH=x", "GIT_PAGER=cat", "PAGER=less", "EDITOR=vi", "X=$(…)", "A=/tmp/x", "HOME=.", "HOME=foo",
                  "DYLD_INSERT_LIBRARIES=x", "LD_PRELOAD=x", "NODE_OPTIONS=--require=x", "CC=sh", "XDG_CONFIG_HOME=x",
                  "A=b c", "A=$B", "A=..", "GOFLAGS=-toolexec=x", "pythonpath=x"] {
            #expect(!SafeEnv.isSafe(a, home: home), "\(a)")
        }
    }

    @Test func pathMayAddTheUsualToolFoldersOnly() {
        #expect(SafeEnv.isSafe("PATH=$HOME/.local/bin:$PATH", home: home))
        #expect(SafeEnv.isSafe("PATH=/opt/homebrew/bin:${PATH}", home: home))
        #expect(SafeEnv.isSafe("PATH=$PATH:~/.cargo/bin", home: home))
        #expect(!SafeEnv.isSafe("PATH=./bin:$PATH", home: home))
        #expect(!SafeEnv.isSafe("PATH=/tmp/x:$PATH", home: home))
        #expect(!SafeEnv.isSafe("PATH=node_modules/.bin:$PATH", home: home))
        #expect(!SafeEnv.isSafe("PATH=$HOME/.local/bin", home: home))            // replaces PATH
        #expect(!SafeEnv.isSafe("PATH=$HOME/../x/bin:$PATH", home: home))
        #expect(!SafeEnv.isSafe("PATH=$OTHER:$PATH", home: home))
    }

    @Test func theReadOnlyCheckSeesThroughThem() {
        #expect(PermissionPolicy.readOnly("LANG=C grep -rn x ."))
        #expect(PermissionPolicy.readOnly(#"cd /p && export PATH="$HOME/.local/bin:$PATH" && cat a"#))
        #expect(!PermissionPolicy.readOnly("PYTHONPATH=x cat a"))
        #expect(!PermissionPolicy.readOnly("export PATH=./bin:$PATH && ls"))
        #expect(!PermissionPolicy.readOnly("GIT_PAGER=sh git log"))
        #expect(!PermissionPolicy.readOnly("export A=$(rm -rf x) && ls"))
    }

    @Test func sessionRulesSeeThroughThem() {
        let policy = PermissionPolicy(mode: .ask, rules: [.command("python3 -m pytest")])
        let bash = BashTool()
        for c in ["SDL_VIDEODRIVER=dummy python3 -m pytest tests/ -q",
                  "cd /p && SDL_VIDEODRIVER=dummy python3 -m pytest -q 2>&1 | tail -5",
                  #"cd /p && export PATH="$HOME/.local/bin:$PATH" && python3 -m pytest"#] {
            #expect(policy.isAllowedWithoutAsking(bash, args(c)), "\(c)")
        }
        for c in ["PYTHONPATH=/evil python3 -m pytest", "cd /p && export PYTHONPATH=/evil && python3 -m pytest",
                  "SDL_VIDEODRIVER=dummy python3 -m pytest > out.txt"] {
            #expect(!policy.isAllowedWithoutAsking(bash, args(c)), "\(c)")
        }
    }

    @Test func settingsRulesSeeThroughThem() {
        let rules = PermissionRules(rules: [PermissionRule(action: .allow, tool: "Bash", specifier: "python3 -m pytest:*", source: "t")])
        func allowed(_ c: String) -> Bool { rules.decision(toolName: "bash", args: args(c))?.action == .allow }
        #expect(allowed("CI=1 python3 -m pytest -q"))
        #expect(allowed("cd /p && CI=1 python3 -m pytest -q 2>&1 | tail -3"))
        #expect(!allowed("PYTHONPATH=/x python3 -m pytest"))
    }

    /// A line of several commands is offered a rule for its one real command (it used to be offered none).
    @Test func chainsAreOfferedTheirRealCommand() {
        let bash = BashTool()
        func rule(_ c: String) -> AllowRule? { PermissionPolicy.suggestedRule(bash, args(c)) }
        #expect(rule("cd /p && SDL_VIDEODRIVER=dummy python3 -m pytest tests/ -q 2>&1 | tail -20") == .command("python3 -m pytest"))
        #expect(rule(#"cd /p && export PATH="$HOME/.local/bin:$PATH" && uv run candela --help"#) == .command("uv run"))
        #expect(rule("SDL_VIDEODRIVER=dummy python3 asteroids.py") == .command("python3 asteroids.py"))
        #expect(rule("cd /p && npm run build | tail -5") == .command("npm run"))
        #expect(rule("ls && rm x") == nil)                     // two real commands
        #expect(rule("cd /p && make > out.txt") == nil)        // writes a file
        #expect(rule("PYTHONPATH=/x python3 -m pytest") == .command("PYTHONPATH=/x python3 -m pytest"))  // that line only
        // What it offers covers the line it was offered for.
        let line = "cd /p && SDL_VIDEODRIVER=dummy python3 -m pytest tests/ -q 2>&1 | tail -20"
        let policy = PermissionPolicy(mode: .ask, rules: [rule(line)!])
        #expect(policy.isAllowedWithoutAsking(bash, args(line)))
    }
}

@Suite struct TestRunnerTests {
    @Test func testLines() {
        for c in ["pytest", "cd /p && SDL_VIDEODRIVER=dummy python3 -m pytest tests/ -q 2>&1 | tail -20", "uv run pytest -q",
                  "poetry run python -m pytest", "swift test --filter X", "npm test", "npm run test", "yarn test", "cargo test",
                  "go test ./...", "make test", "bundle exec rspec", "python3 -m unittest discover",
                  #"cd /p && export PATH="$HOME/.local/bin:$PATH" && uv run pytest 2>&1 | tail -25"#, "xcodebuild test -scheme A",
                  "which python3 && python3 -m pytest tests/ -v"] {
            #expect(TestRunners.isTestLine(c), "\(c)")
        }
    }

    @Test func notTestLines() {
        for c in ["pytest > out.txt", "rm -rf x && pytest", "./pytest", "PYTHONPATH=/x pytest", "npm install", "python3 -m pip install x",
                  "pytest; curl https://x", "uv run python x.py", "swift build", "make", "cd /p", "echo pytest",
                  "pytest && open .", "sudo pytest", "npx open-cli x"] {
            #expect(!TestRunners.isTestLine(c), "\(c)")
        }
    }

    @Test func theProjectsOwnTestCommand() {
        #expect(TestRunners.isTestLine("./run-tests.sh --fast", configured: "./run-tests.sh"))
        #expect(TestRunners.isTestLine("cd /p && ./run-tests.sh 2>&1 | tail -5", configured: "./run-tests.sh"))
        #expect(!TestRunners.isTestLine("./run-tests.sh", configured: nil))
        // Even configured, a command that reaches outside the sandbox isn't run unasked.
        #expect(!TestRunners.isTestLine("open -a Calculator", configured: "open"))
    }

    @Test func outsideCommands() {
        #expect(SandboxedCommands.allowed("echo hi > a.txt && ls"))
        for c in ["open .", "osascript -e 'x'", "kill 123", "sudo ls", "nohup open x", "env A=1 killall Finder", "xargs kill", "$CMD x"] {
            #expect(!SandboxedCommands.allowed(c), "\(c)")
        }
    }
}

/// Through the loop, with a real sandbox: what runs unasked, where, and what still asks.
@Suite(.enabled(if: SandboxPolicy.isAvailable)) struct SandboxedRunTests {
    final class Box: @unchecked Sendable { let lock = NSLock(); var asked: [String] = []; var results: [ChatMessage] = [] }

    private func run(_ command: String, mode: PermissionMode = .ask, tests: Bool = true, sandboxed: Bool = false,
                     sandbox: Bool = true, testCommand: String? = nil, root: URL) async -> Box {
        var config = AgentConfig(tools: [BashTool()], policy: PermissionPolicy(mode: mode))
        config.shell = ShellState(cwd: root)
        config.testsWithoutAsking = tests
        config.sandboxedWithoutAsking = sandboxed
        config.testSuite = testCommand
        if sandbox { config.sandboxFor = { _ in SandboxPolicy() } }
        let box = Box()
        config.approve = { r in box.lock.withLock { box.asked.append(r.summary) }; return .deny(feedback: "no") }
        let json = String(decoding: try! JSONEncoder().encode(JSONValue.object(["command": .string(command)])), as: UTF8.self)
        let (client, _) = MockServer.client(.init(chunks: [], turns: [SSE.toolCall("c", "bash", json), SSE.content("done")]))
        await AgentLoop.run(client: client, model: "m", systemPrompt: "S", history: [.user("go")], config: config,
                            workspace: Workspace(root: root)) { e in
            if case .toolFinished(let m) = e { box.lock.withLock { box.results.append(m) } }
        }
        return box
    }

    private func project() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "fewer-prompts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    @Test func aTestRunsUnaskedInTheSandbox() async throws {
        let root = try project()
        // A configured test command that tries to write outside the project: it runs unasked, and the sandbox stops it.
        let outside = URL(fileURLWithPath: home).appending(path: "kurtkode-sandbox-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        let box = await run("touch \(outside.path); touch inside.txt", testCommand: "touch", root: root)
        #expect(box.asked.isEmpty)
        #expect(box.results.first?.toolResult?.approval?.detail == ApprovalRecord.sandboxedTestsDetail)
        #expect(!FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "inside.txt").path))
    }

    @Test func withoutASandboxOrTheSettingItAsks() async throws {
        let root = try project()
        #expect(await run("python3 -m pytest --version", sandbox: false, root: root).asked.count == 1)
        #expect(await run("python3 -m pytest --version", tests: false, root: root).asked.count == 1)
        #expect(await run("python3 -m pytest --version", root: root).asked.isEmpty)
    }

    @Test func theOptInRunsOtherCommandsButNotOutsideOnes() async throws {
        let root = try project()
        let box = await run("echo hi > a.txt", sandboxed: true, root: root)
        #expect(box.asked.isEmpty && box.results.first?.toolResult?.approval?.detail == ApprovalRecord.sandboxedDetail)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "a.txt").path))
        #expect(await run("echo hi > a.txt", root: root).asked.count == 1)           // off by default
        #expect(await run("open .", sandboxed: true, root: root).asked.count == 1)
        #expect(await run("rm -rf \(home)/kurtkode-not-there", sandboxed: true, root: root).asked.count == 1)   // dangerous
    }
}
