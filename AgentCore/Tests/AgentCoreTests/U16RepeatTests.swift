import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

private func u16Settings() throws -> AppSettings {
    let support = FileManager.default.temporaryDirectory.appending(path: "kk-u16s-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    let mock = Endpoint(name: "Mock", kind: .openai, baseURL: URL(string: "http://mock.invalid/v1")!)
    try EndpointStore(fileURL: support.appending(path: "endpoints.json")).save([mock])
    let defaults = try #require(UserDefaults(suiteName: "kk-u16-tests-\(UUID().uuidString.prefix(8))"))
    defaults.set(mock.id.uuidString, forKey: "defaultEndpointID")
    defaults.set("test-model", forKey: "defaultModel")
    defaults.set(SkillRouting.off.rawValue, forKey: RunSettings.Key.skillRouting)
    return AppSettings(support: support, defaults: defaults, environment: [:])
}

/// U16: /goal and /loop (limits over all their runs, a dollar limit required, D5), and scheduled runs (launchd).
@Suite struct U16RepeatTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func result(_ stop: AgentStop?, steps: Int = 2, tools: Int = 1, reply: String = "Working on it.", spent: Double = 0,
                        note: String? = nil) -> RepeatRun.RunResult {
        RepeatRun.RunResult(stop: stop, steps: steps, toolCalls: tools, reply: reply, sessionSpent: spent, limitNote: note)
    }

    // MARK: Starting one

    @Test func aDollarLimitIsRequiredAndFlagsGoAnywhere() throws {
        // D5: no --limit, no goal and no loop.
        #expect(RepeatRun.goal("fix the tests", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("fix the tests", spentBefore: 0).refusal?.contains("--limit") == true)
        #expect(RepeatRun.loop("5m check the build", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit 0 fix it", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit -1 fix it", spentBefore: 0).run == nil)

        let g = try #require(RepeatRun.goal("fix the failing tests --limit $2.50 --steps 40 --time 1h30m --check \"swift test --filter Foo\"",
                                            spentBefore: 1.25).run)
        #expect(g.kind == .goal(objective: "fix the failing tests", check: "swift test --filter Foo"))
        #expect(g.limits == .init(dollars: 2.5, steps: 40, seconds: 5400))
        #expect(g.spentBefore == 1.25 && g.spent == 0 && g.dollarsLeft == 2.5)
        #expect(try #require(RepeatRun.goal("--limit=1 --steps=3 tidy up", spentBefore: 0).run).limits == .init(dollars: 1, steps: 3))

        let l = try #require(RepeatRun.loop("10m --limit 1 --times 3 check the build", spentBefore: 0).run)
        #expect(l.kind == .loop(prompt: "check the build", every: 600, times: 3))
        let back = try #require(RepeatRun.loop("--limit 1 summarize the log", spentBefore: 0).run)
        #expect(back.kind == .loop(prompt: "summarize the log", every: nil, times: nil))
        // Wrong or misplaced values.
        #expect(RepeatRun.loop("30s --limit 1 x", spentBefore: 0).refusal?.contains("at least a minute") == true)
        #expect(RepeatRun.loop("--limit 1 --check make x", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit 1 --times 2 x", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit 1 --time soon x", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit 1 --steps", spentBefore: 0).run == nil)
        #expect(RepeatRun.goal("--limit 1", spentBefore: 0).refusal?.contains("Say what") == true)
    }

    @Test func durations() {
        #expect(RepeatRun.duration("90s") == 90 && RepeatRun.duration("30m") == 1800 && RepeatRun.duration("2h") == 7200)
        #expect(RepeatRun.duration("1h30m") == 5400 && RepeatRun.duration("1d") == 86400 && RepeatRun.duration("1.5h") == 5400)
        for bad in ["", "m", "30", "30x", "h1", "-5m"] { #expect(RepeatRun.duration(bad) == nil, "\(bad)") }
        #expect(RepeatRun.durationText(45) == "45s" && RepeatRun.durationText(1800) == "30m" && RepeatRun.durationText(5400) == "1h30m")
        #expect(RepeatRun.durationText(7200) == "2h" && RepeatRun.durationText(90) == "1m30s")
    }

    @Test func theGoalsFirstMessageSaysHowToEndIt() throws {
        let g = try #require(RepeatRun.goal("--limit 2 --check 'make test' get make test passing", spentBefore: 0).run)
        #expect(g.firstPrompt.hasPrefix("Work toward this goal until it is done: get make test passing"))
        #expect(g.firstPrompt.contains(RepeatRun.metMarker) && g.firstPrompt.contains(RepeatRun.blockedMarker))
        #expect(g.firstPrompt.contains("$2.00") && g.firstPrompt.contains("`make test` exits with status 0"))
        // A loop's runs are sent its prompt as it is.
        #expect(try #require(RepeatRun.loop("--limit 1 check the build", spentBefore: 0).run).firstPrompt == "check the build")
    }

    // MARK: What comes after a run

    @Test func aGoalEndsWhenTheAgentSaysItsMetOrBlocked() throws {
        let g = try #require(RepeatRun.goal("--limit 2 fix it", spentBefore: 0, now: t0).run)
        guard case .send(let next, 0) = g.next(after: result(.completed, spent: 0.10), now: t0) else { Issue.record("not continued"); return }
        #expect(next.hasPrefix("Continue toward the goal: fix it") && next.contains("Run 2") && next.contains("$1.90"))
        #expect(g.next(after: result(.completed, reply: "All fixed and the tests pass.\n\n**GOAL MET**", spent: 0.2), now: t0)
                == .finished("The goal is met, the agent says, after 2 runs."))
        #expect(g.met && g.isOver && abs(g.spent - 0.2) < 1e-9 && g.steps == 4)

        let b = try #require(RepeatRun.goal("--limit 2 deploy", spentBefore: 0).run)
        #expect(b.next(after: result(.completed, reply: "I need the deploy key.\nGOAL BLOCKED: no deploy key in the environment"))
                == .finished("The agent is blocked: no deploy key in the environment"))
        #expect(!b.met)
        // The marker only counts at the end, on a line of its own.
        #expect(RepeatRun.says("GOAL MET", in: "When it's done I'll say GOAL MET.\nStill working.") == nil)
        #expect(RepeatRun.says("GOAL MET", in: "done\n`GOAL MET`") == "")
    }

    @Test func withACheckTheCheckDecides() throws {
        let g = try #require(RepeatRun.goal("--limit 2 --check 'make test' fix it", spentBefore: 0).run)
        #expect(g.needsCheck(.completed) == "make test" && g.needsCheck(.stepLimit) == "make test")
        #expect(g.needsCheck(.cancelled) == nil && g.needsCheck(.costLimit) == nil)
        // The agent's word isn't enough: the failing check's output goes into the next message.
        let failed = RepeatRun.CheckResult(passed: false, output: "FAIL: testParse (expected 3, got 4)", exitCode: 1)
        guard case .send(let next, _) = g.next(after: result(.completed, reply: "GOAL MET"), check: failed) else { Issue.record("ended"); return }
        #expect(next.contains("The check failed (exit 1)") && next.contains("expected 3, got 4"))
        #expect(g.next(after: result(.completed), check: .init(passed: true, output: "ok", exitCode: 0))
                == .finished("The goal is met: `make test` passed after 2 runs."))
        #expect(g.met)
        #expect(RepeatRun.goal("--limit 2 fix", spentBefore: 0).run?.needsCheck(.completed) == nil)
    }

    @Test func theLimitsAreOverAllItsRuns() throws {
        // Dollars: the session's spending since it started (spent before doesn't count).
        let d = try #require(RepeatRun.goal("--limit 1 x", spentBefore: 5, now: t0).run)
        #expect(d.next(after: result(.completed, spent: 5.6), now: t0) != .finished(""))
        #expect(abs(d.dollarsLeft - 0.4) < 1e-9)
        #expect(d.next(after: result(.completed, spent: 6.05), now: t0) == .finished("Stopped at its limit of $1.00 (spent $1.05) after 2 runs."))
        // The goal's dollars were the run's limit: stopped there.
        let c = try #require(RepeatRun.goal("--limit 1 x", spentBefore: 0).run)
        #expect(c.next(after: result(.costLimit, spent: 1.01)) == .finished("Stopped at its limit of $1.00 (spent $1.01) after 1 run."))
        // Another limit (the day's) reached first: said as the meter says it.
        let day = try #require(RepeatRun.goal("--limit 5 x", spentBefore: 0).run)
        #expect(day.next(after: result(.costLimit, spent: 0.3, note: "the daily limit of $10.00: all sessions have spent $10.01 today"))
                == .finished("Stopped at the daily limit of $10.00: all sessions have spent $10.01 today."))
        // Steps.
        let s = try #require(RepeatRun.goal("--limit 1 --steps 5 x", spentBefore: 0).run)
        #expect(s.stepsLeft == 5)
        _ = s.next(after: result(.stepLimit, steps: 3))
        #expect(s.stepsLeft == 2)
        #expect(s.next(after: result(.stepLimit, steps: 2)) == .finished("Stopped at its limit of 5 steps after 2 runs."))
        // Time: a run stopped at the deadline, or one that ends after it.
        let w = try #require(RepeatRun.goal("--limit 1 --time 10m x", spentBefore: 0, now: t0).run)
        #expect(w.deadline == t0.addingTimeInterval(600))
        #expect(w.next(after: result(.cancelled), now: t0.addingTimeInterval(601)) == .finished("Stopped at its time limit of 10m after 1 run."))
        let w2 = try #require(RepeatRun.goal("--limit 1 --time 10m x", spentBefore: 0, now: t0).run)
        #expect(w2.next(after: result(.completed), now: t0.addingTimeInterval(700)) == .finished("Stopped at its time limit of 10m after 1 run."))
    }

    @Test func stopsDenialsAndErrorsEndIt() throws {
        let cases: [(AgentStop, String)] = [(.cancelled, "Stopped."), (.denied, "Stopped: an action was denied"),
                                            (.turnStopped(.timedOut), "Stopped: a model turn ended early")]
        for (stop, why) in cases {
            let g = try #require(RepeatRun.goal("--limit 1 x", spentBefore: 0).run)
            guard case .finished(let text) = g.next(after: result(stop)) else { Issue.record("\(stop)"); continue }
            #expect(text.hasPrefix(why), "\(text)")
        }
        // The user's stop between runs: the next decision is the end.
        let g = try #require(RepeatRun.goal("--limit 1 x", spentBefore: 0).run)
        g.stop()
        #expect(g.next(after: result(.completed)) == .finished("Stopped."))
        // Replies that do nothing twice in a row: it may be asking something; stop.
        let q = try #require(RepeatRun.goal("--limit 1 x", spentBefore: 0).run)
        guard case .send = q.next(after: result(.completed, tools: 0, reply: "Which file do you mean?")) else { Issue.record("stopped early"); return }
        guard case .finished(let why) = q.next(after: result(.completed, tools: 0, reply: "Which file?")) else { Issue.record("went on"); return }
        #expect(why.contains("twice without doing anything"))
        #expect(q.endLine(why).hasSuffix("Spent $0.00 over 2 runs, 4 steps."))
    }

    @Test func aLoopRunsItsPromptOnItsClock() throws {
        let l = try #require(RepeatRun.loop("10m --limit 1 --times 3 check the build", spentBefore: 0, now: t0).run)
        l.runStarting(now: t0)
        // Ended 4 minutes in: the next starts 10 minutes after this one started.
        #expect(l.next(after: result(.completed), now: t0.addingTimeInterval(240)) == .send("check the build", after: 360))
        l.runStarting(now: t0.addingTimeInterval(600))
        // A run longer than the interval: the next starts at once.
        #expect(l.next(after: result(.completed), now: t0.addingTimeInterval(1500)) == .send("check the build", after: 0))
        #expect(l.next(after: result(.completed), now: t0.addingTimeInterval(1600)) == .finished("Done: ran 3 runs."))
        #expect(l.met)
        // Its time limit falls before the next run: it ends now rather than wait.
        let t = try #require(RepeatRun.loop("1h --limit 1 --time 90m ping", spentBefore: 0, now: t0).run)
        t.runStarting(now: t0)
        #expect(t.next(after: result(.completed), now: t0.addingTimeInterval(60)) == .send("ping", after: 3540))
        t.runStarting(now: t0.addingTimeInterval(3600))
        #expect(t.next(after: result(.completed), now: t0.addingTimeInterval(3700)) == .finished("Stopped at its time limit of 1h30m after 2 runs."))
        // A loop doesn't look for markers.
        let m = try #require(RepeatRun.loop("--limit 1 x", spentBefore: 0).run)
        #expect(m.next(after: result(.completed, reply: "GOAL MET")) == .send("x", after: 0))
    }

    @Test func itsStatus() throws {
        let g = try #require(RepeatRun.goal("--limit 2 --steps 50 --time 30m x", spentBefore: 1, now: t0).run)
        _ = g.next(after: result(.completed, steps: 14, spent: 1.42), now: t0)
        #expect(g.status(now: t0.addingTimeInterval(240)) == "goal · run 2 · $0.42 of $2.00 · 14 of 50 steps · 4m of 30m")
        #expect(g.shortStatus == "goal · run 2 · $0.42/$2.00")
        let l = try #require(RepeatRun.loop("5m --limit 1 --times 4 x", spentBefore: 0).run)
        #expect(l.status().hasPrefix("loop every 5m · run 1 of 4 · $0.00 of $1.00"))
        #expect(l.summary == "Loop (every 5m, 4 times, $1.00): x")
        var status = StatusInfo()
        status.model = "m"
        status.mode = "Ask"
        status.repeating = g.status(now: t0)
        #expect(status.line(style: TerminalStyle(on: false)).contains("goal · run 2"))
    }

    // MARK: Each run's limits

    @Test func eachRunGetsWhatIsLeft() throws {
        let ws = try makeProject()
        var settings = RunSettings()
        settings.runCostLimit = 5
        settings.sessionCostLimit = 20
        let session = Session(header: SessionHeader(endpointID: UUID(), model: "m", workspace: ws.root.path), messages: [], model: "m")
        func setup() -> SessionRun {
            SessionRun(session: session, store: SessionStore(root: FileManager.default.temporaryDirectory.appending(path: "kk-s")),
                       settings: settings, profile: ModelProfile(endpointID: UUID(), model: "m"), endpointID: UUID(),
                       mode: .ask, rules: [], tools: AllTools.all, workspace: ws, shell: ShellState(cwd: ws.root),
                       contextLimit: nil, sandbox: nil, turn: TurnKey(UUID()),
                       checkpoints: CheckpointStore(directory: FileManager.default.temporaryDirectory.appending(path: "kk-c")),
                       approve: { _ in .allow }, hooks: nil, subagentModel: nil, maxSteps: 30)
        }
        let g = try #require(RepeatRun.goal("--limit 2 --steps 12 x", spentBefore: 0).run)
        var run = setup()
        run.repeating(g)
        #expect(run.config.costMeter?.runLimit == 2 && run.config.costMeter?.sessionLimit == 20)
        #expect(run.config.maxSteps == 12)
        _ = g.next(after: result(.stepLimit, steps: 10, spent: 1.5))
        run = setup()
        run.repeating(g)
        #expect(abs((run.config.costMeter?.runLimit ?? 0) - 0.5) < 1e-9)
        #expect(run.config.maxSteps == 2)
        // Without a step limit, the run's own.
        var plain = setup()
        plain.repeating(try #require(RepeatRun.goal("--limit 2 x", spentBefore: 0).run))
        #expect(plain.config.maxSteps == 30)
    }

    /// The CLI's driver, as main.swift runs it, on a recorded server: the goal's runs go on until the agent says it's met,
    /// each capped at the steps left; the check command runs between them.
    @Test func aGoalThroughTheCommandLineSession() async throws {
        let settings = try u16Settings()
        let ws = try makeProject()
        let (client, host) = MockServer.client(.init(turns: [
            SSE.toolCall("c1", "list_dir", #"{"path":"."}"#),
            SSE.content("Listed the files; more to do."),
            SSE.toolCall("c2", "read_file", #"{"path":"README.md"}"#),
            SSE.content("Read it. Done.\n\nGOAL MET"),
        ]))
        var options = CLIOptions()
        options.printMode = true
        options.mcp = false
        let session = try await CLISession(settings: settings, workspace: ws.root, options: options) { _, _ in client }
        let g = try #require(RepeatRun.goal("--limit 1 --steps 10 --check 'test -f README.md' look around", spentBefore: await session.spentSoFar()).run)
        session.repeating = g
        var prompt = g.firstPrompt
        var checks = 0
        loop: while true {
            let from = session.session.messages.count
            let stop = try await session.send(prompt)
            #expect(session.lastMeter?.runLimit == 1)
            let r = RepeatRun.RunResult(session: session.session, from: from, stop: stop, sessionSpent: await session.spentSoFar())
            var check: RepeatRun.CheckResult?
            if let command = g.needsCheck(stop) {
                check = await session.runCheck(command)
                checks += 1
            }
            switch g.next(after: r, check: check) {
            case .send(let text, _): prompt = text
            case .finished(let why):
                #expect(why == "The goal is met: `test -f README.md` passed after 1 run.")
                break loop
            }
        }
        #expect(checks == 1 && g.met && g.steps == 2)
        // The check passed after the first run, so the second turn pair was never asked for.
        #expect(MockServer.requestBodies(host).count == 2)
        let first = try #require(session.session.messages.first { $0.role == .user && $0.content.hasPrefix("Work toward") })
        #expect(first.content.contains("look around"))
        // The check's run isn't in the conversation.
        #expect(!session.session.messages.contains { $0.userCommand != nil })
    }

    // MARK: Scheduled runs

    private func tempHome() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "kk-u16-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var list: [[String]] = []
        var status: Int32 = 0
        var launchctl: Launchctl {
            Launchctl { args in self.lock.withLock { self.list.append(args); return (self.status, self.status == 0 ? "" : "Bootstrap failed: 5") } }
        }
        var all: [[String]] { lock.withLock { list } }
    }

    @Test func scheduleArguments() throws {
        let folder = try makeProject().root.path
        func add(_ s: String, model: String? = "lmstudio:qwen", mode: String? = "edits") throws -> Schedule {
            try Schedules.parseAdd(Schedules.words(s), folder: folder, model: model, mode: mode, program: "/x/kurtkode", environment: ["PATH": "/usr/bin:/bin"])
        }
        let s = try add("nightly --at 02:30 --on mon,wed,fri --limit 1.5 --steps 40 --time 20m \"run the tests and fix what fails\"")
        #expect(s.when == .at(hour: 2, minute: 30, weekdays: [1, 3, 5]) && s.limit == 1.5 && s.steps == 40 && s.time == 1200)
        #expect(s.prompt == "run the tests and fix what fails" && s.model == "lmstudio:qwen" && s.mode == "edits")
        #expect(s.arguments == ["/x/kurtkode", "-p", "--notify", "-C", folder, "--limit", "1.5", "--max-steps", "40", "--time", "20m",
                                "-m", "lmstudio:qwen", "--mode", "edits", "--", "run the tests and fix what fails"])
        #expect(s.whenText == "at 02:30 on mon, wed, fri")
        let e = try add("hourly --every 1h --limit 2 -m other:model --mode auto check the build")
        #expect(e.when == .every(3600) && e.prompt == "check the build" && e.model == "other:model" && e.mode == "auto")
        // D5: no limit, no schedule; a /goal prompt carries its own.
        #expect(throws: (any Error).self) { try add("x --every 1h do it") }
        let g = try add("fixer --every 1d \"/goal --limit 3 --check 'make test' get make test passing\"")
        #expect(g.limit == nil && g.prompt.hasPrefix("/goal --limit 3"))
        #expect(!g.arguments.contains("--limit") || g.arguments.firstIndex(of: "--limit")! > g.arguments.firstIndex(of: "--")!)
        #expect(throws: (any Error).self) { try add("fixer --every 1d --limit 1 \"/goal --limit 3 get it passing\"") }
        #expect(throws: (any Error).self) { try add("fixer --every 1d \"/goal get it passing\"") }
        // Other mistakes.
        for bad in ["--every 1h --limit 1 x", "bad/name --every 1h --limit 1 x", "x --limit 1 do", "x --every 30s --limit 1 do",
                    "x --every 1h --at 09:00 --limit 1 do", "x --at 25:00 --limit 1 do", "x --at 09:00 --on someday --limit 1 do",
                    "x --every 1h --on mon --limit 1 do", "x --every 1h --limit 1", "x --every 1h --limit 1 --mode sneaky do",
                    "x --every 1h --limit 1 --frobnicate do", "x --every 1h --limit 1 -C /no/such/folder do"] {
            #expect(throws: (any Error).self, "\(bad)") { try add(bad) }
        }
    }

    @Test func schedulesAreLaunchdPlists() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try makeProject().root.path
        let calls = Calls()
        let s = try Schedules.parseAdd(Schedules.words("nightly --at 02:30 --limit 1 --mode edits \"tidy the README\""), folder: folder,
                                       model: "lmstudio:qwen", mode: nil, program: "/x/kurtkode",
                                       environment: ["PATH": "/opt/bin:/usr/bin"])
        try Schedules.add(s, home: home, launchctl: calls.launchctl)
        let url = Schedules.plistURL("nightly", home: home)
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "org.mlcommons.kurt.kurtkode.schedule.nightly")
        #expect(plist["ProgramArguments"] as? [String] == s.arguments)
        #expect(plist["WorkingDirectory"] as? String == folder)
        #expect((plist["StartCalendarInterval"] as? [String: Int]) == ["Hour": 2, "Minute": 30])
        #expect((plist["EnvironmentVariables"] as? [String: String]) == ["PATH": "/opt/bin:/usr/bin"])
        #expect(plist["StandardOutPath"] as? String == Schedules.logURL("nightly", home: home).path)
        #expect(calls.all == [["bootstrap", Launchctl.domain, url.path]])
        // Listed back from the plist, the same.
        #expect(Schedules.list(home: home) == [s])
        // Weekdays: one calendar entry each.
        let w = try Schedules.parseAdd(Schedules.words("weekly --at 9:05 --on fri,mon --limit 1 x"), folder: folder, model: nil, mode: nil,
                                       program: "/x/kurtkode", environment: [:])
        try Schedules.add(w, home: home, launchctl: calls.launchctl)
        #expect(Schedules.list(home: home).map(\.name) == ["nightly", "weekly"])
        #expect(Schedules.list(home: home).last == w)
        // Replacing one unloads the old job first.
        try Schedules.add(s, home: home, launchctl: calls.launchctl)
        #expect(calls.all.suffix(2) == [["bootout", Launchctl.domain + "/" + s.label], ["bootstrap", Launchctl.domain, url.path]])
        // Run now, remove.
        try Schedules.runNow("nightly", home: home, launchctl: calls.launchctl)
        #expect(calls.all.last == ["kickstart", Launchctl.domain + "/" + s.label])
        try Schedules.remove("nightly", home: home, launchctl: calls.launchctl)
        #expect(!FileManager.default.fileExists(atPath: url.path) && calls.all.last == ["bootout", Launchctl.domain + "/" + s.label])
        #expect(throws: (any Error).self) { try Schedules.remove("nightly", home: home, launchctl: calls.launchctl) }
        // launchctl refusing: no plist left behind.
        calls.status = 5
        #expect(throws: (any Error).self) { try Schedules.add(s, home: home, launchctl: calls.launchctl) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // Other plists in the folder aren't schedules.
        try Data("<plist/>".utf8).write(to: Schedules.agentsDirectory(home: home).appending(path: "com.example.other.plist"))
        #expect(Schedules.list(home: home).map(\.name) == ["weekly"])
    }

    @Test func theScheduleCommand() throws {
        let home = tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try makeProject().root.path
        let calls = Calls()
        func run(_ s: String, program: String? = "/x/kurtkode") -> (text: String, ok: Bool) {
            Schedules.command(Schedules.words(s), folder: folder, model: "lmstudio:qwen", mode: "ask", program: program, home: home,
                              launchctl: calls.launchctl)
        }
        #expect(run("").text.hasPrefix("No schedules."))
        #expect(run("add x --every 1h --limit 1 hi", program: nil).text.contains("make install-cli"))
        let added = run("add hourly --every 1h --limit 1 \"check the build\"")
        #expect(added.ok && added.text.hasPrefix("Scheduled hourly: every 1h in ") && added.text.contains("ask mode"))
        #expect(run("list").text.contains("hourly: every 1h") && run("list").text.contains("on lmstudio:qwen, ask mode: check the build"))
        #expect(run("run hourly").ok && run("log hourly").text.contains("hasn't written a log"))
        #expect(!run("add y --every 1h hi").ok)
        #expect(!run("frob").ok && run("help").text.contains("schedule add NAME"))
        #expect(run("remove hourly").ok && run("list").text.hasPrefix("No schedules."))
    }

    /// The GitHub Action's endpoint: a key from the environment at each run, nothing asked or saved.
    @Test func anEndpointWhoseKeyComesFromTheEnvironment() async throws {
        let settings = try u16Settings()
        final class Out: @unchecked Sendable { var text = "" }
        let out = Out()
        let code = await SetupCommands.run(["endpoint", "add", "ci", "https://openrouter.ai/api/v1", "--key-from-env"], settings: settings,
                                           readKey: { _ in Issue.record("asked for a key"); return nil },
                                           saveKey: { _, _ in Issue.record("saved a key") }) { out.text += $0 }
        #expect(code == 0 && out.text.contains("Its key comes from KURTKODE_API_KEY_CI."))
        let ci = try #require(EndpointStore(fileURL: settings.support.appending(path: "endpoints.json")).load().first { $0.name == "ci" })
        #expect(ci.usesAPIKey)
        let env = AppSettings(support: settings.support, defaults: settings.defaults, environment: ["KURTKODE_API_KEY_CI": "sk-test",
                                                                                                   "KURTKODE_NO_KEYCHAIN": "1"])
        #expect(env.apiKey(for: ci) == "sk-test")
    }

    @Test func theCommandLinesOptionsAndNotice() throws {
        let o = try CLIOptions.parse(["-p", "--limit", "$1.5", "--time", "20m", "--notify", "hi"])
        #expect(o.costLimit == 1.5 && o.timeLimit == 1200 && o.notify && o.prompt == "hi")
        #expect(throws: (any Error).self) { try CLIOptions.parse(["--limit", "0", "-p", "hi"]) }
        #expect(throws: (any Error).self) { try CLIOptions.parse(["--time", "later", "-p", "hi"]) }
        // AppleScript quoting: quotes and backslashes can't end the string early.
        // A schedule takes PATH and the test switches from the environment, never a key.
        #expect(Schedules.environment(["PATH": "/bin", "CFFIXED_USER_HOME": "/tmp/h", "KURTKODE_NO_KEYCHAIN": "1", "ANTHROPIC_API_KEY": "sk",
                                       "KURTKODE_API_KEY_X": "k", "HOME": "/Users/x"])
                == ["PATH": "/bin", "CFFIXED_USER_HOME": "/tmp/h", "KURTKODE_NO_KEYCHAIN": "1"])
        #expect(DesktopNotice.script(title: "kurtkode · x", body: "Stopped at \"its\" limit \\ now\nok")
                == #"display notification "Stopped at \"its\" limit \\ now ok" with title "kurtkode · x""#)
        // The commands are listed, and a user's own command of the same name wins.
        let names = Set(SlashCommands.builtIns.map(\.name))
        #expect(names.isSuperset(of: ["goal", "loop", "schedule"]))
        #expect(SlashCommands.yielding.isSuperset(of: ["goal", "loop", "schedule"]))
    }
}
