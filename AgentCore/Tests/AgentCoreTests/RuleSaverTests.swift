import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

private func tempDir(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "rulesaver-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct Place {
    let project: URL, home: URL, approvals: PermissionApprovals
    init() throws {
        project = try tempDir("project")
        home = try tempDir("home")
        approvals = PermissionApprovals(fileURL: home.appending(path: "approvals.json"))
    }
    var saver: RuleSaver { RuleSaver(root: project, approvals: approvals, home: home) }
    func load() -> (rules: PermissionRules, pending: (fingerprint: String, rules: [String])?, problem: String?) {
        PermissionRules.load(root: project, approvals: approvals, home: home)
    }
    func write(_ path: String, _ json: String, in root: URL? = nil) throws {
        let url = (root ?? project).appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
    func json(_ path: String, in root: URL? = nil) throws -> [String: Any] {
        let data = try Data(contentsOf: (root ?? project).appending(path: path))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private func allowed(_ rules: PermissionRules, _ tool: String, _ args: [String: JSONValue]) -> Bool {
    rules.decision(toolName: tool, args: ToolArguments(args))?.action == .allow
}

@Suite struct RuleSaverTests {
    @Test func sessionRulesAsSettingsRules() {
        #expect(RuleSaver.text(.tool("write_file")) == "Write")
        #expect(RuleSaver.text(.tool("edit_file")) == "Edit")
        #expect(RuleSaver.text(.anyWebsite) == "WebFetch")
        #expect(RuleSaver.text(.tool("web_search")) == "WebSearch")
        #expect(RuleSaver.text(.tool("mcp__notes__add")) == "mcp__notes__add")
        #expect(RuleSaver.text(.domain("sweetwater.com")) == "WebFetch(domain:sweetwater.com)")
        #expect(RuleSaver.text(.command("git  status")) == "Bash(git status:*)")
        #expect(RuleSaver.text(.command("python3 -m pytest")) == "Bash(python3 -m pytest:*)")
        // `*` would be a wildcard in the file: not saved.
        #expect(RuleSaver.text(.command("ls *.txt")) == nil)
        #expect(RuleSaver.text(.domain("*.example.com")) == nil)
    }

    /// What the saved rule allows is what the session rule allowed.
    @Test func theSavedRuleMeansTheSame() throws {
        func rules(_ r: AllowRule) throws -> PermissionRules {
            let text = try #require(RuleSaver.text(r))
            return PermissionRules(rules: [try #require(PermissionRule(text, action: .allow, source: "t"))])
        }
        let git = try rules(.command("git status"))
        #expect(allowed(git, "bash", ["command": "git status -s"]))
        #expect(allowed(git, "bash", ["command": "git status"]))
        #expect(!allowed(git, "bash", ["command": "git push"]))
        #expect(!allowed(git, "bash", ["command": "git statusx"]))
        #expect(!allowed(git, "bash", ["command": "git status; rm -rf x"]))
        let site = try rules(.domain("sweetwater.com"))
        #expect(allowed(site, "web_fetch", ["url": "https://help.sweetwater.com/a"]))
        #expect(!allowed(site, "web_fetch", ["url": "https://notsweetwater.com/a"]))
        let writes = try rules(.tool("write_file"))
        #expect(allowed(writes, "write_file", ["path": "a.txt"]))
        #expect(!allowed(writes, "bash", ["command": "ls"]))
    }

    @Test func aProjectRuleGoesInItsLocalSettingsOutOfGit() throws {
        let p = try Place()
        #expect(p.saver.scope == "this project" && p.saver.fileName == ".kurtkode/settings.local.json")
        #expect(try p.saver.save(.command("mkdir")) == "Bash(mkdir:*)")
        let perms = try #require(try p.json(".kurtkode/settings.local.json")["permissions"] as? [String: Any])
        #expect(perms["allow"] as? [String] == ["Bash(mkdir:*)"])
        let ignore = try String(contentsOf: p.project.appending(path: ".kurtkode/.gitignore"), encoding: .utf8)
        #expect(ignore == "settings.local.json\n")
        // The next session has it, without asking to approve the project's rules.
        let loaded = p.load()
        #expect(loaded.pending == nil)
        #expect(allowed(loaded.rules, "bash", ["command": "mkdir -p out"]))
    }

    @Test func savingKeepsTheRestOfTheFileAndDoesntRepeat() throws {
        let p = try Place()
        try p.write(".kurtkode/settings.local.json", #"{"hooks": {"Stop": []}, "permissions": {"allow": ["Read"], "deny": ["Bash(rm -rf:*)"]}}"#)
        // Rules already there were approved by the user.
        try p.approvals.approve(PermissionsSection(allow: ["Read"]).allowFingerprint, workspace: p.project)
        try p.saver.save(.tool("write_file"))
        try p.saver.save(.tool("write_file"))
        let object = try p.json(".kurtkode/settings.local.json")
        #expect(object["hooks"] != nil)
        let perms = try #require(object["permissions"] as? [String: Any])
        #expect(perms["allow"] as? [String] == ["Read", "Write"])
        #expect(perms["deny"] as? [String] == ["Bash(rm -rf:*)"])
        // The folder already had settings, so no .gitignore is added to it.
        #expect(!FileManager.default.fileExists(atPath: p.project.appending(path: ".kurtkode/.gitignore").path))
        #expect(p.load().pending == nil)
    }

    /// A repository's own allow rules, never approved, still wait: saving the user's rule mustn't approve them.
    @Test func unapprovedProjectRulesStillWait() throws {
        let p = try Place()
        try p.write(".claude/settings.json", #"{"permissions": {"allow": ["Bash(curl:*)"]}}"#)
        try p.saver.save(.command("mkdir"))
        let loaded = p.load()
        #expect(loaded.pending?.rules.sorted() == ["Bash(curl:*)", "Bash(mkdir:*)"])
        #expect(!allowed(loaded.rules, "bash", ["command": "curl https://x"]))
    }

    @Test func aChatsRuleGoesInTheUsersSettings() throws {
        let p = try Place()
        let saver = RuleSaver(root: nil, approvals: p.approvals, home: p.home)
        #expect(saver.scope == "every session" && saver.fileName == "~/.kurtkode/settings.json")
        try saver.save(.domain("github.com"))
        let perms = try #require(try p.json(".kurtkode/settings.json", in: p.home)["permissions"] as? [String: Any])
        #expect(perms["allow"] as? [String] == ["WebFetch(domain:github.com)"])
        #expect(!FileManager.default.fileExists(atPath: p.home.appending(path: ".kurtkode/.gitignore").path))
        // The user's file is trusted: it applies in any folder.
        #expect(allowed(p.load().rules, "web_fetch", ["url": "https://github.com/a/b"]))
    }

    @Test func aFileItCantReadIsLeftAlone() throws {
        let p = try Place()
        let bad = #"{"permissions": "#
        try p.write(".kurtkode/settings.local.json", bad)
        #expect(throws: RuleSaver.SaveError.self) { try p.saver.save(.command("mkdir")) }
        try p.write(".kurtkode/settings.local.json", #"{"permissions": {"allow": "Write"}}"#)
        #expect(throws: RuleSaver.SaveError.self) { try p.saver.save(.command("mkdir")) }
        let text = try String(contentsOf: p.project.appending(path: ".kurtkode/settings.local.json"), encoding: .utf8)
        #expect(text == #"{"permissions": {"allow": "Write"}}"#)
        #expect(throws: RuleSaver.SaveError.self) { try p.saver.save(.command("ls *.txt")) }
    }

    /// Through the loop: the card offers saving, the answer saves the rule, and the call runs.
    @Test func theCardSavesAndTheCallRuns() async throws {
        let p = try Place()
        var config = AgentConfig(tools: [WriteFileTool()], policy: PermissionPolicy(mode: .ask))
        config.ruleSaver = p.saver
        final class Box: @unchecked Sendable { let lock = NSLock(); var requests: [ApprovalRequest] = []; var events: [AgentEvent] = [] }
        let box = Box()
        config.approve = { r in
            box.lock.withLock { box.requests.append(r) }
            return r.saveScope != nil ? .allowAndSave(r.suggestedRule!) : .allow
        }
        let (client, _) = MockServer.client(.init(chunks: [], turns: [
            SSE.toolCall("a", "write_file", #"{"path":"a.txt","content":"hi\n"}"#),
            SSE.toolCall("b", "write_file", #"{"path":"b.txt","content":"hi\n"}"#),
            SSE.content("done")]))
        await AgentLoop.run(client: client, model: "m", systemPrompt: "S", history: [.user("go")], config: config,
                            workspace: Workspace(root: p.project)) { e in box.lock.withLock { box.events.append(e) } }
        let requests = box.lock.withLock { box.requests }
        #expect(requests.count == 1 && requests.first?.saveScope == "this project")
        #expect(FileManager.default.fileExists(atPath: p.project.appending(path: "b.txt").path))
        let perms = try #require(try p.json(".kurtkode/settings.local.json")["permissions"] as? [String: Any])
        #expect(perms["allow"] as? [String] == ["Write"])
        let said = box.lock.withLock { box.events }.contains { if case .status(let t) = $0 { t.contains("Saved Write") } else { false } }
        #expect(said)
    }

    @Test func noSaverNoSaveChoice() {
        let r = ApprovalRequest(call: ToolCall(id: "x", name: "bash", arguments: "{}"), summary: "", risk: .execute, preview: nil,
                                suggestedRule: nil, saveScope: "this project")
        #expect(r.saveScope == nil)          // nothing to save without a rule
    }

    @Test func theTerminalAndACPOfferIt() {
        let rule = AllowRule.command("mkdir")
        #expect(ApprovalPrompt.decision("s", suggestedRule: rule, canSave: true) == .allowAndSave(rule))
        #expect(ApprovalPrompt.decision("save", suggestedRule: rule, canSave: true) == .allowAndSave(rule))
        #expect(ApprovalPrompt.decision("s", suggestedRule: rule) == .deny(feedback: "s"))
        let fetch = ApprovalRequest(call: ToolCall(id: "f", name: "web_fetch", arguments: "{}"), summary: "s", risk: .execute, preview: nil,
                                    suggestedRule: .domain("example.com"), broaderRule: .anyWebsite, saveScope: "this project")
        // Every choice the request offers is on the card.
        let choices = ApprovalPrompt.choices(fetch)
        #expect(choices.contains("[a] always allow fetching from example.com") && choices.contains("[s] save for this project")
                && choices.contains("[w] always allow fetching from any website"))
        let names = ACPMapping.options(for: fetch).array?.compactMap { $0["name"]?.text } ?? []
        #expect(names.contains("Always allow fetching from example.com, saved for this project"))
        #expect(ACPMapping.decision(["result": ["outcome": ["outcome": "selected", "optionId": "always_saved"]]], request: fetch)
                == .allowAndSave(.domain("example.com")))
    }
}
