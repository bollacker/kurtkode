import Foundation

/// A research run (U2): `/research <question>`. The session's model leads: it plans sub-questions, hands each to a
/// `searcher` subagent (at most `searchers` of them), and writes a report with numbered citations to `report` in the
/// project. Afterwards `finish` checks the citations (U2c) and writes the results into the report.
///
/// The run has its own spending limit (D4), checked instead of the run limit; the session's, day's and project's still
/// apply. At it the searchers stop, searching and new searchers are refused, and the lead gets `wrapUpReplies` more
/// replies to write the report from what it has; `finish` marks the report as cut short.
///
/// Nothing here changes the tool list or the system prompt: the method goes in the user's message, and the searcher is
/// a built-in agent every session lists (the one-tool-list rule).
public struct ResearchRun: Sendable {
    public var question: String
    /// The report's path, relative to the project.
    public var report: String
    /// Dollars the run may spend, its subagents and searches included; 0: no limit of its own.
    public var limit: Double
    /// How many searchers the lead may start (the known failure is 50 subagents for a simple question).
    public var searchers: Int
    public let state = State()

    public static let defaultLimit = 2.0
    public static let defaultSearchers = 4
    /// Replies the lead gets after the limit, to write the report.
    public static let wrapUpReplies = 3
    /// What a run past its limit may no longer call.
    public static let stoppedTools: Set<String> = [WebSearchTool.toolName, WebFetchTool.toolName, "task"]
    /// The line `finish` puts at the top of a report cut short.
    public static let cutShortMark = "> **Cut short:**"

    public init(question: String, report: String, limit: Double = defaultLimit, searchers: Int = defaultSearchers) {
        self.question = question
        self.report = report
        self.limit = max(0, limit)
        self.searchers = max(1, searchers)
    }

    /// What a run counts as it goes, shared by the lead's loop and its parallel task calls.
    public final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        private var refused = 0
        private var wrapUpLeft: Int?
        private var shownTenths = 0

        public init() {}

        /// Takes one of the run's searcher places; false when they're all taken.
        func admitSearcher(cap: Int) -> Bool {
            lock.withLock {
                guard started < cap else { refused += 1; return false }
                started += 1
                return true
            }
        }

        public var searchersStarted: Int { lock.withLock { started } }
        public var searchersRefused: Int { lock.withLock { refused } }
        /// The limit was reached and the lead was told to write the report.
        public var limitReached: Bool { lock.withLock { wrapUpLeft != nil } }

        /// At the limit, before a request: whether the lead may make it (`first`: this is the first, so tell it why).
        func wrapUpStep() -> (allowed: Bool, first: Bool) {
            lock.withLock {
                let first = wrapUpLeft == nil
                let left = wrapUpLeft ?? ResearchRun.wrapUpReplies
                guard left > 0 else { return (false, false) }
                wrapUpLeft = left - 1
                return (true, first)
            }
        }

        /// A running total each time spending passes another tenth of the limit; nil otherwise.
        func progressNote(spent: Double, limit: Double) -> String? {
            guard limit > 0 else { return nil }
            let tenths = min(10, Int(spent / limit * 10))
            let show = lock.withLock { () -> Bool in
                guard tenths > shownTenths else { return false }
                shownTenths = tenths
                return true
            }
            return show ? String(format: "Research so far: $%.2f of its $%.2f limit", spent, limit) : nil
        }
    }

    // MARK: Starting

    /// `[--limit DOLLARS] question` (the flag anywhere): the question and a limit if one was given; nil without a
    /// question or with a limit that isn't a number.
    public static func parse(_ arguments: String) -> (question: String, limit: Double?)? {
        var words = arguments.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var limit: Double?
        if let i = words.firstIndex(where: { $0 == "--limit" || $0.hasPrefix("--limit=") }) {
            let value: String
            if words[i].hasPrefix("--limit=") { value = String(words[i].dropFirst("--limit=".count)); words.remove(at: i) }
            else {
                guard i + 1 < words.count else { return nil }
                value = words[i + 1]
                words.removeSubrange(i...(i + 1))
            }
            guard let n = Double(value.hasPrefix("$") ? String(value.dropFirst()) : value), n >= 0 else { return nil }
            limit = n
        }
        let question = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? nil : (question, limit)
    }

    /// Why a research run can't start here, or nil. `subagents`: the session may start subagents.
    public static func unavailable(workspace: URL?, settings: RunSettings, api: WireAPI, mode: PermissionMode,
                                   subagents: Bool, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard workspace != nil else { return "Research writes its report into the project: open a project folder first." }
        guard subagents else { return "Research runs its searches as subagents, which are off in this session." }
        guard mode != .plan else { return "Research writes a report file, which plan mode doesn't allow: switch modes first." }
        let native = settings.webSearch && api != .openai
        guard native || WebSearchTool.offered(settings: settings, api: api, tools: AllTools.all, environment: environment) != nil else {
            return "Research needs web search. Set up Brave Search in Settings → Generation → Web search for other models, or with "
                + "`kurtkode search brave`" + (api == .openai ? "." : "; or turn on the provider's own web search there.")
        }
        return nil
    }

    /// `research/2026-11-11-what-changed-in-swift-6-2.md`, with `-2`, `-3`… when that file exists.
    public static func reportPath(question: String, root: URL, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let base = "research/\(f.string(from: date))-\(slug(question))"
        var path = base + ".md"
        var n = 2
        while FileManager.default.fileExists(atPath: root.appending(path: path).path) {
            path = "\(base)-\(n).md"
            n += 1
        }
        return path
    }

    /// The question's first words, lowercased, as a file name ("report" when it has none).
    static func slug(_ question: String) -> String {
        let words = question.lowercased().split { !($0.isLetter || $0.isNumber) || !$0.isASCII }
        var out = ""
        for w in words {
            guard out.count + w.count + 1 <= 50 else { break }
            out += (out.isEmpty ? "" : "-") + w
        }
        return out.isEmpty ? "report" : out
    }

    /// The lead's instructions, sent as the user's message.
    public var prompt: String {
        let cap = searchers == 1 ? "1 searcher" : "\(searchers) searchers"
        let money = limit > 0 ? String(format: "$%.2f", limit) : nil
        return """
            Research: \(question)

            Research this on the web and write a report. Work like this:

            1. Plan: split the question into the sub-questions that need searching separately, at most \(searchers). \
            A simple question needs one or two. Say the plan in a sentence or two.
            2. Search: hand each sub-question to a searcher subagent with the task tool (agent "searcher"), all in one \
            reply so they run together. Give each its sub-question and what the report needs from it. This run allows \
            \(cap) in all; more are refused.
            3. Fill gaps: if findings conflict or a point is thin, check it yourself with web_search and web_fetch.
            4. Write the report with write_file to `\(report)`:
               - a title, then a short direct answer to the question;
               - the findings as sentences, each claim followed by its source's number, like "It shipped in 2024 [1]." or \
            [2, 3] (don't copy the searchers' claim/url/quote lists into the report);
               - "## What wasn't found": what was looked for and not found, or found only in weak sources;
               - "## References": one per line, as `[1] URL "passage"`, where the passage is copied word for word from \
            that page and supports the claims citing it.
               Cite only pages that you or a searcher fetched, with the quotes the searchers gave. Never make up an \
            address or a quote: kurtkode fetches every cited page and looks for its passage.
            5. Reply with a short summary and the report's path.
            \(money.map { "\nThis run has its own spending limit of \($0). If kurtkode says it has been reached, stop searching and write the report from what you have.\n" } ?? "")
            """
    }

    /// What the lead is told, once, when it would finish with no report, or one that cites nothing the citation check
    /// can read; nil when the report is fine.
    public func reportNudge(root: URL) -> String? {
        guard let text = try? String(contentsOf: root.appending(path: report), encoding: .utf8) else {
            return "[kurtkode: there's no report at `\(report)` yet. Write it there now with write_file, as the method says, "
                + "then reply with a short summary.]"
        }
        guard CitationCheck.items(text).isEmpty else { return nil }
        return "[kurtkode: the report at `\(report)` has no citation kurtkode can check. Write each claim as a sentence with "
            + "its source's number after it, like \"Swift Testing shipped with Xcode 16 [1].\", and list each source under "
            + "\"## References\" as `[1] URL \"passage copied word for word from that page\"`. Rewrite the report that way "
            + "with write_file, then reply.]"
    }

    /// The note the lead gets when the limit is reached.
    func wrapUpNote(spent: Double) -> String {
        String(format: "[kurtkode: this research run reached its spending limit of $%.2f (it has spent $%.2f). ", limit, spent)
            + "The searchers have stopped, and web_search, web_fetch and task won't run any more. Write the report to `\(report)` "
            + "now with write_file, from the findings you have, and say at its top that it was cut short at the limit. "
            + "You have \(Self.wrapUpReplies) replies left.]"
    }

    // MARK: Finishing

    /// What a research run left.
    public struct Outcome: Sendable {
        /// The report, when the lead wrote one.
        public var report: URL?
        public var citations: CitationCheck.Report?
        public var cutShort: Bool
        /// One paragraph for the user.
        public var text: String

        /// For `kurtkode research`: 0, a report whose citations all held up; 1, a report with problems or cut short;
        /// 2, no report.
        public var exitCode: Int32 {
            guard report != nil else { return 2 }
            return !cutShort && (citations?.results.allSatisfy(\.isGood) ?? false) ? 0 : 1
        }
    }

    /// After the run: marks a report cut short at the limit, then checks its citations (U2c) with `judge`, which writes
    /// the results into it.
    public func finish(root: URL, stop: AgentStop?, judge: SubagentModel?, costs: CostSink?, limits: TurnLimits,
                       fetcher: any CitationCheck.Fetcher = CitationCheck.WebFetcher(),
                       progress: @escaping @Sendable (String) async -> Void = { _ in }) async -> Outcome {
        let file = root.appending(path: report)
        let cutShort = state.limitReached || stop == .costLimit
        guard var text = try? String(contentsOf: file, encoding: .utf8) else {
            let why: String
            switch stop {
            case .costLimit?: why = "it stopped at a spending limit first"
            case .cancelled?: why = "it was stopped"
            case .stepLimit?: why = "it stopped at the step limit first"
            case .denied?: why = "an action was denied"
            default: why = "the model didn't write it"
            }
            return Outcome(report: nil, citations: nil, cutShort: cutShort,
                           text: "The research run ended without a report at \(report): \(why).")
        }
        if cutShort, !text.contains(Self.cutShortMark) {
            text = Self.markingCutShort(text, limit: limit)
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
        var outcome = Outcome(report: file, citations: nil, cutShort: cutShort, text: "")
        do {
            let checked = try await CitationCheck.check(file: file, fetcher: fetcher, judge: judge, costs: costs, limits: limits,
                                                        progress: progress)
            outcome.citations = checked
            let bad = checked.results.filter { !$0.isGood }.count
            outcome.text = "Research report: \(report)" + (cutShort ? " (cut short at the limit)" : "") + ". Citation check: "
                + (checked.results.isEmpty ? "no citations found." : checked.summary
                   + (bad == 0 ? "." : "; \(bad) claim\(bad == 1 ? " is" : "s are") marked in the report."))
        } catch {
            outcome.text = "Research report: \(report)" + (cutShort ? " (cut short at the limit)" : "")
                + ". Its citations couldn't be checked: \(error.localizedDescription)"
        }
        return outcome
    }

    /// The report with the cut-short line under its title (or at its top when it has none).
    static func markingCutShort(_ text: String, limit: Double) -> String {
        let line = Self.cutShortMark + (limit > 0 ? String(format: " this research run reached its $%.2f spending limit", limit)
                                                   : " this research run reached a spending limit")
            + ", so its searches stopped early and this report is written from what they had found."
        var lines = text.components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("# ") {
            lines.insert(contentsOf: ["", line], at: 1)
        } else {
            lines.insert(contentsOf: [line, ""], at: 0)
        }
        return lines.joined(separator: "\n")
    }
}

extension AgentDefinition {
    /// A research run's searcher (U2). Built in, so every session's task tool lists it the same way.
    public static let searcher: AgentDefinition = {
        var a = AgentDefinition(
            name: "searcher",
            description: "Searches the web for one research question and reports claims, each with its page's address and a quoted passage.",
            instructions: """
                Answer one research question from the web. Search with web_search, then read the most promising pages \
                with web_fetch: a search result's snippet isn't enough to quote. Prefer primary sources (official \
                documentation, the original paper or announcement, standards, the publisher's own page). Stop when the \
                question is answered, or after about eight searches.

                Report each finding as:
                - claim: one sentence of what the page says
                  url: the page's address, exactly as you fetched it
                  quote: "a passage copied word for word from that page that supports the claim"
                Then a line "Not found:" with what you looked for and didn't find. Report only what pages you fetched \
                say; never make up an address or a quote.
                """,
            tools: [WebSearchTool.toolName, WebFetchTool.toolName, "read_file"])
        // On the session's model, not the pool's cheaper tiers (cost work is set aside); a subagent model chosen in
        // Settings still applies.
        a.poolRouted = false
        return a
    }()
}
