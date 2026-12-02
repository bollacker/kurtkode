import Foundation

/// A project's check commands after edits (USABILITY_PLAN.md U3a; Aider's `--lint-cmd`): the `"checks"` section of
/// `~/.kurtkode/settings.json` (trusted) or `<project>/.kurtkode/settings.json` (the repository's commands, approved
/// once with the project's hooks) maps file globs to a command:
///
///     {"checks": {"*.swift": "swift build 2>&1 | tail -20", "*.py": {"command": "ruff check {file}", "timeout": 20}}}
///
/// After an edit tool changes a matching file, kurtkode runs the command from the project's root, in the run's
/// sandbox, and a failure's output (trimmed) goes into the edit's result, so the model sees it in the next step. A
/// glob without "/" matches the file's name, one with "/" its path in the project (`**` for any folders). `{file}` is
/// the edited file's path, quoted. Each distinct command runs once per reply, after the reply's last edit that calls
/// for it; one that fails three times in a row isn't run again in that run.
public struct CheckRule: Codable, Sendable, Hashable {
    public var command: String
    /// Seconds; `EditChecks.defaultTimeout` when nil.
    public var timeout: Double?

    public init(command: String, timeout: Double? = nil) {
        self.command = command
        self.timeout = timeout
    }

    enum CodingKeys: String, CodingKey { case command, timeout }

    /// A plain string is the command; an object gives a timeout too.
    public init(from decoder: Decoder) throws {
        if let command = try? decoder.singleValueContainer().decode(String.self) {
            self.init(command: command)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(command: try c.decode(String.self, forKey: .command), timeout: try c.decodeIfPresent(Double.self, forKey: .timeout))
    }

    public func encode(to encoder: Encoder) throws {
        if timeout == nil {
            var c = encoder.singleValueContainer()
            try c.encode(command)
        } else {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(command, forKey: .command)
            try c.encodeIfPresent(timeout, forKey: .timeout)
        }
    }
}

/// How one check after an edit went, kept on the edit's result (`ToolResultInfo.checks`) for the front ends and the
/// run's escalation signals.
public struct EditCheckResult: Codable, Sendable, Hashable {
    /// As run, with `{file}` filled in.
    public var command: String
    public var exitCode: Int32?
    public var timedOut: Bool?
    public var duration: Double
    /// The output, trimmed; only when it failed.
    public var output: String?
    /// It has now failed `EditChecks.maxFailures` times in a row, and won't run again in this run.
    public var stopped: Bool?

    public init(command: String, exitCode: Int32?, timedOut: Bool? = nil, duration: Double, output: String? = nil,
                stopped: Bool? = nil) {
        self.command = command
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.duration = duration
        self.output = output
        self.stopped = stopped
    }

    public var failed: Bool { timedOut == true || (exitCode ?? 1) != 0 }

    /// What the model is told, appended to the edit's result; nil when there's nothing to say (a pass after a pass).
    func note(passedAfterFailure: Bool) -> String? {
        if !failed { return passedAfterFailure ? "[Check after edit passes now: \(command)]" : nil }
        let how = timedOut == true ? "timed out after \(Int(duration)) s" : "failed (exit \(exitCode.map(String.init) ?? "?"))"
        var text = "[Check after edit \(how): \(command)]"
        if let output, !output.isEmpty { text += "\n" + output }
        if stopped == true {
            text += "\n[This check has failed \(EditChecks.maxFailures) times in a row, so kurtkode won't run it again in this "
                + "run. Fix what it reports, or run it yourself with bash to see where things stand.]"
        }
        return text
    }
}

/// The checks that apply to a run: the user's, then the project's when approved.
public struct EditChecks: Sendable, Hashable {
    public var rules: [(glob: String, rule: CheckRule)]

    public static let defaultTimeout: Double = 10
    /// The most of a failing check's output the model gets.
    public static let outputBytes = 2_000
    public static let maxFailures = 3

    public init(rules: [(glob: String, rule: CheckRule)] = []) { self.rules = rules }

    /// From settings files' `checks` sections, in order; each file's globs sorted, so the order doesn't hang on JSON's.
    public init(_ sections: [[String: CheckRule]?]) {
        rules = sections.flatMap { ($0 ?? [:]).sorted { $0.key < $1.key }.map { (glob: $0.key, rule: $0.value) } }
    }

    public var isEmpty: Bool { rules.isEmpty }

    public static func == (a: EditChecks, b: EditChecks) -> Bool {
        a.rules.map(\.glob) == b.rules.map(\.glob) && a.rules.map(\.rule) == b.rules.map(\.rule)
    }

    public func hash(into h: inout Hasher) {
        for r in rules { h.combine(r.glob); h.combine(r.rule) }
    }

    /// Whether `glob` matches `path` (as the project names it): by name without "/", by path with it.
    public static func matches(_ glob: String, path: String) -> Bool {
        let g = glob.trimmingCharacters(in: .whitespaces)
        guard !g.isEmpty else { return false }
        if !g.contains("/") { return fnmatch(g, (path as NSString).lastPathComponent, FNM_CASEFOLD) == 0 }
        return PermissionRules.glob(g.hasPrefix("./") ? String(g.dropFirst(2)) : g, matches: path)
    }

    /// The commands to run for a change to `path` (relative to the project, or absolute outside it), with `{file}`
    /// filled in, and their timeouts; a command named by two globs comes once.
    public func commands(for path: String) -> [(command: String, timeout: Double)] {
        var out: [(command: String, timeout: Double)] = []
        for r in rules where Self.matches(r.glob, path: path) {
            let command = r.rule.command.replacingOccurrences(of: "{file}", with: ShellState.quote(path))
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !out.contains(where: { $0.command == command })
            else { continue }
            out.append((command, max(1, r.rule.timeout ?? Self.defaultTimeout)))
        }
        return out
    }

    /// For each call of a reply that changes files, the checks to run after it: each distinct command once, after the
    /// last call that calls for it (so it sees the reply's final state). `paths` gives a call's files as the project
    /// names them.
    public func plan(_ calls: [ToolCall], paths: (ToolCall) -> [String]) -> [String: [(command: String, timeout: Double)]] {
        var last: [String: (call: String, timeout: Double)] = [:]
        var order: [String] = []
        for call in calls {
            for path in paths(call) {
                for c in commands(for: path) {
                    if last[c.command] == nil { order.append(c.command) }
                    last[c.command] = (call.id, c.timeout)
                }
            }
        }
        var plan: [String: [(command: String, timeout: Double)]] = [:]
        for command in order {
            let l = last[command]!
            plan[l.call, default: []].append((command, l.timeout))
        }
        return plan
    }

    /// A failing check's output for the model: the start (compilers and linters put the first error first), cut at a
    /// line, with how much was left out.
    public static func trim(_ output: String, maxBytes: Int = outputBytes) -> String {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count > maxBytes else { return text }
        var kept = ""
        var bytes = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let n = line.utf8.count + 1
            if bytes + n > maxBytes { break }
            kept += line + "\n"
            bytes += n
        }
        if kept.isEmpty { kept = String(decoding: Array(text.utf8.prefix(maxBytes)), as: UTF8.self) + "\n" }
        let left = text.utf8.count - kept.utf8.count
        return kept + "[… \(left) more bytes not shown]"
    }
}

/// A run's record of its checks: failures in a row per command, and the ones stopped.
final class EditCheckTally: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [String: Int] = [:]
    private var stopped: Set<String> = []

    func isStopped(_ command: String) -> Bool { lock.withLock { stopped.contains(command) } }

    /// Counts a result; returns whether it failed last time (so a pass is worth telling) and whether it now stops.
    func count(_ command: String, failed: Bool) -> (failedBefore: Bool, stops: Bool) {
        lock.withLock {
            let before = failures[command, default: 0]
            guard failed else {
                failures[command] = 0
                return (before > 0, false)
            }
            failures[command] = before + 1
            let stops = before + 1 >= EditChecks.maxFailures
            if stops { stopped.insert(command) }
            return (before > 0, stops)
        }
    }
}
