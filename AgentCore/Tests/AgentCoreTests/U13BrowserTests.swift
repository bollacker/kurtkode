import Foundation
import Testing
@testable import AgentCore
import KurtkodeCLI

/// U13: the browser-check skill, and the sandbox rules a headless browser needs (a Unix socket of its own in the temp
/// folder; localhost when the user allows it).
@Suite struct U13BrowserTests {
    private func bash(_ command: String, in ws: Workspace, sandbox: SandboxPolicy?, timeout: Int = 60, background: Bool = false) async -> ToolOutput {
        var config = AgentConfig(tools: [BashTool()])
        config.sandbox = sandbox
        var o: [String: JSONValue] = ["command": .string(command), "timeout": .number(Double(timeout))]
        if background { o["run_in_background"] = .bool(true) }
        let args = try! JSONEncoder().encode(JSONValue.object(o))
        return await AgentLoop.execute(ToolCall(id: "t", name: "bash", arguments: String(decoding: args, as: UTF8.self)),
                                       tools: ["bash": BashTool()], config: config, workspace: ws)
    }

    static let script = Skills.builtinFolder?.appending(path: "browser-check/scripts/browse.py").path ?? ""
    static let browser = ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Applications/Chromium.app/Contents/MacOS/Chromium",
                          "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test func theProfilesNetworkRules() {
        let off = SandboxPolicy.profile(extraCount: 0, allowNetwork: false)
        #expect(off.contains(#"(deny network* (with message (param "TAG")))"#))
        // A socket of its own in the temp folder: bind only, never connect (other apps' sockets live there).
        #expect(off.contains(#"(allow network-bind (local unix-socket (subpath (param "TMPDIR"))))"#))
        #expect(!off.contains("network-outbound") && !off.contains("localhost"))
        let local = SandboxPolicy.profile(extraCount: 0, allowNetwork: false, allowLocalhost: true)
        #expect(local.contains(#"(allow network-outbound (remote ip "localhost:*"))"#))
        #expect(local.contains(#"(allow network-bind network-inbound (local ip "localhost:*"))"#))
        // With the network on, no rules at all.
        let on = SandboxPolicy.profile(extraCount: 0, allowNetwork: true, allowLocalhost: true)
        #expect(!on.contains("network"))
        #expect(SandboxPolicy().networkClause() == ", and has no network.")
        #expect(SandboxPolicy(allowLocalhost: true).networkClause("have") == ", and have no network except to this Mac (localhost).")
        #expect(SandboxPolicy(allowNetwork: true, allowLocalhost: true).networkClause() == ".")
        #expect(SandboxPolicy(allowLocalhost: true).promptText.contains("no network except to this Mac (localhost) (so no package"))
        #expect(SandboxPolicy().promptText.contains("have no network (so no package installs or downloads)"))
    }

    @Test func theSettingAndTheCommandLine() throws {
        let suite = "u13-tests-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        #expect(!RunSettings(defaults: d).sandboxLocalhost)
        #expect(RunSettings(defaults: d).sandbox(for: .fullAuto)?.allowLocalhost == false)
        d.set(true, forKey: RunSettings.Key.sandboxLocalhost)
        #expect(RunSettings(defaults: d).sandbox(for: .fullAuto)?.allowLocalhost == true)
        #expect(try CLIOptions.parse(["--sandbox-localhost", "-p", "hi"]).sandboxLocalhost)
        #expect(try !CLIOptions.parse(["-p", "hi"]).sandboxLocalhost)
    }

    @Test func theModeNoteSaysSo() {
        let t = PromptTemplates.standard(project: nil)
        func rendered(_ s: SandboxPolicy) -> String {
            t.render("mode", ["sandbox": "1", "network": s.allowNetwork ? "1" : "", "localhost": s.allowLocalhost ? "1" : "",
                              "full_auto": "1", "mode": "fullAuto"])
        }
        #expect(rendered(SandboxPolicy()).contains("and have no network (so no package installs or downloads)"))
        #expect(rendered(SandboxPolicy(allowLocalhost: true)).contains("and have no network except to this Mac (localhost) (so no package"))
    }

    @Test func theSkillShips() throws {
        let skills = Skills.load(root: nil, home: FileManager.default.temporaryDirectory.appending(path: "kk-u13-none"), builtin: Skills.builtinFolder)
        let s = try #require(skills.first { $0.name == "browser-check" })
        #expect(s.description.hasPrefix("Use when") && s.description.count <= 230)
        #expect(FileManager.default.isExecutableFile(atPath: Self.script))
        let help = Process()
        help.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        help.arguments = [Self.script, "--help"]
        let pipe = Pipe()
        help.standardOutput = pipe
        try help.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        help.waitUntilExit()
        #expect(help.terminationStatus == 0 && text.contains("--click SELECTOR") && text.contains("Exit codes"))
    }

    // MARK: In the real sandbox

    @Test(.enabled(if: SandboxPolicy.isAvailable)) func aSocketOfItsOwnButNotOthers() async throws {
        let ws = try makeProject()
        let tmp = SandboxPolicy.realPath(URL(fileURLWithPath: NSTemporaryDirectory()))
        // Someone else's socket in the temp folder (a browser's singleton, say), listening outside the sandbox.
        let theirs = tmp + "/kk-u13-\(UUID().uuidString.prefix(6)).sock"
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        listener.arguments = ["-c", "import socket,time,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); time.sleep(20)", theirs]
        try listener.run()
        defer { listener.terminate(); try? FileManager.default.removeItem(atPath: theirs) }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: theirs) { try await Task.sleep(for: .milliseconds(50)) }
        let mine = tmp + "/kk-u13-mine-\(UUID().uuidString.prefix(6)).sock"
        let py = #"import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); print("bound"); c=socket.socket(socket.AF_UNIX); "#
            + #"c.connect(sys.argv[2]); print("CONN" + "ECTED-OK")"#
        let out = await bash("python3 -c '\(py)' \(mine) \(theirs); rm -f \(mine)", in: ws, sandbox: SandboxPolicy())
        #expect(out.text.contains("bound") && !out.text.contains("CONNECTED-OK"), "\(out.text)")
        #expect(out.text.contains("Operation not permitted") || out.text.contains("PermissionError"), "\(out.text)")
    }

    @Test(.enabled(if: SandboxPolicy.isAvailable)) func localhostOnlyWhenAllowed() async throws {
        let ws = try makeProject()
        try "<title>u13</title>hi".write(to: ws.root.appending(path: "page.html"), atomically: true, encoding: .utf8)
        let port = Int.random(in: 20_000..<40_000)
        let serve = "python3 -m http.server \(port) --bind 127.0.0.1 >/dev/null 2>&1 & s=$!; sleep 1; "
            + "curl -s -m 5 -o /dev/null -w 'local %{http_code}\\n' http://localhost:\(port)/page.html; "
            + "curl -s -m 5 -o /dev/null -w 'remote %{http_code}\\n' https://example.com; kill $s"
        let blocked = await bash(serve, in: ws, sandbox: SandboxPolicy())
        #expect(!blocked.text.contains("local 200"), "\(blocked.text)")
        let allowed = await bash(serve, in: ws, sandbox: SandboxPolicy(allowLocalhost: true))
        #expect(allowed.text.contains("local 200") && allowed.text.contains("remote 000"), "\(allowed.text)")
    }

    /// A dev server started in the background that can't bind its port says why, and what the user can turn on: a
    /// traceback alone sent a local model round 25 other ways of starting a server (the live check's first run).
    @Test(.enabled(if: SandboxPolicy.isAvailable)) func aServerThatCantBindSaysWhy() async throws {
        let ws = try makeProject()
        let port = Int.random(in: 20_000..<40_000)
        let out = await bash("python3 -m http.server \(port) --bind 127.0.0.1", in: ws, sandbox: SandboxPolicy(), background: true)
        // From the system log, or, when the log has had this denial already, from the output.
        #expect(out.text.contains("It ended at once") && (out.text.contains("The sandbox blocked: network")
                 || out.text.contains("most likely the sandbox refusing it")), "\(out.text)")
        #expect(out.text.contains("Allow this Mac's network (localhost)") && out.text.contains("Don't work around the sandbox"), "\(out.text)")
        // Again at once: the system may not log the same denial twice, and the note still comes.
        let again = await bash("python3 -m http.server \(port) --bind 127.0.0.1", in: ws, sandbox: SandboxPolicy(), background: true)
        #expect(again.text.contains("Allow this Mac's network (localhost)"), "\(again.text)")
        // With localhost it runs (and is stopped).
        let ok = await bash("python3 -m http.server \(port) --bind 127.0.0.1", in: ws, sandbox: SandboxPolicy(allowLocalhost: true), background: true)
        #expect(ok.text.contains("Started in the background"), "\(ok.text)")
        let stop = Process()
        stop.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        stop.arguments = ["-f", "http.server \(port)"]
        try stop.run()
        stop.waitUntilExit()
    }

    /// The skill's script in the sandbox with a real browser: a page's flow, its console error and missing image, the
    /// screenshot kept out of git. Skipped without Chrome, Chromium or Brave.
    @Test(.enabled(if: SandboxPolicy.isAvailable && browser != nil)) func browsePyDrivesAPageInTheSandbox() async throws {
        let ws = try makeProject(git: true)
        try """
            <!doctype html><title>Todos</title><input id="new"><button id="add">Add</button><ul id="list"></ul><img src="gone.png">
            <script>
            document.getElementById("add").onclick = () => { const v = document.getElementById("new").value;
              if (!v) { console.error("empty todo"); return; }
              const li = document.createElement("li"); li.textContent = v; document.getElementById("list").appendChild(li);
              document.getElementById("new").value = ""; };
            document.getElementById("new").addEventListener("keydown", e => { if (e.key === "Enter") document.getElementById("add").click(); });
            </script>
            """.write(to: ws.root.appending(path: "app.html"), atomically: true, encoding: .utf8)
        let command = "python3 \(Self.script) app.html --type '#new' 'buy milk' --click '#add' --type '#new' 'walk dog' --press Enter "
            + "--text '#list' --eval \"document.querySelectorAll('li').length\" --shot .kurtkode/screenshots/app.png --click '#add'"
        let out = await bash(command, in: ws, sandbox: SandboxPolicy())
        #expect(out.exitCode == 1, "\(out.text)")
        #expect(out.text.contains("page: file://") && out.text.contains(#"title "Todos""#), "\(out.text)")
        #expect(out.text.contains("text (#list): buy milk\nwalk dog") && out.text.contains("eval: 2"), "\(out.text)")
        #expect(out.text.contains("request failed: GET file://") && out.text.contains("gone.png (net::ERR_FILE_NOT_FOUND)"))
        #expect(out.text.contains("console.error: empty todo") && out.text.contains("problems: 2"), "\(out.text)")
        let shot = ws.root.appending(path: ".kurtkode/screenshots/app.png")
        let png = try Data(contentsOf: shot)
        #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) && out.text.contains("(1280x800)"))
        #expect(try String(contentsOf: ws.root.appending(path: ".kurtkode/screenshots/.gitignore"), encoding: .utf8) == "*\n")
        // A step that can't work stops there, exit 1; a localhost page without localhost is denied, not hung.
        let missing = await bash("python3 \(Self.script) app.html --click '#nope' --timeout 2", in: ws, sandbox: SandboxPolicy())
        #expect(missing.exitCode == 1 && missing.text.contains("step 1 --click #nope: FAILED: nothing matched #nope"), "\(missing.text)")
        // A home folder moved for tests (as the live checks run): the browser still starts.
        let home = FileManager.default.temporaryDirectory.appending(path: "kk-u13-home-\(UUID().uuidString.prefix(6))").path
        let moved = await bash("mkdir -p \(home) && CFFIXED_USER_HOME=\(home) python3 \(Self.script) app.html --text body", in: ws,
                               sandbox: SandboxPolicy())
        #expect(moved.text.contains(#"title "Todos""#) && !moved.text.contains("didn't start"), "\(moved.text)")
        let denied = await bash("python3 \(Self.script) http://localhost:8999/", in: ws, sandbox: SandboxPolicy())
        #expect(denied.exitCode == 1 && denied.text.contains("net::ERR_ACCESS_DENIED"), "\(denied.text)")
    }
}
