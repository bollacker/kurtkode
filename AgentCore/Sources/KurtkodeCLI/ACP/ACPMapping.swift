import AgentCore
import Foundation

/// U17: how kurtkode's calls, results, stops and prompts look in ACP (protocol v1). Pure, so the tests can read it.
public enum ACPMapping {
    // MARK: Tool calls

    /// ACP's `ToolKind` for a tool.
    public static func kind(_ toolName: String) -> String {
        switch toolName {
        case "read_file", "list_dir", "skill": "read"
        case "grep", "glob", "mcp_search": "search"
        case "edit_file", "write_file", "apply_patch": "edit"
        case "bash", "bash_output", "kill_shell": "execute"
        case "web_fetch", "web_search": "fetch"
        case "todo_write", "remember", "rate_task": "think"
        case "present_plan": "switch_mode"
        default: "other"
        }
    }

    /// The tools whose result is a whole-file diff (one file, named in `path`).
    static let fileEditors: Set<String> = ["edit_file", "write_file"]

    /// The file a call is about, made absolute against the project.
    public static func path(of call: ToolCall, root: URL) -> String? {
        let args = (try? ToolArguments(json: call.arguments)) ?? ToolArguments()
        guard let p = args.string("path") ?? args.string("file_path") ?? args.string("notebook_path"), !p.isEmpty else { return nil }
        if p.hasPrefix("/") { return URL(fileURLWithPath: p).standardizedFileURL.path }
        if p.hasPrefix("~") { return (p as NSString).expandingTildeInPath }
        return root.appending(path: p).standardizedFileURL.path
    }

    /// A text file's contents for a diff; nil when it doesn't exist, isn't text, or is too big to send.
    public static func fileText(_ path: String, limit: Int = 1_000_000) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= limit,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func rawInput(_ call: ToolCall) -> JSONValue {
        ACPJSON.parse(call.arguments) ?? .string(call.arguments)
    }

    /// The `tool_call` that announces a call.
    public static func toolCall(_ call: ToolCall, root: URL) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["toolCallId": .string(call.id), "title": .string(Renderer.summary(call)),
                                      "name": .string(call.name), "kind": .string(kind(call.name)), "status": "pending",
                                      "rawInput": rawInput(call)]
        if let p = path(of: call, root: root) { o["locations"] = [["path": .string(p)]] }
        return o
    }

    static func textContent(_ text: String) -> JSONValue {
        ["type": "content", "content": ["type": "text", "text": .string(text)]]
    }

    static func diffContent(path: String, old: String?, new: String) -> JSONValue {
        ["type": "diff", "path": .string(path), "oldText": old.map(JSONValue.string) ?? .null, "newText": .string(new)]
    }

    /// Text as a fenced block, the fence longer than any run of backticks in it.
    static func fenced(_ text: String, language: String = "") -> String {
        var longest = 0, run = 0
        for ch in text { if ch == "`" { run += 1; longest = max(longest, run) } else { run = 0 } }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + language + "\n" + text + (text.hasSuffix("\n") ? "" : "\n") + fence
    }

    /// At most `limit` characters, the end kept (a command's last lines say most).
    static func tail(_ text: String, limit: Int = 8_000) -> String {
        text.count <= limit ? text : "…" + String(text.suffix(limit))
    }

    /// What a finished call shows: a diff for a file edit that went through, else its text.
    public static func result(_ message: ChatMessage, call: ToolCall?, before: String?, root: URL) -> [String: JSONValue] {
        let info = message.toolResult
        let failed = info?.isError == true || info?.denied == true
        var o: [String: JSONValue] = ["toolCallId": .string(message.toolCallID ?? ""), "status": .string(failed ? "failed" : "completed")]
        if let call, !failed, fileEditors.contains(call.name), let p = path(of: call, root: root), let after = fileText(p) {
            o["content"] = [diffContent(path: p, old: before, new: after)]
        } else {
            let shown = info?.display ?? message.content
            let isCommand = call.map { kind($0.name) == "execute" } ?? false
            let text = isCommand ? fenced(tail(shown)) : (shown.contains("\n@@") || shown.hasPrefix("--- ") ? fenced(tail(shown), language: "diff") : tail(shown))
            if !text.isEmpty { o["content"] = [textContent(text)] }
        }
        return o
    }

    // MARK: Permission

    public static let allowOnce = "allow", allowAlways = "always", allowBroader = "always_broader", allowSaved = "always_saved", reject = "reject"

    /// The options for an approval: always-allow only when kurtkode suggests a rule, named by it.
    public static func options(for request: ApprovalRequest) -> JSONValue {
        var list: [JSONValue] = [["optionId": .string(allowOnce), "name": "Allow once", "kind": "allow_once"]]
        if let rule = request.suggestedRule {
            list.append(["optionId": .string(allowAlways), "name": .string("Always allow \(rule.displayName) in this session"),
                         "kind": "allow_always"])
        }
        if let rule = request.suggestedRule, let scope = request.saveScope {
            list.append(["optionId": .string(allowSaved), "name": .string("Always allow \(rule.displayName), saved for \(scope)"),
                         "kind": "allow_always"])
        }
        if let rule = request.broaderRule {
            list.append(["optionId": .string(allowBroader), "name": .string("Always allow \(rule.displayName) in this session"),
                         "kind": "allow_always"])
        }
        list.append(["optionId": .string(reject), "name": "Reject", "kind": "reject_once"])
        return .array(list)
    }

    /// The tool call a permission request shows: the change as a diff, or the command and where it runs.
    public static func permissionCall(_ request: ApprovalRequest, root: URL) -> JSONValue {
        var o = toolCall(request.call, root: root)
        o["title"] = .string(request.summary)
        var content: [JSONValue] = []
        if let reason = request.reason { content.append(textContent("Asked because \(reason).")) }
        switch request.preview {
        case .diff(let path, let unified, let isNew)?:
            let full = path.hasPrefix("/") ? path : root.appending(path: path).standardizedFileURL.path
            let old = isNew ? nil : fileText(full)
            if let new = ACPDiffApply.apply(unified, to: old ?? "") {
                content.append(diffContent(path: full, old: old, new: new))
            } else {
                content.append(textContent(fenced(unified, language: "diff")))
            }
        case .command(let command, let cwd)?:
            content.append(textContent(fenced(command, language: "sh") + "\nin " + cwd))
        case .call(let title, let arguments)?:
            content.append(textContent(title + "\n" + fenced(arguments, language: "json")))
        case nil:
            break
        }
        if !content.isEmpty { o["content"] = .array(content) }
        o.removeValue(forKey: "status")
        return .object(o)
    }

    /// The client's answer as kurtkode's decision. Anything but a known allow is a reject (the spec: never treat an
    /// outcome you don't know as approval).
    public static func decision(_ response: JSONValue, request: ApprovalRequest) -> ApprovalDecision {
        let outcome = response["result"]?["outcome"]
        guard outcome?["outcome"]?.text == "selected", let id = outcome?["optionId"]?.text else { return .deny(feedback: nil) }
        switch id {
        case allowOnce: return .allow
        case allowAlways: return request.suggestedRule.map { .allowAlways($0) } ?? .allow
        case allowBroader: return request.broaderRule.map { .allowAlways($0) } ?? .allow
        case allowSaved: return request.saveScope == nil ? (request.suggestedRule.map { .allowAlways($0) } ?? .allow)
                                                         : request.suggestedRule.map { .allowAndSave($0) } ?? .allow
        default: return .deny(feedback: nil)
        }
    }

    // MARK: Plan mode

    public static func planOptions() -> JSONValue {
        [["optionId": "acceptEdits", "name": "Yes, and accept edits", "kind": "allow_once"],
         ["optionId": "fullAuto", "name": "Yes, and run everything without asking (Full Auto)", "kind": "allow_always"],
         ["optionId": "reject", "name": "No, keep planning (say what to change)", "kind": "reject_once"]]
    }

    public static func planDecision(_ response: JSONValue) -> PlanDecision {
        let outcome = response["result"]?["outcome"]
        guard outcome?["outcome"]?.text == "selected" else { return .reject(nil) }
        switch outcome?["optionId"]?.text {
        case "acceptEdits": return .approve(.acceptEdits)
        case "fullAuto": return .approve(.fullAuto)
        default: return .reject("The user wants changes to the plan; they'll say what in their next message.")
        }
    }

    // MARK: The plan from todo_write

    public static func plan(fromTodoArguments json: String) -> JSONValue? {
        guard let todos = ACPJSON.parse(json)?["todos"]?.array else { return nil }
        let entries: [JSONValue] = todos.compactMap { t in
            guard let content = t["content"]?.text else { return nil }
            let status: String = switch t["status"]?.text {
            case "in_progress": "in_progress"
            case "completed", "done": "completed"
            default: "pending"
            }
            return ["content": .string(content), "priority": "medium", "status": .string(status)]
        }
        return .array(entries)
    }

    // MARK: Stops

    public static func stopReason(_ stop: AgentStop?) -> String {
        switch stop {
        case .stepLimit?: "max_turn_requests"
        case .truncated?: "max_tokens"
        case .cancelled?: "cancelled"
        default: "end_turn"
        }
    }

    /// Why a run ended, said in the reply when it didn't simply finish.
    public static func stopNote(_ stop: AgentStop?) -> String? {
        switch stop {
        case .stepLimit?: "Paused at the step limit. Say \"continue\" to go on."
        case .costLimit?: "Stopped at the spending limit."
        case .turnStopped(let why)?: "The model's turn stopped early (\(why))."
        case .truncated?: "The reply was cut off at the output limit."
        default: nil
        }
    }

    // MARK: Modes

    public static func modes(current: PermissionMode) -> JSONValue {
        let list: [JSONValue] = PermissionMode.allCases.map { m in
            let what: String = switch m {
            case .ask: "Reads run; edits and commands ask first"
            case .acceptEdits: "Reads and edits run; commands ask first"
            case .plan: "Read-only: the agent plans and presents the plan"
            case .fullAuto: "Everything runs without asking; commands in the sandbox"
            }
            return ["id": .string(m.rawValue), "name": .string(m.displayName), "description": .string(what)]
        }
        return ["currentModeId": .string(current.rawValue), "availableModes": .array(list)]
    }

    // MARK: Prompts

    public struct Prompt: Sendable, Equatable {
        public var text = ""
        public var images: [Data] = []
        public var notes: [String] = []
    }

    /// The prompt's blocks as one message: files in the project become @ mentions (kurtkode attaches them), embedded
    /// texts are quoted, images are kept for the model.
    public static func prompt(_ blocks: [JSONValue], root: URL) -> Prompt {
        var p = Prompt()
        for b in blocks {
            switch b["type"]?.text {
            case "text":
                p.text += b["text"]?.text ?? ""
            case "resource_link":
                let uri = b["uri"]?.text ?? ""
                p.text += mention(uri: uri, name: b["name"]?.text, root: root)
            case "resource":
                let r = b["resource"]
                let uri = r?["uri"]?.text ?? ""
                if let text = r?["text"]?.text {
                    p.text += "\n\n" + (filePath(uri).map { "The file \($0):" } ?? "\(uri):") + "\n" + fenced(text) + "\n"
                } else {
                    p.text += mention(uri: uri, name: nil, root: root)
                }
            case "image":
                if let data = b["data"]?.text.flatMap({ Data(base64Encoded: $0) }) { p.images.append(data) }
            case let other?:
                p.notes.append("A \(other) block was left out: kurtkode doesn't take them.")
            case nil:
                break
            }
        }
        return p
    }

    static func filePath(_ uri: String) -> String? {
        guard let u = URL(string: uri), u.isFileURL else { return uri.hasPrefix("/") ? uri : nil }
        return u.standardizedFileURL.path
    }

    static func mention(uri: String, name: String?, root: URL) -> String {
        guard let path = filePath(uri) else { return " " + (name.map { "[\($0)](\(uri))" } ?? uri) + " " }
        let base = root.standardizedFileURL.path
        if path.hasPrefix(base + "/") {
            let rel = String(path.dropFirst(base.count + 1))
            if !rel.contains(" ") { return " @" + rel + " " }
        }
        return " " + path + " "
    }
}

/// Applies a unified diff to a text; nil when a hunk doesn't fit.
public enum ACPDiffApply {
    public static func apply(_ diff: String, to text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        let endsWithNewline = text.hasSuffix("\n")
        if endsWithNewline { lines.removeLast() }
        if text.isEmpty { lines = [] }
        var out: [String] = []
        var index = 0
        var sawHunk = false
        let diffLines = diff.components(separatedBy: "\n")
        var i = 0
        var newEndsWithNewline = endsWithNewline || text.isEmpty
        while i < diffLines.count {
            let line = diffLines[i]
            guard line.hasPrefix("@@") else { i += 1; continue }
            sawHunk = true
            // @@ -a,b +c,d @@
            let parts = line.split(separator: " ")
            guard parts.count >= 3, parts[1].hasPrefix("-") else { return nil }
            let old = parts[1].dropFirst().split(separator: ",")
            let oldStart = Int(old[0]) ?? 0
            // A hunk that removes nothing names the line it comes after (kurtkode's `LineDiff.unified`, as diff(1) does).
            let removesNothing = old.count > 1 && Int(old[1]) == 0
            let start = removesNothing ? oldStart : max(0, oldStart - 1)
            guard start >= index, start <= lines.count else { return nil }
            out += lines[index..<start]
            index = start
            i += 1
            while i < diffLines.count, !diffLines[i].hasPrefix("@@") {
                let d = diffLines[i]
                if d.hasPrefix("\\") {
                    // "\ No newline at end of file" after the last + line.
                    if i > 0, diffLines[i - 1].hasPrefix("+") { newEndsWithNewline = false }
                } else if d.hasPrefix("+") {
                    out.append(String(d.dropFirst()))
                } else if d.hasPrefix("-") {
                    guard index < lines.count, lines[index] == String(d.dropFirst()) else { return nil }
                    index += 1
                } else if d.hasPrefix(" ") || (d.isEmpty && i < diffLines.count - 1) {
                    let expected = d.isEmpty ? "" : String(d.dropFirst())
                    guard index < lines.count, lines[index] == expected else { return nil }
                    out.append(lines[index])
                    index += 1
                }
                i += 1
            }
        }
        guard sawHunk else { return nil }
        out += lines[index...]
        return out.joined(separator: "\n") + (newEndsWithNewline && !out.isEmpty ? "\n" : "")
    }
}
