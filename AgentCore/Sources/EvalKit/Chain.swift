import AgentCore
import Foundation
import KurtkodeCLI

/// One task of a chain (I8_ROUTING_PLAN.md "Measurement"): its gold, how its run ended, and what it cost, by model.
public struct ChainStep: Codable, Sendable {
    public var task: String
    public var gold: CheckResult
    public var stop: String
    public var steps: Int
    public var requests: Int
    public var seconds: Double
    public var listPrice: Double
    /// List price and requests by the model that answered (the main model and the worker).
    public var listPriceByModel: [String: Double]
    public var requestsByModel: [String: Int]
    public var workerSteps: Int?
    public var escalations: Int?
    /// The prompt of the task's first request: the context the earlier tasks left.
    public var promptAtStart: Int
    public var peakPrompt: Int
    public var compactions: Int
    public var report: String
    /// The task's change from its snapshot (cut at 200 KB).
    public var diff: String
    /// The task could not run (setup, a thrown error); not a model failure.
    public var infra: String?
}

/// A chain: one CLI session that does several bank tasks from one repository in a row, each on that task's snapshot,
/// so the context carries every earlier task (the long sessions step routing is for).
public struct ChainRun: Codable, Sendable {
    public var chain: String
    public var trial: Int
    public var main: String
    public var worker: String?
    public var routing: String
    public var commit: String
    public var steps: [ChainStep]
    public var infra: String?
    public var transcript: [ChatMessage]
    public var recordedAt = Date()

    public var passed: Int { steps.filter(\.gold.passed).count }
    public var listPrice: Double { steps.map(\.listPrice).reduce(0, +) }
}

public enum Chain {
    /// A data folder for chain sessions: the user's endpoints and nothing else of theirs (no profiles, pool, MCP servers
    /// or approvals). Sessions land here, not in the app's folder.
    public static func makeSupport(at dir: URL, userSupport: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: userSupport.appending(path: "endpoints.json"), to: dir.appending(path: "endpoints.json"))
    }

    /// Runs `tasks` in order in one CLI session on `main` (and `main.worker` by `main.routing`). Before each task the
    /// project folder is emptied (its git history and `.kurtkode/` kept) and that task's snapshot laid in and committed,
    /// as a user who pulls before the next task; each task gets its own gold.
    public static func run(_ tasks: [BankTask], name: String, main: ModelTarget, trial: Int, support: URL, commit: String,
                           contextLength: Int, maxTokens: Int, log: @escaping @Sendable (String) -> Void = { _ in }) async -> ChainRun {
        let dir = FileManager.default.temporaryDirectory.appending(path: "kk-chain-\(name)-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        var out = ChainRun(chain: name, trial: trial, main: main.label, worker: main.worker.map { "\($0.endpoint.name):\($0.model)" },
                           routing: main.routing.rawValue, commit: commit, steps: [], transcript: [])
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            out.infra = "no project folder: \(error)"
            return out
        }

        let suite = "kurtkode-eval-chain-\(UUID().uuidString.prefix(8))"
        guard let defaults = UserDefaults(suiteName: suite) else { out.infra = "no defaults"; return out }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(maxTokens, forKey: RunSettings.Key.maxTokens)
        defaults.set(tasks.map(\.maxSteps).max() ?? 50, forKey: RunSettings.Key.maxSteps)
        defaults.set(contextLength, forKey: RunSettings.Key.defaultContextLength)
        defaults.set(false, forKey: RunSettings.Key.escalationOffers)
        defaults.set(main.skills, forKey: RunSettings.Key.builtinSkills)
        var settings = AppSettings(support: support, defaults: defaults, environment: ["KURTKODE_NO_KEYCHAIN": "1"])
        var models = [(main.endpoint, main.model, main.profile.providers)]
        if let w = main.worker { models.append((w.endpoint, w.model, nil)) }
        for (e, m, providers) in models {
            var p = ModelProfile.defaults(endpointID: e.id, model: m)
            p.contextLength = contextLength
            p.maxOutputTokens = maxTokens
            p.providers = providers
            settings.profiles[p.key] = p
        }
        var options = CLIOptions()
        options.model = main.endpoint.name + ":" + main.model
        options.mode = .fullAuto
        options.maxSteps = tasks.map(\.maxSteps).max()
        options.mcp = false
        options.subagents = false
        options.builtinSkills = main.skills
        options.worker = main.worker.map { $0.endpoint.name + ":" + $0.model }
        options.routing = main.worker == nil ? nil : main.routing
        // Each model's own key: the eval read them once, so the session reads no Keychain.
        let keys = Dictionary([(main.endpoint.id, main.apiKey)] + (main.worker.map { [($0.endpoint.id, $0.apiKey)] } ?? []),
                              uniquingKeysWith: { a, b in a ?? b })
        let recorder = Recorder()
        let cli: CLISession
        do {
            cli = try await CLISession(settings: settings, workspace: dir, options: options,
                                       makeClient: { e, _ in ChatClient(endpoint: e, apiKey: keys[e.id] ?? main.apiKey) })
        } catch {
            out.infra = "session setup failed: \(error)"
            return out
        }
        cli.approve = { _ in .allow }
        cli.interactive = false
        cli.onEvent = { recorder.record($0, log: log) }

        for (i, task) in tasks.enumerated() {
            var step = ChainStep(task: task.id, gold: CheckResult(passed: false, score: 0, notes: []), stop: "none", steps: 0, requests: 0,
                                 seconds: 0, listPrice: 0, listPriceByModel: [:], requestsByModel: [:], promptAtStart: 0, peakPrompt: 0,
                                 compactions: 0, report: "", diff: "")
            let prompt: String
            do {
                prompt = try lay(task, in: dir)
            } catch {
                step.infra = "fixture setup failed: \(error)"
                out.steps.append(step)
                out.infra = step.infra
                break
            }
            let text = SubagentSetup.taskText(prompt, card: task.card)
            let before = cli.session.runs.last { $0.agent == "main" }?.id
            let start = Date()
            let work = Task { try await cli.send(i == 0 ? text : next + text) }
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(task.wallClock))
                if !Task.isCancelled { log("  wall-clock limit reached; stopping"); work.cancel() }
            }
            var failure: String?
            do { _ = try await work.value } catch { failure = "\(error)" }
            watchdog.cancel()
            step.seconds = Date().timeIntervalSince(start)
            let snapshot = recorder.snapshot()
            if let r = cli.session.runs.last(where: { $0.agent == "main" }), r.id != before {
                step.stop = r.outcome.stop
                step.steps = r.outcome.steps
                step.requests = r.totals.requests
                step.listPrice = r.totals.listPrice.total
                step.workerSteps = r.outcome.workerSteps
                step.escalations = r.outcome.escalations
                step.compactions = r.outcome.compactions
                let costs = snapshot.costs.filter { $0.run == r.id }
                for c in costs {
                    step.listPriceByModel[c.requestedModel, default: 0] += c.listPrice?.total ?? 0
                    step.requestsByModel[c.requestedModel, default: 0] += 1
                }
                let prompts = costs.sorted { $0.start < $1.start }.compactMap { $0.tokens?.promptTokens }
                step.promptAtStart = prompts.first ?? 0
                step.peakPrompt = prompts.max() ?? 0
            } else {
                step.infra = "the run recorded nothing" + (failure.map { ": " + $0 } ?? "")
            }
            step.report = snapshot.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            step.gold = TaskBank.gold(task, dir: dir, report: step.report, record: snapshot)
            step.diff = diff(dir)
            log("  \(name) #\(trial) \(task.id): \(step.gold.passed ? "PASS" : "FAIL") \(step.stop) \(step.steps) steps, "
                + "context \(step.promptAtStart / 1000)k→\(step.peakPrompt / 1000)k, $\(String(format: "%.4f", step.listPrice))"
                + (step.workerSteps.map { ", \($0) on the worker, \(step.escalations ?? 0) back" } ?? ""))
            out.steps.append(step)
        }
        out.transcript = recorder.snapshot().messages
        return out
    }

    /// What a later task's prompt starts with: the user pulled, so the folder is another commit and the earlier change
    /// is gone.
    static let next = "Next task. I've updated the project to another commit of the repository since the last one, "
        + "so your earlier changes aren't in it.\n\n"

    /// Empties `dir` but for `.git` and `.kurtkode`, builds `task`'s fixture there (a new commit on the same history),
    /// writes the project's test command for the session, and returns the task's prompt.
    static func lay(_ task: BankTask, in dir: URL) throws -> String {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: dir.path) where name != ".git" && name != ".kurtkode" {
            try fm.removeItem(at: dir.appending(path: name))
        }
        let prompt = try task.setUp(dir)
        // 11b: the project names its tests, so the session runs them after a run that changed files. Kept out of git's
        // view, so gold doesn't count the file as a change.
        if let verify = task.card.verify {
            let folder = dir.appending(path: ".kurtkode")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [TestSuite.key: verify]).write(to: folder.appending(path: "settings.json"))
            let exclude = dir.appending(path: ".git/info/exclude")
            let own = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
            if !own.contains(".kurtkode/") { try Data((own + "\n.kurtkode/\n").utf8).write(to: exclude) }
        }
        return prompt
    }

    static func diff(_ dir: URL) -> String {
        let d = shell("git -C \(q(dir.path)) add -A -N . 2>/dev/null; git -C \(q(dir.path)) diff --binary \(Fixtures.base(dir))").output
        return d.utf8.count > 200_000 ? String(decoding: Data(d.utf8.prefix(200_000)), as: UTF8.self) + "\n… (cut)" : d
    }
}
