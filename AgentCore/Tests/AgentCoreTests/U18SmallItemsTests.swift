import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

/// U18's small items: code colors in the CLI, and auto-commit per run.
@Suite struct U18SmallItemsTests {
    private func kinds(_ lang: String, _ lines: [String]) throws -> [[(CodeHighlight.Kind, String)]] {
        var h = try #require(CodeHighlight(language: lang))
        return lines.map { h.tokens($0) }
    }

    private func pieces(_ toks: [(CodeHighlight.Kind, String)], _ kind: CodeHighlight.Kind) -> [String] {
        toks.filter { $0.0 == kind }.map(\.1)
    }

    // MARK: Code colors

    @Test func keywordsStringsCommentsNumbers() throws {
        let t = try kinds("swift", [#"let count = 42 // the answer"#, #"guard let s = "say \"hi\"" else { return }"#])
        #expect(pieces(t[0], .keyword) == ["let"] && pieces(t[0], .number) == ["42"] && pieces(t[0], .comment) == ["// the answer"])
        #expect(pieces(t[1], .string) == [#""say \"hi\"""#] && pieces(t[1], .keyword) == ["guard", "let", "else", "return"])
        // Every character is kept, in order.
        #expect(t[1].map(\.1).joined() == #"guard let s = "say \"hi\"" else { return }"#)
        // A member that's spelled like a keyword isn't one; nor is a number inside a name.
        let m = try kinds("swift", ["x.default = v2"])[0]
        #expect(pieces(m, .keyword).isEmpty && pieces(m, .number).isEmpty)
    }

    @Test func whatCrossesLines() throws {
        let c = try kinds("js", ["a = 1 /* start", "still comment", "end */ b = `tmpl", "more`;"])
        #expect(pieces(c[0], .comment) == ["/* start"] && pieces(c[1], .comment) == ["still comment"])
        #expect(pieces(c[2], .comment) == ["end */"] && pieces(c[2], .string) == ["`tmpl"] && pieces(c[3], .string) == ["more`"])
        let p = try kinds("python", ["def f():", "    \"\"\"Doc", "    string.\"\"\"", "    return None  # done"])
        #expect(pieces(p[0], .keyword) == ["def"] && pieces(p[1], .string) == ["\"\"\"Doc"] && pieces(p[2], .string) == ["    string.\"\"\""])
        #expect(pieces(p[3], .keyword) == ["return", "None"] && pieces(p[3], .comment) == ["# done"])
    }

    @Test func languageQuirks() throws {
        // Rust: 'a is a lifetime, 'x' a character.
        let r = try kinds("rust", ["fn f<'a>(c: char) -> bool { c == 'x' }"])[0]
        #expect(pieces(r, .string) == ["'x'"] && pieces(r, .keyword).contains("fn"))
        // Shell: # starts a comment only at a word's start.
        let s = try kinds("bash", ["echo $# ${#a} # count"])[0]
        #expect(pieces(s, .comment) == ["# count"] && pieces(s, .keyword) == ["echo"])
        // SQL in either case; JSON's literals.
        #expect(pieces(try kinds("sql", ["SELECT id FROM t -- x"])[0], .keyword) == ["SELECT", "FROM"])
        #expect(pieces(try kinds("json", [#"{"ok": true, "n": 3}"#])[0], .keyword) == ["true"])
        #expect(CodeHighlight(language: "brainfuck") == nil && CodeHighlight(language: "") == nil)
        #expect(CodeHighlight(language: "TypeScript") != nil && CodeHighlight(language: "py title=x") != nil)
    }

    @Test func inTheMarkdownLines() {
        var on = MarkdownLines(style: TerminalStyle(on: true))
        _ = on.lines("```swift")
        let code = on.lines("let x = \"a\" // c")[0]
        #expect(code.hasPrefix("  \u{1B}[35mlet\u{1B}[0m") && code.contains("\u{1B}[32m\"a\"\u{1B}[0m") && code.contains("\u{1B}[2m// c\u{1B}[0m"))
        // The live screen passes lines through `safe`, which keeps only this program's own styles: magenta is one.
        #expect(TerminalText.safe(code) == code)
        _ = on.lines("```")
        // A language it doesn't know: cyan as before; and no colors at all without a color terminal.
        _ = on.lines("```cobol")
        #expect(on.lines("MOVE A TO B")[0] == "\u{1B}[36m  MOVE A TO B\u{1B}[0m")
        var off = MarkdownLines(style: TerminalStyle(on: false))
        _ = off.lines("```swift")
        #expect(off.lines("let x = 1")[0] == "  let x = 1")
    }

    // MARK: Auto-commit

    private func git(_ args: [String], in root: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@t"] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func repo() throws -> URL {
        let ws = try makeProject(git: true)
        _ = try git(["config", "user.name", "t"], in: ws.root)
        _ = try git(["config", "user.email", "t@t"], in: ws.root)
        _ = try git(["add", "-A"], in: ws.root)
        _ = try git(["commit", "-qm", "start"], in: ws.root)
        return ws.root
    }

    @Test func theMessage() {
        let m = AutoCommit.message(request: "Fix the parser for quoted names\nand more detail", model: "qwen3", trailer: AutoCommit.defaultTrailer,
                                   files: ["a.py", "b.py"])
        #expect(m == "Fix the parser for quoted names\n\nFiles: a.py, b.py\n\nGenerated-by: kurtkode (qwen3)")
        let long = AutoCommit.message(request: String(repeating: "x", count: 100), model: "m", trailer: "", files: ["a"])
        #expect(long.hasPrefix(String(repeating: "x", count: 71) + "…\n\nFiles: a") && !long.contains("Generated"))
    }

    @Test func onlyTheRunsFilesAreCommitted() async throws {
        let root = try repo()
        try "base\n".write(to: root.appending(path: "user.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "user.txt"], in: root)
        _ = try git(["commit", "-qm", "user file"], in: root)
        // The user's own work in progress: one file staged, one not.
        try "staged by me\n".write(to: root.appending(path: "user.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "user.txt"], in: root)
        try "scratch\n".write(to: root.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        let before = try #require(await AutoCommit.dirty(root))
        #expect(before == ["user.txt", "notes.txt"])
        // The run edits README.md and makes a new file; a command made build.log.
        try "# Demo!\n".write(to: root.appending(path: "README.md"), atomically: true, encoding: .utf8)
        try "print(1)\n".write(to: root.appending(path: "new.py"), atomically: true, encoding: .utf8)
        try "log\n".write(to: root.appending(path: "build.log"), atomically: true, encoding: .utf8)
        let note = await AutoCommit.commit(root: root, changed: ["README.md", root.path + "/new.py"], dirtyBefore: before,
                                           request: "Add an exclamation mark", model: "qwen3", trailer: AutoCommit.defaultTrailer)
        #expect(note?.hasPrefix("Committed ") == true && note?.hasSuffix("Add an exclamation mark (2 files).") == true, "\(note ?? "nil")")
        #expect(try git(["show", "--stat", "--format=%B", "HEAD"], in: root).contains("Generated-by: kurtkode (qwen3)"))
        #expect(try git(["show", "--name-only", "--format=", "HEAD"], in: root).split(separator: "\n").sorted() == ["README.md", "new.py"])
        // The user's staged change is still staged and uncommitted; their other files are untouched.
        let status = try git(["status", "--porcelain"], in: root)
        #expect(status.contains("M  user.txt") && status.contains("?? notes.txt") && status.contains("?? build.log"), "\(status)")
    }

    @Test func itStaysOutOfTheWay() async throws {
        let root = try repo()
        try "mine\n".write(to: root.appending(path: "README.md"), atomically: true, encoding: .utf8)
        let before = await AutoCommit.dirty(root)
        try "mine, then the run's\n".write(to: root.appending(path: "README.md"), atomically: true, encoding: .utf8)
        let note = await AutoCommit.commit(root: root, changed: ["README.md"], dirtyBefore: before, request: "x", model: "m", trailer: "")
        #expect(note == "Not committed: README.md had uncommitted changes of yours before the run, which a commit would take along. Commit it yourself.")
        #expect(try git(["log", "--oneline"], in: root).split(separator: "\n").count == 1)   // only the start
        // Nothing changed, or not a repository: nothing to say.
        #expect(await AutoCommit.commit(root: root, changed: [], dirtyBefore: before, request: "x", model: "m", trailer: "") == nil)
        let plain = try makeProject()
        #expect(await AutoCommit.dirty(plain.root) == nil)
        #expect(await AutoCommit.commit(root: plain.root, changed: ["README.md"], dirtyBefore: nil, request: "x", model: "m", trailer: "") == nil)
    }

    @Test func throughTheCommandLineSession() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "kk-u18-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let mock = Endpoint(name: "Mock", kind: .openai, baseURL: URL(string: "http://mock.invalid/v1")!)
        try EndpointStore(fileURL: support.appending(path: "endpoints.json")).save([mock])
        let defaults = try #require(UserDefaults(suiteName: "kk-u18-\(UUID().uuidString.prefix(8))"))
        defaults.set(mock.id.uuidString, forKey: "defaultEndpointID")
        defaults.set("test-model", forKey: "defaultModel")
        defaults.set(SkillRouting.off.rawValue, forKey: RunSettings.Key.skillRouting)
        defaults.set("Agent: {model}", forKey: RunSettings.Key.autoCommitTrailer)
        let settings = AppSettings(support: support, defaults: defaults, environment: [:])
        let root = try repo()
        let (client, _) = MockServer.client(.init(turns: [
            SSE.toolCall("c1", "write_file", #"{"path":"hello.txt","content":"hi\n"}"#),
            SSE.content("Wrote hello.txt."),
        ]))
        var options = try CLIOptions.parse(["--auto-commit", "--mode", "edits", "-p", "x"])
        options.mcp = false
        let session = try await CLISession(settings: settings, workspace: root, options: options) { _, _ in client }
        final class Notes: @unchecked Sendable { let lock = NSLock(); var list: [String] = [] }
        let notes = Notes()
        session.onEvent = { if case .status(let t) = $0 { notes.lock.withLock { notes.list.append(t) } } }
        let stop = try await session.send("Say hi in hello.txt")
        #expect(stop == .completed)
        let said = notes.lock.withLock { notes.list }
        #expect(said.contains { $0.hasPrefix("Committed ") && $0.contains("Say hi in hello.txt (1 file)") }, "\(said)")
        #expect(try git(["log", "-1", "--format=%B"], in: root).contains("Files: hello.txt\n\nAgent: test-model"))
    }
}
