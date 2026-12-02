import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

/// U9: the Recommended list. Everything here runs in a home folder of the test's own; spec-kit's `uvx` is a stand-in
/// script that records its arguments and writes what spec-kit would.
@Suite struct U9RecommendedTests {
    let fm = FileManager.default

    func temp(_ name: String) throws -> URL {
        let url = fm.temporaryDirectory.appending(path: "kk-u9-\(name)-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func write(_ url: URL, _ text: String, executable: Bool = false) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if executable { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }

    func servers(_ home: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: MCPConfigFile.userFile(home: home))
        return try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["mcpServers"] as? [String: Any])
    }

    /// A stand-in `uvx`: records its arguments and folder, then does what `script` says.
    func fakeUVX(_ script: String) throws -> (path: String, log: URL) {
        let bin = try temp("bin")
        let log = bin.appending(path: "args.log")
        try write(bin.appending(path: "uvx"), """
            #!/bin/bash
            echo "$PWD" > "\(log.path)"
            printf '%s\\n' "$@" >> "\(log.path)"
            \(script)
            """, executable: true)
        return (bin.path + ":/usr/bin:/bin", log)
    }

    static let writesSpecKit = """
        echo "Initializing spec-kit"
        mkdir -p .specify/templates .claude/skills/speckit-specify
        printf -- '---\\nname: speckit-specify\\ndescription: Write a spec\\n---\\nSpecify.\\n' > .claude/skills/speckit-specify/SKILL.md
        """

    @Test func theListHasTheFourThePlanNames() throws {
        #expect(Recommended.all.map(\.id) == ["context7", "github", "superpowers", "spec-kit"])
        guard case .mcpServer(let c7) = try #require(Recommended.named("Context7")).kind,
              case .mcpServer(let gh) = try #require(Recommended.named("github")).kind,
              case .plugin(let source) = try #require(Recommended.named("superpowers")).kind,
              case .projectSetup(let command, let markers) = try #require(Recommended.named("spec-kit")).kind else {
            Issue.record("wrong kinds"); return
        }
        #expect(c7.url == "https://mcp.context7.com/mcp" && c7.isHTTP && c7.oauth == nil)
        #expect(gh.url == "https://api.githubcopilot.com/mcp/" && gh.isHTTP)
        #expect(source == "obra/superpowers")
        #expect(command.prefix(3) == ["uvx", "--from", "specify-cli==\(Recommended.specKitVersion)"])
        #expect(Recommended.display(command).contains("specify init --here --force --non-interactive --ignore-agent-tools --integration claude"))
        #expect(markers.contains(".claude/skills/speckit-specify/SKILL.md"))
        #expect(Recommended.all.allSatisfy { !$0.next.isEmpty && $0.homepage.hasPrefix("https://github.com/") })
    }

    @Test func addingAServerKeepsTheRestOfTheFile() throws {
        let home = try temp("home")
        let file = MCPConfigFile.userFile(home: home)
        let c7 = MCPServerConfig(type: "http", url: "https://mcp.context7.com/mcp")
        // No file yet.
        #expect(Recommended.named("context7")!.state(home: home) == .notAdded)
        #expect(try Recommended.addServer("context7", c7, home: home).hasPrefix("Added context7"))
        #expect(Recommended.named("context7")!.state(home: home) == .added("in ~/.kurtkode/mcp.json"))
        #expect(try MCPConfigFile.load(workspace: nil, home: home).map(\.name) == ["context7"])

        // Another server and a key of the user's own stay as they were.
        try write(file, #"{"$note": "mine", "mcpServers": {"files": {"command": "npx", "args": ["-y", "server-files", "${HOME}"]}}}"#)
        _ = try Recommended.addServer("context7", c7, home: home)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(root["$note"] as? String == "mine")
        let s = try servers(home)
        #expect(Set(s.keys) == ["files", "context7"])
        #expect((s["files"] as? [String: Any])?["args"] as? [String] == ["-y", "server-files", "${HOME}"])
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("https://mcp.context7.com/mcp"))

        // Again: already there. The same URL by another name: already there. Another server by that name: refused.
        #expect(try Recommended.addServer("context7", c7, home: home).contains("already"))
        #expect(try Recommended.addServer("docs", c7, home: home).contains("as context7"))
        let before = try Data(contentsOf: file)
        #expect(throws: ToolFailure.self) {
            try Recommended.addServer("files", MCPServerConfig(type: "http", url: "https://example.com/mcp"), home: home)
        }
        #expect(try Data(contentsOf: file) == before)

        // A file that isn't valid JSON isn't touched.
        try write(file, "{ \"mcpServers\": { oops")
        #expect(throws: ToolFailure.self) { try Recommended.addServer("github", MCPServerConfig(url: "https://api.githubcopilot.com/mcp/"), home: home) }
        #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self) == "{ \"mcpServers\": { oops")
        #expect(Recommended.named("github")!.state(home: home) == .notAdded)
    }

    @Test func githubTakesTheUsersSignInApp() {
        let gh = MCPServerConfig(type: "http", url: "https://api.githubcopilot.com/mcp/")
        #expect(Recommended.withSignInApp(gh, clientID: nil, callbackPort: nil) == gh)
        #expect(Recommended.withSignInApp(gh, clientID: "  ", callbackPort: nil) == gh)
        let app = Recommended.withSignInApp(gh, clientID: " Iv1.abc ", callbackPort: 47213)
        #expect(app.oauth?.clientId == "Iv1.abc" && app.oauth?.callbackPort == 47213 && app.url == gh.url)
    }

    @Test func theCommandListsAndAddsServers() async throws {
        let home = try temp("home")
        let store = PluginStore(home: home)
        let folder = try temp("proj")
        var said = ""
        #expect(await RecommendedCommands.run([], store: store, folder: folder) { said += $0 } == 0)
        #expect(said.contains("context7  (MCP server, not added)") && said.contains("spec-kit  (project setup, not added)"))

        said = ""
        #expect(await RecommendedCommands.run(["add", "context7"], store: store, folder: folder) { said += $0 } == 0)
        #expect(said.contains("Added context7") && said.contains("Next: Works without a key"))
        said = ""
        #expect(await RecommendedCommands.run(["add", "github", "--client-id", "Iv1.abc", "--callback-port", "47213"],
                                              store: store, folder: folder) { said += $0 } == 0)
        let gh = try #require(try MCPConfigFile.load(workspace: nil, home: home).first { $0.name == "github" })
        #expect(gh.config.oauth?.clientId == "Iv1.abc" && gh.config.oauth?.callbackPort == 47213)

        said = ""
        _ = await RecommendedCommands.run(["list"], store: store, folder: folder) { said += $0 }
        #expect(said.contains("context7  (MCP server, added: in ~/.kurtkode/mcp.json)") && said.contains("github  (MCP server, added"))

        #expect(await RecommendedCommands.run(["add", "superpowers", "--client-id", "x"], store: store, folder: folder) { _ in } == 2)
        #expect(await RecommendedCommands.run(["add", "github", "--callback-port", "99999"], store: store, folder: folder) { _ in } == 2)
        said = ""
        #expect(await RecommendedCommands.run(["add", "nope"], store: store, folder: folder) { said += $0 } == 1)
        #expect(said.contains("context7, github, superpowers, spec-kit"))
        #expect(SetupCommands.names.contains("recommended"))
    }

    @Test func aPluginIsAddedAndItsHookWaits() async throws {
        let home = try temp("home")
        let store = PluginStore(home: home)
        let src = try temp("superpowers")
        try write(src.appending(path: ".claude-plugin/plugin.json"), #"{"name": "superpowers", "version": "9.9.9"}"#)
        try write(src.appending(path: "skills/brainstorming/SKILL.md"), "---\nname: brainstorming\ndescription: Brainstorm\n---\nThink.\n")
        try write(src.appending(path: "hooks/hooks.json"), #"{"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "echo hi"}]}]}}"#)
        let entry = Recommended(id: "superpowers", title: "superpowers", summary: "s", homepage: "https://github.com/obra/superpowers",
                                kind: .plugin(source: src.path), next: "Approve its hook.")
        var said = ""
        #expect(await RecommendedCommands.run(["add", "superpowers"], catalog: [entry], store: store, confirm: { _ in false }) { said += $0 } == 0)
        #expect(said.contains("Added superpowers 9.9.9") && said.contains("Not approved") && said.contains("Next: Approve its hook."))
        let p = try #require(Plugins.installed(home: home).first)
        #expect(p.name == "superpowers" && p.needsApproval && !p.isApproved)
        #expect(entry.state(home: home) == .added("installed"))
        said = ""
        #expect(await RecommendedCommands.run(["add", "superpowers"], catalog: [entry], store: store) { said += $0 } == 0)
        #expect(said.contains("installed already"))
    }

    @Test func specKitRunsInTheFolderOnlyWhenConfirmed() async throws {
        let home = try temp("home")
        let store = PluginStore(home: home)
        let project = try temp("proj")
        let (path, log) = try fakeUVX(Self.writesSpecKit)
        let entry = try #require(Recommended.named("spec-kit"))
        #expect(entry.state(home: home) == .needsProject && entry.state(home: home, project: project) == .notAdded)

        var said = ""
        let streamed = Said()
        #expect(await RecommendedCommands.run(["add", "spec-kit"], store: store, folder: project, path: path, confirm: { _ in false },
                                              stream: { streamed.add($0) }) { said += $0 } == 1)
        #expect(said.contains("This runs, in \(project.path):") && said.contains("specify init --here") && said.contains("Nothing was run"))
        #expect(!fm.fileExists(atPath: log.path) && !fm.fileExists(atPath: project.appending(path: ".specify").path))

        said = ""
        #expect(await RecommendedCommands.run(["add", "spec-kit", "--yes"], store: store, folder: project, path: path,
                                              stream: { streamed.add($0) }) { said += $0 } == 0)
        let args = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(URL(fileURLWithPath: args[0]).resolvingSymlinksInPath() == project.resolvingSymlinksInPath())
        guard case .projectSetup(let command, _) = entry.kind else { Issue.record("not a setup"); return }
        #expect(Array(args.dropFirst()) == Array(command.dropFirst()))
        #expect(streamed.text.contains("Initializing spec-kit"))
        #expect(said.contains("spec-kit is set up in") && said.contains("/speckit-specify"))
        #expect(entry.state(home: home, project: project) == .added("set up in \(project.lastPathComponent)"))
        // kurtkode finds the skill it wrote.
        #expect(Skills.load(root: project, home: home).contains { $0.name == "speckit-specify" })

        said = ""
        #expect(await RecommendedCommands.run(["add", "spec-kit"], store: store, folder: project, path: path) { said += $0 } == 0)
        #expect(said.contains("already"))
    }

    @Test func specKitSaysWhatWentWrong() async throws {
        let home = try temp("home")
        let store = PluginStore(home: home)
        // No uvx on the PATH.
        var said = ""
        #expect(await RecommendedCommands.run(["add", "spec-kit", "--yes"], store: store, folder: try temp("p1"), path: "/usr/bin:/bin") { said += $0 } == 1)
        #expect(said.contains("uvx isn't on your PATH") && said.contains("docs.astral.sh/uv"))
        // It fails.
        let failing = try fakeUVX("echo 'No matching release' >&2; exit 3")
        said = ""
        #expect(await RecommendedCommands.run(["add", "spec-kit", "--yes"], store: store, folder: try temp("p2"), path: failing.path,
                                              stream: { _ in }) { said += $0 } == 1)
        #expect(said.contains("setup failed"))
        // It succeeds but writes nothing kurtkode reads.
        let empty = try fakeUVX("mkdir -p .specify")
        said = ""
        #expect(await RecommendedCommands.run(["add", "spec-kit", "--yes"], store: store, folder: try temp("p3"), path: empty.path,
                                              stream: { _ in }) { said += $0 } == 1)
        #expect(said.contains("aren't where kurtkode looks"))
    }

    /// Commands start with nothing blocked. Threads that spawn them block signals, and the mask is inherited: uv
    /// (spec-kit's installer) then never saw SIGCHLD and waited for good after its child had exited.
    /// The process's own blocked mask, as it starts (a shell resets its own, so this is perl).
    static let printMask = """
        my $m = POSIX::SigSet->new; sigprocmask(SIG_BLOCK, POSIX::SigSet->new, $m);
        print join(", ", map { $_->[0] . ($m->ismember($_->[1]) ? " blocked" : " clear") } (["SIGCHLD", SIGCHLD], ["SIGTERM", SIGTERM]));
        """

    @Test func commandsStartWithNoSignalsBlocked() async throws {
        let said = Said()
        // Spawned from a thread that blocks what kurtkode's threads may block.
        let r = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Subprocess.Result, Error>) in
            OwnThread.run {
                var blocked = sigset_t()
                sigemptyset(&blocked)
                sigaddset(&blocked, SIGCHLD)
                sigaddset(&blocked, SIGTERM)
                pthread_sigmask(SIG_BLOCK, &blocked, nil)
                do {
                    cont.resume(returning: try Subprocess().execute(["/usr/bin/perl", "-MPOSIX", "-e", Self.printMask], cwd: "/tmp",
                                                                    environment: ["PATH": "/usr/bin:/bin"], timeout: 20) {
                        said.add(String(decoding: $0, as: UTF8.self))
                    })
                } catch { cont.resume(throwing: error) }
            }
        }
        #expect(r.exitCode == 0)
        #expect(said.text.trimmingCharacters(in: .whitespacesAndNewlines) == "SIGCHLD clear, SIGTERM clear")
    }

    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func add(_ s: String) { lock.withLock { value += s } }
        var text: String { lock.withLock { value } }
    }
}
