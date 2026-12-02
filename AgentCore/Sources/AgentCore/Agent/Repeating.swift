import Foundation

/// U16: `/goal` and `/loop`, runs that keep going with nobody watching. Each needs a dollar limit to start (D5); a step
/// limit and a wall-time limit are optional. The limits are over the whole goal or loop: each run gets what is left as
/// its own limits (`SessionRun.repeating`), and the next run starts only while some is left.
///
/// A goal sends its objective, then "continue" until the agent says it's met (a `GOAL MET` line), or the user's check
/// command passes, or the agent says it's blocked, or a limit is reached. A loop sends the same prompt again and again,
/// every so often or right after the run before, until a limit or its count is reached. The app and the CLI drive the
/// runs; this holds what both decide with.
public final class RepeatRun: @unchecked Sendable {
    public enum Kind: Sendable, Equatable {
        /// `check`: a command the user gave; exit 0 means the goal is met.
        case goal(objective: String, check: String?)
        /// `every`: seconds from one run's start to the next's (nil: right after); `times`: how many runs.
        case loop(prompt: String, every: TimeInterval?, times: Int?)
    }

    public struct Limits: Sendable, Equatable {
        /// Dollars over all its runs, subagents included. Required (D5); a local model's runs count nothing.
        public var dollars: Double
        /// Model turns over all its runs.
        public var steps: Int?
        /// Seconds from its start.
        public var seconds: TimeInterval?

        public init(dollars: Double, steps: Int? = nil, seconds: TimeInterval? = nil) {
            self.dollars = dollars
            self.steps = steps
            self.seconds = seconds
        }

        /// "$2.00, 50 steps, 30m".
        public var text: String {
            var parts = [Self.money(dollars)]
            if let steps { parts.append("\(steps) steps") }
            if let seconds { parts.append(RepeatRun.durationText(seconds)) }
            return parts.joined(separator: ", ")
        }

        static func money(_ v: Double) -> String { String(format: "$%.2f", v) }
    }

    /// How one run went, as the next decision needs it.
    public struct RunResult: Sendable {
        public var stop: AgentStop?
        /// Model turns it took (its assistant messages).
        public var steps: Int
        public var toolCalls: Int
        /// The last reply's text.
        public var reply: String
        /// What the session has spent so far, subagent runs included (`CostMeter.counted`).
        public var sessionSpent: Double
        /// The spending limit it stopped at, in words (`CostMeter.reached`), when it was one other than the goal's own
        /// (`CostMeter.onlyRunLimitReached` false); nil when it was the goal's.
        public var limitNote: String?

        public init(stop: AgentStop?, steps: Int, toolCalls: Int, reply: String, sessionSpent: Double, limitNote: String? = nil) {
            self.stop = stop
            self.steps = steps
            self.toolCalls = toolCalls
            self.reply = reply
            self.sessionSpent = sessionSpent
            self.limitNote = limitNote
        }

        /// The run's steps, tool calls and last reply, from the session's messages after index `from`.
        public init(session: Session, from: Int, stop: AgentStop?, sessionSpent: Double, limitNote: String? = nil) {
            let added = session.messages.count > from ? Array(session.messages[from...]) : []
            let replies = added.filter { $0.role == .assistant }
            self.init(stop: stop, steps: replies.count, toolCalls: replies.reduce(0) { $0 + $1.toolCalls.count },
                      reply: replies.last(where: { !$0.content.isEmpty })?.content ?? "", sessionSpent: sessionSpent,
                      limitNote: limitNote)
        }
    }

    /// What a check command did.
    public struct CheckResult: Sendable {
        public var passed: Bool
        public var output: String
        public var exitCode: Int32?

        public init(passed: Bool, output: String, exitCode: Int32?) {
            self.passed = passed
            self.output = output
            self.exitCode = exitCode
        }
    }

    public enum Next: Sendable, Equatable {
        /// Send this, after waiting this many seconds (0: now).
        case send(String, after: TimeInterval)
        /// It's over: why, in words.
        case finished(String)
    }

    public let kind: Kind
    public let limits: Limits
    public let started: Date
    /// What the session had spent when it started.
    public let spentBefore: Double
    private let lock = NSLock()
    private var spentNow: Double
    private var stepsTaken = 0
    private var runsDone = 0
    private var quietRuns = 0
    private var lastRunStart: Date
    private var lastCheck: CheckResult?
    private var ended: String?
    private var succeeded = false

    public init(kind: Kind, limits: Limits, spentBefore: Double, now: Date = Date()) {
        self.kind = kind
        self.limits = limits
        self.spentBefore = spentBefore
        self.spentNow = spentBefore
        self.started = now
        self.lastRunStart = now
    }

    /// A line with a marker the agent ends a reply with.
    public static let metMarker = "GOAL MET"
    public static let blockedMarker = "GOAL BLOCKED"
    /// Runs in a row that end without a tool call or a marker before a goal stops as stalled.
    public static let quietRunsAllowed = 2

    // MARK: Starting

    /// The words a `/goal` or `/loop` takes, for both: the limits, then what's left as the text.
    struct Parsed {
        var text = ""
        var dollars: Double?
        var steps: Int?
        var seconds: TimeInterval?
        var check: String?
        var times: Int?
    }

    public static let goalUsage = "/goal --limit DOLLARS [--steps N] [--time 30m] [--check \"COMMAND\"] <what to get done>"
    public static let loopUsage = "/loop [INTERVAL] --limit DOLLARS [--times N] [--steps N] [--time 2h] <prompt>"

    /// `/goal` with its arguments: the goal, or why it can't start.
    public static func goal(_ arguments: String, spentBefore: Double, now: Date = Date()) -> (run: RepeatRun?, refusal: String?) {
        let p: Parsed
        do { p = try parse(arguments, allowCheck: true) } catch { return (nil, "\(error) Usage: \(goalUsage)") }
        guard !p.text.isEmpty else { return (nil, "Say what to get done. Usage: \(goalUsage)") }
        guard p.times == nil else { return (nil, "--times is for /loop. Usage: \(goalUsage)") }
        guard let dollars = p.dollars else { return (nil, limitRequired + " Usage: \(goalUsage)") }
        return (RepeatRun(kind: .goal(objective: p.text, check: p.check), limits: Limits(dollars: dollars, steps: p.steps, seconds: p.seconds),
                          spentBefore: spentBefore, now: now), nil)
    }

    /// `/loop` with its arguments: an interval may come first ("5m", "1h").
    public static func loop(_ arguments: String, spentBefore: Double, now: Date = Date()) -> (run: RepeatRun?, refusal: String?) {
        var rest = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        var every: TimeInterval?
        if let first = rest.split(separator: " ", maxSplits: 1).first, let s = duration(String(first)) {
            guard s >= 60 else { return (nil, "The interval is at least a minute (1m). Usage: \(loopUsage)") }
            every = s
            rest = String(rest.dropFirst(first.count))
        }
        let p: Parsed
        do { p = try parse(rest, allowCheck: false) } catch { return (nil, "\(error) Usage: \(loopUsage)") }
        guard !p.text.isEmpty else { return (nil, "Give the prompt to repeat. Usage: \(loopUsage)") }
        guard let dollars = p.dollars else { return (nil, limitRequired + " Usage: \(loopUsage)") }
        return (RepeatRun(kind: .loop(prompt: p.text, every: every, times: p.times), limits: Limits(dollars: dollars, steps: p.steps, seconds: p.seconds),
                          spentBefore: spentBefore, now: now), nil)
    }

    static let limitRequired = "A goal or loop runs with nobody watching, so it needs a dollar limit to start: add --limit DOLLARS "
        + "(a local model's runs count nothing toward it)."

    struct ParseError: Error, CustomStringConvertible {
        let description: String
    }

    /// Flags anywhere among the words; a value may be quoted ("make test"). The other words, in order, are the text.
    static func parse(_ arguments: String, allowCheck: Bool) throws -> Parsed {
        var p = Parsed()
        var words: [String] = []
        var chars = Substring(arguments)
        func skipSpaces() { chars = chars.drop { $0.isWhitespace } }
        /// The next word; a quoted one without its quotes.
        func word() -> String? {
            skipSpaces()
            guard let c = chars.first else { return nil }
            if c == "\"" || c == "'" {
                let body = chars.dropFirst()
                if let end = body.firstIndex(of: c) {
                    chars = body[body.index(after: end)...]
                    return String(body[..<end])
                }
            }
            let w = chars.prefix { !$0.isWhitespace }
            chars = chars.dropFirst(w.count)
            return String(w)
        }
        while let w = word() {
            var flag = w, inline: String?
            if w.hasPrefix("--"), let eq = w.firstIndex(of: "=") {
                flag = String(w[..<eq])
                inline = String(w[w.index(after: eq)...])
            }
            guard ["--limit", "--steps", "--time", "--check", "--times"].contains(flag) else { words.append(w); continue }
            guard let value = inline ?? word(), !value.isEmpty else { throw ParseError(description: "\(flag) needs a value.") }
            switch flag {
            case "--limit":
                guard let n = Double(value.hasPrefix("$") ? String(value.dropFirst()) : value), n > 0, n.isFinite else {
                    throw ParseError(description: "--limit takes an amount in dollars above 0, such as 2 or $0.50.")
                }
                p.dollars = n
            case "--steps":
                guard let n = Int(value), n > 0 else { throw ParseError(description: "--steps takes a number above 0.") }
                p.steps = n
            case "--times":
                guard let n = Int(value), n > 0 else { throw ParseError(description: "--times takes a number above 0.") }
                p.times = n
            case "--time":
                guard let s = duration(value), s > 0 else { throw ParseError(description: "--time takes a duration such as 30m, 2h or 1h30m.") }
                p.seconds = s
            default:
                guard allowCheck else { throw ParseError(description: "--check is for /goal.") }
                p.check = value
            }
        }
        p.text = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return p
    }

    /// "90s", "30m", "2h", "1d", "1h30m": seconds; nil otherwise.
    public static func duration(_ text: String) -> TimeInterval? {
        let t = text.lowercased()
        guard !t.isEmpty, t.first?.isNumber == true else { return nil }
        var total = 0.0, number = ""
        for c in t {
            if c.isNumber || c == "." { number.append(c); continue }
            guard let n = Double(number) else { return nil }
            switch c {
            case "s": total += n
            case "m": total += n * 60
            case "h": total += n * 3600
            case "d": total += n * 86400
            default: return nil
            }
            number = ""
        }
        return number.isEmpty && total > 0 ? total : nil
    }

    /// "45s", "30m", "2h", "1h30m".
    public static func durationText(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return s % 60 == 0 ? "\(s / 60)m" : "\(s / 60)m\(s % 60)s" }
        let h = s / 3600, m = s / 60 % 60
        return m == 0 ? "\(h)h" : "\(h)h\(m)m"
    }

    /// What the first run is sent.
    public var firstPrompt: String {
        switch kind {
        case .goal(let objective, let check):
            var text = """
                Work toward this goal until it is done: \(objective)

                You'll get turns until it's met or a limit is reached (\(limits.text)); each time you stop, you'll be asked \
                to continue. When the goal is fully met and you've checked it, end your reply with a line that says exactly \
                \(Self.metMarker). If you can't get further without me, end with a line \(Self.blockedMarker): and why.
                """
            if let check { text += "\n\nThe goal counts as met when `\(check)` exits with status 0. I run it after each of your replies." }
            return text
        case .loop(let prompt, _, _):
            return prompt
        }
    }

    // MARK: Each run's limits

    /// Dollars left; never below 0.
    public var dollarsLeft: Double { lock.withLock { max(0, limits.dollars - (spentNow - spentBefore)) } }
    public var stepsLeft: Int? { lock.withLock { limits.steps.map { max(0, $0 - stepsTaken) } } }
    /// When the wall-time limit is reached; nil without one.
    public var deadline: Date? { limits.seconds.map { started.addingTimeInterval($0) } }
    public var runs: Int { lock.withLock { runsDone } }
    public var spent: Double { lock.withLock { spentNow - spentBefore } }
    public var steps: Int { lock.withLock { stepsTaken } }
    /// Why it ended, once it has.
    public var endedBecause: String? { lock.withLock { ended } }
    public var isOver: Bool { endedBecause != nil }
    /// It got where it was going: the goal met, or the loop's runs all done (for an exit code).
    public var met: Bool { lock.withLock { succeeded } }

    /// The user stopped it (Esc, Stop, `/goal stop`).
    public func stop(_ why: String = "Stopped.") {
        lock.withLock { if ended == nil { ended = why } }
    }

    /// A run is starting.
    public func runStarting(now: Date = Date()) { lock.withLock { lastRunStart = now } }

    // MARK: After each run

    /// Counts the run, and says what comes next. `check`: the goal's check command, run by the caller after the run
    /// when the goal has one (`needsCheck`).
    public func next(after run: RunResult, check: CheckResult? = nil, now: Date = Date()) -> Next {
        lock.withLock {
            runsDone += 1
            stepsTaken += run.steps
            spentNow = max(spentNow, run.sessionSpent)
            lastCheck = check
        }
        if let ended = endedBecause { return .finished(ended) }
        let decision = decide(run, check: check, now: now)
        if case .finished(let why) = decision { lock.withLock { if ended == nil { ended = why } } }
        return decision
    }

    /// Whether to run the goal's check after this run: there is one, and the run ended in a way it could be met.
    public func needsCheck(_ stop: AgentStop?) -> String? {
        guard case .goal(_, let check?) = kind, let stop, [.completed, .stepLimit, .truncated].contains(stop) else { return nil }
        return check
    }

    private func decide(_ run: RunResult, check: CheckResult?, now: Date) -> Next {
        let timeUp = deadline.map { now >= $0 } ?? false
        switch run.stop {
        case .cancelled?, nil:
            return .finished(timeUp ? limitReached("time", now: now) : "Stopped.")
        case .denied?:
            return .finished("Stopped: an action was denied, and the agent waits for your instructions.")
        case .turnStopped(let why)?:
            return .finished("Stopped: a model turn ended early (\(why.rawValue)).")
        case .costLimit?:
            // Without a note it was the goal's own dollars (the run's limit); with one, the session's, project's or day's.
            if let note = run.limitNote { return .finished("Stopped at " + note + ".") }
            return .finished(limitReached("dollars", now: now))
        case .stepLimit?, .truncated?, .completed?:
            break
        }
        // Met or blocked, as the agent or the check says.
        if case .goal(_, let checkCommand) = kind {
            if let check, check.passed {
                lock.withLock { succeeded = true }
                return .finished("The goal is met: `\(checkCommand ?? "")` passed after \(runsText).")
            }
            if checkCommand == nil, Self.says(Self.metMarker, in: run.reply) != nil {
                lock.withLock { succeeded = true }
                return .finished("The goal is met, the agent says, after \(runsText).")
            }
            if let why = Self.says(Self.blockedMarker, in: run.reply) {
                return .finished("The agent is blocked" + (why.isEmpty ? "." : ": \(why)"))
            }
        }
        if dollarsLeft <= 0.000_001 { return .finished(limitReached("dollars", now: now)) }
        if let s = stepsLeft, s <= 0 { return .finished(limitReached("steps", now: now)) }
        if timeUp { return .finished(limitReached("time", now: now)) }
        switch kind {
        case .goal(let objective, _):
            // A reply with no tool call and no marker: the agent may be waiting on a question. Twice in a row, stop.
            let quiet = run.stop == .completed && run.toolCalls == 0
            let n = lock.withLock { () -> Int in quietRuns = quiet ? quietRuns + 1 : 0; return quietRuns }
            if n >= Self.quietRunsAllowed {
                return .finished("Stopped: the agent replied twice without doing anything or saying the goal is met. Its last reply may ask you something.")
            }
            return .send(continuation(objective, check: check), after: 0)
        case .loop(let prompt, let every, let times):
            if let times, runs >= times {
                lock.withLock { succeeded = true }
                return .finished("Done: ran \(runsText).")
            }
            let start = lock.withLock { lastRunStart }
            let wait = every.map { max(0, start.addingTimeInterval($0).timeIntervalSince(now)) } ?? 0
            if let deadline, now.addingTimeInterval(wait) >= deadline { return .finished(limitReached("time", now: now)) }
            return .send(prompt, after: wait)
        }
    }

    private var runsText: String { runs == 1 ? "1 run" : "\(runs) runs" }

    private func limitReached(_ which: String, now: Date) -> String {
        let what: String
        switch which {
        case "dollars": what = String(format: "its limit of $%.2f (spent $%.2f)", limits.dollars, spent)
        case "steps": what = "its limit of \(limits.steps ?? 0) steps"
        default: what = "its time limit of " + Self.durationText(limits.seconds ?? 0)
        }
        return "Stopped at " + what + " after \(runsText)."
    }

    /// What the next run of a goal is sent.
    func continuation(_ objective: String, check: CheckResult?) -> String {
        var text = "Continue toward the goal: \(objective)\n\n(Run \(runs + 1). Left: \(leftText).)"
        if let check {
            var out = check.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.count > 4000 { out = "…" + out.suffix(4000) }
            var fence = "```"
            while out.contains(fence) { fence += "`" }
            text += "\n\nThe check failed" + (check.exitCode.map { " (exit \($0))" } ?? "") + ":\n\(fence)\n\(out)\n\(fence)"
        }
        return text
    }

    /// "$1.20, 30 steps, 12m".
    var leftText: String {
        var parts = [Limits.money(dollarsLeft)]
        if let s = stepsLeft { parts.append("\(s) steps") }
        if let d = deadline { parts.append(Self.durationText(max(0, d.timeIntervalSinceNow))) }
        return parts.joined(separator: ", ")
    }

    /// The text after a marker on a line of its own at the reply's end ("GOAL BLOCKED: no key" → "no key"); nil when
    /// it isn't there. Markdown emphasis and code marks around it are allowed.
    static func says(_ marker: String, in reply: String) -> String? {
        let lines = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for line in lines.suffix(3).reversed() {
            let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "*_`#> "))
            guard bare.uppercased().hasPrefix(marker) else { continue }
            let rest = bare.dropFirst(marker.count)
            guard rest.isEmpty || rest.first == ":" || rest.first == " " || rest.first == "." || rest.first == "—" || rest.first == "-" else { continue }
            return rest.drop { ": .—-".contains($0) }.trimmingCharacters(in: CharacterSet(charactersIn: "*_` "))
        }
        return nil
    }

    // MARK: Showing it

    /// For the status line: "goal · run 3 · $0.42 of $2.00 · 14 of 50 steps · 4m of 30m".
    public func status(now: Date = Date()) -> String {
        let (spent, steps, runs) = lock.withLock { (spentNow - spentBefore, stepsTaken, runsDone) }
        var parts: [String]
        switch kind {
        case .goal: parts = ["goal", "run \(runs + 1)"]
        case .loop(_, let every, let times):
            parts = ["loop" + (every.map { " every " + Self.durationText($0) } ?? ""), "run \(runs + 1)" + (times.map { " of \($0)" } ?? "")]
        }
        parts.append(Limits.money(spent) + " of " + Limits.money(limits.dollars))
        if let l = limits.steps { parts.append("\(steps) of \(l) steps") }
        if let l = limits.seconds { parts.append(Self.durationText(now.timeIntervalSince(started)) + " of " + Self.durationText(l)) }
        return parts.joined(separator: " · ")
    }

    /// For a narrow place (the app's toolbar): "goal · run 2 · $0.42/$2.00".
    public var shortStatus: String {
        let (spent, runs) = lock.withLock { (spentNow - spentBefore, runsDone) }
        let kind: String = if case .goal = kind { "goal" } else { "loop" }
        return "\(kind) · run \(runs + 1) · " + Limits.money(spent) + "/" + Limits.money(limits.dollars)
    }

    /// What it was, for its first line ("Goal ($2.00, 30m): fix the tests").
    public var summary: String {
        switch kind {
        case .goal(let objective, let check):
            "Goal (\(limits.text)\(check.map { ", met when `\($0)` passes" } ?? "")): \(objective)"
        case .loop(let prompt, let every, let times):
            "Loop (" + (every.map { "every " + Self.durationText($0) } ?? "back to back")
                + (times.map { ", \($0) times" } ?? "") + ", \(limits.text)): \(prompt)"
        }
    }

    /// The line when it ends: why, and what it spent.
    public func endLine(_ why: String) -> String {
        why + String(format: " Spent $%.2f over ", spent) + runsText + ", \(steps) step\(steps == 1 ? "" : "s")."
    }
}

extension SessionRun {
    /// Makes this run one of a goal or loop (U16): the goal's dollars left in place of the run's own limit (as research's
    /// limit does, D4; the session's, day's and project's still apply), and no more steps than it has left. Call it
    /// before `countSubagentSpending` and `countDailySpending`.
    public mutating func repeating(_ run: RepeatRun) {
        if let m = config.costMeter {
            config.costMeter = CostMeter(runLimit: max(0.000_001, run.dollarsLeft), sessionLimit: m.sessionLimit, sessionBefore: m.sessionBefore,
                                         dayLimit: m.dayLimit, dayBefore: m.dayBefore, projectLimit: m.projectLimit,
                                         projectBefore: m.projectBefore)
        }
        if let left = run.stepsLeft { config.maxSteps = max(1, min(config.maxSteps, left)) }
    }
}
