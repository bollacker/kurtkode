import AgentCore
import AppKit
import Darwin
import Foundation
import KurtkodeCLI

// kurtkode: the agent in a terminal. See CLIOptions.usage.

setvbuf(stdout, nil, _IONBF, 0)
// A reader that goes away (`kurtkode -p … | head -3`) makes writes fail with EPIPE instead of killing the program on
// the spot: the renderer's writes then exit, so `atexit` stops running commands and MCP servers.
signal(SIGPIPE, SIG_IGN)

/// Messages to stderr, checked when it's a terminal (an MCP server's or an endpoint's error text can carry escapes).
let writeErr = Renderer.write(to: .standardError)
@Sendable func warn(_ message: String) { writeErr("kurtkode: \(message)\n") }

func fail(_ message: String, code: Int32 = 1) -> Never {
    warn(message)
    exit(code)
}

// kurtkode inspect | replay | export: the Debug window's views of a recorded session (no agent run).
// A subcommand after leading options (`kurtkode -C ~/proj inspect`) counts too: it isn't a prompt.
let rawArguments = CLIOptions.subcommandFirst(Array(CommandLine.arguments.dropFirst()), names: SetupCommands.names.union(DebugCommands.names).union(["acp"]))
    ?? Array(CommandLine.arguments.dropFirst())
// kurtkode acp …: the Agent Client Protocol agent on stdio, for editors (U17).
if rawArguments.first == "acp" {
    exit(await ACPMain.run(Array(rawArguments.dropFirst())))
}
// kurtkode schedule …: launchd jobs that run -p (U16).
if rawArguments.first == "schedule" {
    let program = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    let (text, ok) = Schedules.command(Array(rawArguments.dropFirst()), folder: FileManager.default.currentDirectoryPath, model: nil, mode: nil,
                                       program: program)
    print(text)
    exit(ok ? 0 : 1)
}
if let first = rawArguments.first, SetupCommands.names.contains(first) {
    exit(await SetupCommands.run(rawArguments, settings: AppSettings()) { Renderer.write(to: .standardOutput)($0) })
}
if let first = rawArguments.first, DebugCommands.names.contains(first) {
    var dir = FileManager.default.currentDirectoryPath
    if let i = rawArguments.firstIndex(where: { $0 == "-C" || $0 == "--cwd" }), i + 1 < rawArguments.count {
        dir = (rawArguments[i + 1] as NSString).expandingTildeInPath
    }
    exit(await DebugCommands.run(rawArguments, settings: AppSettings(), cwd: URL(fileURLWithPath: dir)) { Renderer.write(to: .standardOutput)($0) })
}

// kurtkode check-citations FILE [-m endpoint:model] [other options]: U2c without a session (the judge is -m's model, or the
// default one).
var citationFile: String?
var optionArguments = rawArguments
if optionArguments.first == "check-citations" {
    guard optionArguments.count >= 2, !optionArguments[1].hasPrefix("-") else { fail("usage: kurtkode check-citations FILE [-m endpoint:model]", code: 2) }
    citationFile = optionArguments[1]
    optionArguments.removeFirst(2)
}

// kurtkode research "QUESTION" [--limit DOLLARS] [other options]: U2 without the interactive screen.
var researchArguments: String?
if optionArguments.first == "research" {
    guard optionArguments.count >= 2, !optionArguments[1].hasPrefix("-") else { fail("usage: kurtkode research \"QUESTION\" [--limit DOLLARS]", code: 2) }
    var question = optionArguments[1]
    optionArguments.removeFirst(2)
    if let i = optionArguments.firstIndex(of: "--limit") {
        guard i + 1 < optionArguments.count else { fail("--limit needs an amount in dollars", code: 2) }
        question += " --limit " + optionArguments[i + 1]
        optionArguments.removeSubrange(i...(i + 1))
    }
    researchArguments = question
}

let options: CLIOptions
do { options = try CLIOptions.parse(optionArguments) }
catch { fail("\(error)", code: 2) }
if options.help { print(CLIOptions.usage); exit(0) }
if options.version { print("kurtkode 0.1"); exit(0) }

var startFolder = URL(fileURLWithPath: options.cwd.map { ($0 as NSString).expandingTildeInPath } ?? FileManager.default.currentDirectoryPath)
var isDir: ObjCBool = false
guard FileManager.default.fileExists(atPath: startFolder.path, isDirectory: &isDir), isDir.boolValue else { fail("\(startFolder.path) isn't a folder", code: 2) }
if let name = options.worktree {
    do { startFolder = URL(fileURLWithPath: try await GitRepo(root: startFolder).addWorktree(name: name).path, isDirectory: true) }
    catch { fail("couldn't make the worktree: \(error.localizedDescription)") }
}
let cwd = startFolder

var settings = AppSettings()
do { try settings.addLaunchEndpoints(options.extraEndpoints.map { Endpoint.launchOnly(name: $0.name, url: $0.url) }) }
catch { fail("\(error)", code: 2) }
let interactive = !options.printMode
let session: CLISession
do { session = try await CLISession(settings: settings, workspace: cwd, options: options) }
catch { fail("\(error)") }
if let citationFile {
    let file = citationFile.hasPrefix("/") || citationFile.hasPrefix("~") ? citationFile
        : FileManager.default.currentDirectoryPath + "/" + citationFile
    let (text, report) = await session.checkCitations(file) { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
    print(text)
    // 0: every citation verified or supported; 1: some aren't; 2: the check couldn't run.
    exit(report.map { $0.results.allSatisfy(\.isGood) ? 0 : 1 } ?? 2)
}

if options.listSessions {
    let list = (try? await session.sessions()) ?? []
    if list.isEmpty { print("No sessions in \(cwd.path).") }
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd HH:mm"
    for s in list { print(TerminalText.visible("\(s.id.uuidString.prefix(8).lowercased())  \(fmt.string(from: s.updatedAt))  \(s.messageCount) msgs  \(s.title)")) }
    exit(0)
}

/// Project files for @ completion, listed in the background (refreshed after each turn).
final class FileIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String] = []
    var all: [String] { lock.withLock { files } }
    func refresh(_ workspace: Workspace) { Task { let f = await workspace.files(limit: 20_000); lock.withLock { files = f } } }
}
let fileIndex = FileIndex()
fileIndex.refresh(session.workspace)
let useLiveScreen = interactive && !options.plain && TerminalUI.available
let historyFile = settings.support.appending(path: "cli-history.jsonl")
let commandNames = SlashCommands.all(workspace: cwd, builtinSkills: session.builtinSkills).map(\.name) + CLICommands.names
let editor = LineEditor(history: interactive ? InputHistory(fileURL: settings.support.appending(path: "cli-history.jsonl")) : nil,
                        completer: LineEditor.completions(commands: { commandNames + (session.hub?.promptCommands.map(\.name) ?? []) },
                                                          files: { fileIndex.all }))

/// The live screen, once it's started: output and questions go through it, so nothing lands in the middle of the frame.
final class Live: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TerminalUI?
    var ui: TerminalUI? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}
let live = Live()

let writeOut = Renderer.write(to: .standardOutput)

/// Output, wherever it's going now.
@Sendable func emit(_ text: String) {
    if let ui = live.ui { ui.put(text) } else { writeOut(text) }
}
/// `say`, by another name for where a local `say` hides it.
@Sendable func sayLine(_ text: String) { say(text) }
/// A message for the user, its lines broken between words at the terminal's width (a pipe gets them as they are).
@Sendable func say(_ text: String) {
    guard let width = Renderer.terminalColumns() else { emit(text + "\n"); return }
    let lines = text.components(separatedBy: "\n").flatMap { line in
        line.isEmpty ? [""] : TerminalText.wrap(line, width: width, continuation: String(line.prefix { $0 == " " }))
    }
    emit(lines.joined(separator: "\n") + "\n")
}

/// Reads an entry off the cooperative pool (reading blocks). Answers to questions aren't kept in the history.
@Sendable func ask(_ prompt: String, card: String = "", remember: Bool = false, choices: QuestionChoices? = nil) async -> String? {
    if let ui = live.ui { return await ui.ask(prompt, card: card, choices: choices) }
    if !card.isEmpty { emit(card) }
    return await withCheckedContinuation { cont in
        OwnThread.run { cont.resume(returning: editor.read(prompt: prompt, remember: remember)) }
    }
}

/// Whether a question or an approval is being read (Ctrl-C then ends the read, so the next line typed isn't taken
/// as its answer).
final class PromptReading: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    var isActive: Bool { lock.withLock { active > 0 } }
    func read(_ prompt: String, card: String = "", choices: QuestionChoices? = nil) async -> String? {
        lock.withLock { active += 1 }
        defer { lock.withLock { active -= 1 } }
        return await ask(prompt, card: card, choices: choices)
    }
}
let promptReading = PromptReading()

// MARK: Approvals at the terminal

let tty = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
@Sendable func bold(_ s: String) -> String { tty ? "\u{1B}[1m\(s)\u{1B}[0m" : s }
@Sendable func colorDiff(_ line: Substring) -> String {
    guard tty else { return String(line) }
    if line.hasPrefix("+"), !line.hasPrefix("+++") { return "\u{1B}[32m\(line)\u{1B}[0m" }
    if line.hasPrefix("-"), !line.hasPrefix("---") { return "\u{1B}[31m\(line)\u{1B}[0m" }
    if line.hasPrefix("@@") { return "\u{1B}[36m\(line)\u{1B}[0m" }
    return String(line)
}

/// One approval prompt at a time: subagents running in parallel could ask together.
actor PromptTurns {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func take() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func give() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
let promptTurns = PromptTurns()

if interactive {
    let bell = settings.run.notify ? "\u{7}" : ""      // an approval waits: ring the terminal's bell
    let askOne: @Sendable (ApprovalRequest) async -> ApprovalDecision = { request in
        var card = bell + "\n" + bold("? " + TerminalText.visible(request.summary)) + "\n"
        if let reason = request.reason { card += "  (asking because \(TerminalText.visible(reason)))\n" }
        switch request.preview {
        case .diff(let path, let unified, let isNew):
            card += "  " + (isNew ? "new file " : "") + TerminalText.visible(path) + "\n"
            let lines = TerminalText.visible(unified).split(separator: "\n", omittingEmptySubsequences: false)
            card += lines.prefix(80).map { "  " + colorDiff($0) }.joined(separator: "\n") + "\n"
            if lines.count > 80 { card += "  … \(lines.count - 80) more lines\n" }
        case .command(let command, let cwd):
            card += "  $ \(TerminalText.visible(command))\n  (in \(cwd == "." ? "the project root" : TerminalText.visible(cwd)))\n"
        case .call(let title, let arguments):
            card += "  \(TerminalText.visible(title))\n" + TerminalText.visible(arguments).split(separator: "\n").map { "  " + $0 }.joined(separator: "\n") + "\n"
        case nil:
            card += "  \(TerminalText.visible(request.call.arguments))\n"
        }
        let always = ApprovalPrompt.choices(request)
        // Without the live screen a line typed ahead (or an Enter pressed while the reply streamed) sits in the
        // terminal's buffer and would answer this card unseen: drop it. The live screen reads keys itself.
        if live.ui == nil { ApprovalPrompt.flushTypedAhead() }
        // An empty answer asks again in every mode, and the end of input or Ctrl-C denies.
        return await ApprovalPrompt.decide(card: card + "  [y] yes  [n] no\(always)  or type what to do instead\n",
                                           suggestedRule: request.suggestedRule, broaderRule: request.broaderRule,
                                           canSave: request.saveScope != nil) { prompt, card in
            await promptReading.read(prompt, card: card)
        }
    }
    session.approve = { request in
        await promptTurns.take()
        let answer = await askOne(request)
        await promptTurns.give()
        return answer
    }
    /// One question at the prompt: on the live screen its options are a list under the composer, otherwise numbered.
    @Sendable func answer(to question: UserQuestion, place: String) async -> String? {
        var card = bell + "\n" + bold("? " + TerminalText.plain((question.header.isEmpty ? "" : "[\(question.header)] ") + question.question)) + place + "\n"
        let choices = live.ui != nil && !question.options.isEmpty ? QuestionChoices(question) : nil
        if choices == nil {
            for (i, option) in question.options.enumerated() {
                card += "  [\(i + 1)] \(TerminalText.oneLine(option.label))" + (i == question.recommended ? " (recommended)" : "") + "\n"
                if !option.description.isEmpty { card += "      \(TerminalText.oneLine(option.description))\n" }
            }
            card += question.options.isEmpty ? "  Type your answer.\n"
                : question.multiple ? "  Pick one or more (1,3), or type your own answer.\n" : "  Pick one, or type your own answer.\n"
        }
        var answer: String?
        while answer == nil, !Task.isCancelled, let typed = await promptReading.read("  › ", card: card, choices: choices) {
            card = ""
            answer = question.answer(fromTyped: typed)
        }
        // The list goes with the question: the scrollback keeps what was picked.
        if let answer, live.ui != nil { say("  → " + answer) }
        return answer
    }
    session.askUser = { questions in
        await promptTurns.take()
        var answers: [String?] = []
        for (i, question) in questions.enumerated() {
            // Skipping one skips the rest, like the app's card.
            guard let answer = await answer(to: question, place: questions.count > 1 ? "  (\(i + 1) of \(questions.count))" : "") else { break }
            answers.append(answer)
        }
        await promptTurns.give()
        return answers + Array(repeating: nil, count: questions.count - answers.count)
    }
    session.presentPlan = { proposal in
        await promptTurns.take()
        var card = bell + "\n" + bold("Plan") + (proposal.file.map { "  (saved in \($0.path))" } ?? "") + "\n\n" + TerminalText.plain(proposal.plan) + "\n\n"
        card += "  [1] approve, accept edits   [2] approve, full auto   [3] revise (comment by line, or say what to change)   [4] reject\n"
        var decision: PlanDecision?
        while decision == nil, !Task.isCancelled, let typed = await promptReading.read("  › ", card: card) {
            card = ""
            decision = PlanDecision.parse(typed)
            if case .revise(let feedback)? = decision, feedback.isEmpty {
                // U12: comments on lines, by number, as the app's card takes them; an empty line sends.
                let lines = PlanComment.lines(proposal.plan)
                let width = String(lines.count).count
                say(lines.enumerated().map { "  " + String(repeating: " ", count: width - String($0.offset + 1).count)
                    + "\($0.offset + 1)  " + TerminalText.plain($0.element) }.joined(separator: "\n"))
                say("  What should change? \"N: text\" comments on line N; other lines are a general note; an empty line sends.")
                var typedLines: [String] = []
                while let line = await promptReading.read("  › "), !line.trimmingCharacters(in: .whitespaces).isEmpty { typedLines.append(line) }
                let (comments, note) = PlanComment.parse(typedLines, plan: proposal.plan)
                decision = comments.isEmpty && note.isEmpty ? nil : .revise(comments: comments, note: note)
            }
        }
        await promptTurns.give()
        return decision ?? .reject(nil)
    }
}

// OpenRouter's records of earlier replies (they lag by minutes): checked in the background, quietly.
if interactive {
    let store = settings.sessionStore, s = settings
    Task.detached(priority: .utility) {
        await CostReconciler.run(store: store, since: Date().addingTimeInterval(-30 * 86_400), client: { id in
            s.endpoint(id).flatMap { e in s.apiKey(for: e).map { ChatClient(endpoint: e, apiKey: $0) } }
        })
    }
}

// MARK: Plugins (U8): their hooks and MCP servers wait for the user's approval, asked before the servers start.

for plugin in Plugins.enabled(project: cwd) where !plugin.isApproved {
    if interactive {
        print(TerminalText.visible("The plugin \(plugin.name) has hooks or MCP servers that run on your Mac as you, outside the sandbox:"))
        for line in plugin.approvalLines { print(TerminalText.visible("  " + line)) }
        if let a = await ask("Allow them? [y/N] "), ["y", "yes"].contains(a.lowercased()) {
            do { try Plugins.approve(plugin) } catch { print("  couldn't save that: \(error.localizedDescription)") }
        }
    } else {
        warn("skipping the hooks and MCP servers of the plugin \(plugin.name) (not approved yet: kurtkode plugin approve \(plugin.name))")
    }
}

// MARK: MCP servers

if options.mcp {
    let waiting = await session.startMCP()
    for s in waiting {
        if interactive {
            print(TerminalText.visible("This project's .mcp.json wants to start the MCP server \"\(s.entry.name)\": \(s.entry.config.displayCommand)"))
            for line in s.entry.config.approvalDetails { print(TerminalText.visible("  " + line)) }
            print(s.entry.config.isHTTP
                  ? "It's a remote server: the agent's calls to its tools would send their arguments to \(URL(string: s.entry.config.url ?? "")?.host() ?? "it")."
                  : "It would run as a program on this Mac, outside the sandbox.")
            if let a = await ask("Start it? [y/N] "), ["y", "yes"].contains(a.lowercased()) {
                do { try await session.approveMCP(s.entry.name) } catch { print("  couldn't start it: \(error.localizedDescription)") }
            }
        } else {
            warn("skipping the project's MCP server \(s.entry.name) (not approved yet; approve it in the app or in an interactive kurtkode)")
        }
    }
    if let hub = session.hub {
        for s in await hub.statusList {
            switch s.state {
            case .failed(let why):
                warn("MCP server \(s.entry.name) failed: \(why)")
            case .needsLogin(let why) where interactive:
                print(TerminalText.visible("MCP server \(s.entry.name): \(why)"))
                guard let a = await ask("Sign in to \(s.entry.name) now, in the browser? [y/N] "), ["y", "yes"].contains(a.lowercased()) else { continue }
                do {
                    try await hub.login(s.entry.name, status: { print(TerminalText.visible($0)) }, open: { BrowserOpener.open($0) })
                    let now = await hub.statusList.first { $0.entry.name == s.entry.name }
                    switch now?.state {
                    case .ready?: print("Signed in to \(s.entry.name): \(now?.toolNames.count ?? 0) tools.")
                    case .needsLogin(let why)?, .failed(let why)?: print(TerminalText.visible("Signed in, but \(s.entry.name) still refuses: \(why)"))
                    default: break
                    }
                } catch {
                    print(TerminalText.visible("Not signed in to \(s.entry.name): \(error.localizedDescription)"))
                }
            case .needsLogin(let why):
                warn("MCP server \(s.entry.name) isn't used: \(why)")
            default:
                break
            }
        }
    }
}

// MARK: Hooks

_ = session.loadHooks()
if let problem = session.hookProblem { warn(problem) }
if let pending = session.pendingHooks {
    if interactive {
        print(pending.approvalText.dropLast() + ":")
        for c in pending.commands { print(TerminalText.visible("  \(c)")) }
        if let a = await ask("Allow them? [y/N] "), ["y", "yes"].contains(a.lowercased()) {
            do { try session.approveHooks() } catch { print("  couldn't save that: \(error.localizedDescription)") }
        }
    } else {
        warn("skipping the project's " + (pending.hasHooks && pending.hasChecks ? "hooks and checks" : pending.hasChecks ? "checks" : "hooks")
             + " (not approved yet; approve them in the app or an interactive kurtkode)")
    }
}

// MARK: Permission rules

_ = session.loadPermissionRules()
if let problem = session.rulesProblem { warn(problem) }
if let pending = session.pendingRules {
    if interactive {
        print("This project's settings allow these without asking (its deny and ask rules already apply):")
        for r in pending.rules { print(TerminalText.visible("  \(r)")) }
        if let a = await ask("Allow them? [y/N] "), ["y", "yes"].contains(a.lowercased()) {
            do { try session.approveRules() } catch { print("  couldn't save that: \(error.localizedDescription)") }
        }
    } else {
        warn("not using the project's allow rules (not approved yet; approve them in the app or an interactive kurtkode)")
    }
}

// MARK: Ctrl-C stops the running turn

final class Running: @unchecked Sendable {
    let lock = NSLock()
    var task: Task<Void, Never>?
    var lastInterrupt = Date.distantPast
    /// When Ctrl-C last stopped a subagent: another within 2 s stops everything.
    var lastSubagentStop = Date.distantPast
}
let running = Running()
// Commands still running and MCP servers shouldn't outlive kurtkode, however it ends (short of SIGKILL).
atexit {
    RunningCommands.stopAll()
    StdioTransport.terminateAll()
}
let endSignals = [SIGTERM, SIGHUP].map { sig in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { exit(128 + sig) }
    source.resume()
    return source
}
/// Ctrl-C: as a signal in plain mode, as a key on the live screen (raw mode sends it as one).
@Sendable func interrupted() {
    let task = running.lock.withLock { running.task }
    // While a subagent runs, the first Ctrl-C stops only it (the main agent carries on); the next stops everything.
    let subagents = session.subagentControl.running
    let now = Date()
    if task != nil, !subagents.isEmpty, now.timeIntervalSince(running.lock.withLock { running.lastSubagentStop }) > 2 {
        running.lock.withLock { running.lastSubagentStop = now }
        for id in subagents { session.subagentControl.stop(id) }
        say("\n(stopped the subagent; the agent carries on. Ctrl-C again stops everything.)")
    } else if let task {
        task.cancel()
        // A question or approval waiting at the prompt: end its read too.
        if promptReading.isActive {
            if let ui = live.ui { ui.cancelQuestion() } else { editor.interrupt() }
        }
    } else if interactive {
        let again = running.lock.withLock { () -> Bool in
            defer { running.lastInterrupt = now }
            return now.timeIntervalSince(running.lastInterrupt) < 2
        }
        if again {
            live.ui?.stop()
            print("")
            exit(130)
        }
        say("\n(Ctrl-C again to quit, or /exit)")
    } else {
        exit(130)
    }
}
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler { interrupted() }
sigint.resume()

/// A mode picked during a run takes effect after it (a run keeps the mode it started with). An approved plan changes the
/// run's mode as it goes: that's where the next pick starts from, and one made before it is over.
final class ModePick: @unchecked Sendable {
    let lock = NSLock()
    var next: PermissionMode?
    var running: PermissionMode?
}
let pick = ModePick()
/// Shift-Tab between runs.
let modeCycle = ModeCycle { try? await session.setMode($0) }

/// Runs a send with Ctrl-C able to cancel it.
func runTurn(_ renderer: Renderer, _ work: @escaping @Sendable () async throws -> AgentStop?) async -> AgentStop? {
    session.onEvent = { event in
        if case .modeChanged(let mode) = event {
            pick.lock.withLock {
                pick.next = nil
                pick.running = mode
            }
        }
        renderer.handle(event)
        live.ui?.observe(event)
    }
    final class Result: @unchecked Sendable { var stop: AgentStop?; var error: Error? }
    let result = Result()
    let task = Task {
        do { result.stop = try await work() } catch { result.error = error }
    }
    running.lock.withLock { running.task = task }
    await task.value
    running.lock.withLock { running.task = nil }
    pick.lock.withLock { pick.running = nil }
    if let e = result.error {
        renderer.fail(e)
        if live.ui != nil { say("kurtkode: \(e)") } else { warn("\(e)") }
    }
    return result.stop ?? (task.isCancelled ? .cancelled : nil)
}

/// Holds what a stoppable piece of work returned.
final class Outcome<T>: @unchecked Sendable { var value: T? }

/// Runs work that isn't a send (/compact, /review, the escalation offer's review, /model's loading) with Esc and Ctrl-C
/// able to stop it, as `runTurn` does for a send. Nil when it was stopped.
func stoppable<T>(_ work: @escaping @Sendable () async -> T) async -> T? {
    let outcome = Outcome<T>()
    let task = Task { outcome.value = await work() }
    running.lock.withLock { running.task = task }
    await task.value
    running.lock.withLock { running.task = nil }
    return task.isCancelled ? nil : outcome.value
}

// MARK: /goal and /loop (U16)

@Sendable func dimmed(_ s: String) -> String { tty ? "\u{1B}[2m\(s)\u{1B}[0m" : s }

/// A desktop notification and the bell when a goal, loop or scheduled run ends (Settings' "Notify me", or --notify).
@MainActor func notifyEnd(_ line: String, force: Bool = false) {
    guard force || settings.run.notify else { return }
    if tty { _ = try? FileHandle.standardError.write(contentsOf: Data("\u{7}".utf8)) }
    DesktopNotice.post(title: "kurtkode · \(cwd.lastPathComponent)", body: line)
}

/// Stops the running send when `deadline` passes (a goal's or -p's time limit); cancel it when the send ends.
func deadlineTimer(_ deadline: Date?) -> Task<Void, Never>? {
    deadline.map { d in
        Task {
            try? await Task.sleep(for: .seconds(max(0, d.timeIntervalSinceNow)))
            if !Task.isCancelled { running.lock.withLock { running.task }?.cancel() }
        }
    }
}

/// Drives a goal or loop: each run gets what's left of its limits, Esc or Ctrl-C stops the whole of it, and its end is
/// said and notified. Returns how the last run ended. `output`: -p's format, each run's result printed in it (JSON:
/// one object a run), the goal's own lines on stderr.
@MainActor func runRepeating(_ r: RepeatRun, output: CLIOptions.Output? = nil) async -> AgentStop? {
    let toStderr = output != nil
    let say: @Sendable (String) -> Void = { line in if toStderr { writeErr(line + "\n") } else { sayLine(line) } }
    say(r.summary)
    session.repeating = r
    defer {
        session.repeating = nil
        live.ui?.update { $0.repeating = nil }
    }
    var prompt = r.firstPrompt, wait: TimeInterval = 0, last: AgentStop?
    while true {
        if wait > 0 {
            let wait = wait
            live.ui?.update { $0.repeating = r.status() + " · next in " + RepeatRun.durationText(wait) }
            say(dimmed("Next run in \(RepeatRun.durationText(wait)). Esc stops the loop."))
            guard await stoppable({ () -> Bool in
                do { try await Task.sleep(for: .seconds(wait)); return true } catch { return false }
            }) == true else {
                r.stop()
                let line = r.endLine("Stopped.")
                say(line)
                return .cancelled
            }
        }
        r.runStarting()
        live.ui?.update { $0.repeating = r.status() }
        if live.ui == nil { say(output == nil ? dimmed(r.status()) : r.status()) }
        if r.runs > 0 { say(dimmed("› " + (prompt.split(separator: "\n").first.map(String.init) ?? prompt))) }
        let from = session.session.messages.count
        let timer = deadlineTimer(r.deadline)
        let toSend = prompt
        let renderer = output.map { Renderer(style: .print($0), showThinking: options.showThinking) } ?? makeRenderer()
        if output != nil { renderer.startWaitingLine() }
        last = await runTurn(renderer) { try await session.send(toSend) }
        if output != nil { renderer.finish(session: session.session.header.id, model: session.model) }
        timer?.cancel()
        fileIndex.refresh(session.workspace)
        let meter = session.lastMeter
        let note = last == .costLimit && meter?.onlyRunLimitReached == false ? meter?.reached : nil
        let result = RepeatRun.RunResult(session: session.session, from: from, stop: last, sessionSpent: await session.spentSoFar(),
                                         limitNote: note)
        var check: RepeatRun.CheckResult?
        if let command = r.needsCheck(last) {
            say(dimmed("Checking: \(command)"))
            check = await stoppable { await session.runCheck(command) }
            if check == nil { r.stop() }
            else if let c = check { say(dimmed(c.passed ? "The check passed." : "The check failed" + (c.exitCode.map { " (exit \($0))" } ?? "") + ".")) }
        }
        switch r.next(after: result, check: check) {
        case .send(let text, let after):
            prompt = text
            wait = after
        case .finished(let why):
            let line = r.endLine(why)
            say(line)
            notifyEnd(line)
            return last
        }
    }
}

// MARK: kurtkode research: one research run, then exit

if let researchArguments {
    let (run, refusal) = session.startResearch(researchArguments)
    guard let run else { fail(refusal ?? "", code: 2) }
    // Nobody can approve here: the report's write needs a mode that allows edits (searches and fetches are allowed).
    guard session.mode != .ask else { fail("research writes its report without asking: run it with --mode edits (or auto)", code: 2) }
    writeErr("Researching; the report goes to \(run.report).\n")
    let renderer = Renderer(style: .print(options.output), showThinking: options.showThinking)
    renderer.startWaitingLine()
    let stop = await runTurn(renderer) { try await session.send(run.prompt) }
    renderer.finish(session: session.session.header.id, model: session.model)
    let outcome = await session.finishResearch(stop: stop) { line in writeErr(line + "\n") }
    await session.hub?.shutdown()
    print(outcome?.text ?? "The research run didn't start.")
    exit(outcome?.exitCode ?? 2)
}

// MARK: -p: one prompt, then exit

if !interactive {
    var prompt = options.prompt ?? ""
    // Piped input joins the prompt: a pipe or a file is read to its end, however slowly it comes; a socket or a
    // device only if something arrives soon (a script or CI job can leave one open without ever writing to it).
    if let piped = PipedInput.read(fd: STDIN_FILENO, promptGiven: options.prompt != nil, note: { writeErr($0 + "\n") }) {
        prompt = prompt.isEmpty ? piped : prompt + "\n\n" + piped
    }
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { fail("-p needs a prompt (an argument or stdin)", code: 2) }
    // A /goal or /loop prompt (a scheduled goal): its runs, then 0 if it was met or ran its count, 1 otherwise.
    if let (name, arguments) = SlashCommands.parse(prompt), ["goal", "loop"].contains(name) {
        let spent = await session.spentSoFar()
        let (r, refusal) = name == "goal" ? RepeatRun.goal(arguments, spentBefore: spent) : RepeatRun.loop(arguments, spentBefore: spent)
        guard let r else { fail(refusal ?? "", code: 2) }
        _ = await runRepeating(r, output: options.output)
        await session.hub?.shutdown()
        if options.notify, !settings.run.notify { notifyEnd(r.endLine(r.endedBecause ?? ""), force: true) }
        exit(r.met ? 0 : 1)
    }
    let renderer = Renderer(style: .print(options.output), showThinking: options.showThinking)
    let fullPrompt = prompt
    renderer.startWaitingLine()
    let timer = deadlineTimer(options.timeLimit.map { Date().addingTimeInterval($0) })
    let stop = await runTurn(renderer) { try await session.send(fullPrompt) }
    timer?.cancel()
    renderer.finish(session: session.session.header.id, model: session.model)
    await session.hub?.shutdown()
    if options.notify {
        let why: String
        switch stop {
        case .completed?: why = "Done" + (session.session.messages.last(where: { $0.role == .assistant })?.content
            .split(separator: "\n").first.map { ": " + $0.prefix(140) } ?? ".")
        case .costLimit?: why = (session.lastMeter?.stopNote ?? "Stopped at the spending limit.")
        case .cancelled?: why = options.timeLimit.map { "Stopped at the time limit of " + RepeatRun.durationText($0) + "." } ?? "Stopped."
        case .stepLimit?: why = "Paused at the step limit."
        default: why = "Ended: \(stop.map { "\($0)" } ?? "it didn't start")."
        }
        notifyEnd(why, force: true)
    }
    switch stop {
    case .completed?: exit(0)
    case .cancelled?: exit(130)
    default: exit(1)
    }
}

// MARK: Interactive

do {
    if let note = try await session.prepareModel() { print(note) }
} catch { fail("\(error)\n`kurtkode doctor` checks this setup; `kurtkode endpoint add` adds a server; -m chooses a model.") }
let toolCount = (await session.hub?.allTools.count) ?? 0
/// A startup line, broken between words at the terminal's width.
func printWrapped(_ s: String) {
    guard let width = Renderer.terminalColumns() else { print(s); return }
    print(TerminalText.wrap(s, width: width).joined(separator: "\n"))
}
printWrapped(bold("kurtkode") + " · \(session.model) on \(session.endpoint.name) · \(cwd.lastPathComponent) · \(session.mode.displayName)"
      + (toolCount > 0 ? " · \(toolCount) MCP tools" : "")
      + session.session.folders.map { " · +\($0.displayPath)\($0.writable ? "" : " (read-only)")" }.joined() + (session.session.messages.isEmpty ? "" : " · resumed (\(session.session.messages.count) messages)"))
printWrapped(useLiveScreen
      ? "Type a message, or /help for commands. @ attaches a file, ! runs a command, # remembers a fact. Esc stops a run."
      : "Type a message, /help for commands, @path to attach a file, !command to run one. Ctrl-C stops a reply "
        + "(during a subagent, first just the subagent).")
if [.anthropic, .gemini].contains(session.endpoint.kind), let stale = PriceList.staleness() { printWrapped(stale) }
// A resumed session whose prompt cache has expired: what the next message costs, before it's typed (caching plan 1.7).
if interactive, let cold = CacheLedger.coldResumeNote(last: session.session.lastReplyCost) { printWrapped(cold) }

/// With the running MCP servers' prompts (U7) last.
@Sendable func allCommands() -> [SlashCommand] {
    SlashCommands.all(workspace: cwd, builtinSkills: session.builtinSkills) + CLICommands.all + (session.hub?.promptCommands ?? [])
}

func makeRenderer() -> Renderer {
    guard let ui = live.ui else { return Renderer(style: .interactive, showThinking: options.showThinking) }
    return Renderer(style: .interactive, showThinking: options.showThinking, rich: true, live: { ui.setLive($0) }, out: { ui.put($0) })
}

/// The live screen's half of the program: keys and the clock keep going while `act(on:)` runs.
@MainActor func runLiveScreen() async {
    let order: [PermissionMode] = [.ask, .acceptEdits, .plan, .fullAuto]
    let history = HistoryKeeper(InputHistory(fileURL: historyFile))
    let color = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    let style = TerminalStyle(on: color)
    let root = session.root, skills = session.builtinSkills, files = fileIndex, store = settings.sessionStore
    let commands = allCommands()
    let ui = TerminalUI(history: history.entries, color: color, handlers: .init(
        immediately: { text, status in
            // "# fact": kept at once, as at the prompt, not sent to the model at its next step.
            if let note = Memory.note(in: text) {
                do { return "Remembered (\(try Memory.remember(note, root: root).path))." }
                catch { return "Couldn't save it: \(error)" }
            }
            guard let (name, _) = SlashCommands.parse(text), SlashCommands.answersWhileRunning.contains(name) else { return nil }
            switch name {
            case "help":
                return commands.map { "/\($0.name)\($0.argumentHint.isEmpty ? "" : " " + $0.argumentHint)  \($0.description)" }.joined(separator: "\n")
            case "context":
                guard let used = status.contextUsed, let limit = status.contextLimit, limit > 0 else { return "The context use isn't known yet." }
                return "Context: about \(used / 1000)k of \(limit / 1000)k tokens (\(used * 100 / limit)%)."
            case "skills": return Skills.listing(root: root, builtin: skills)
            case "memory": return Memory.listing(root: root)
            case "agents":
                Task { say(await session.agentsSummary()) }
                return ""
            case "btw":
                let question = SlashCommands.parse(text)?.arguments ?? ""
                guard !question.isEmpty else { return "Give the question: /btw <question>." }
                Task { say(style.dim("On the side: ") + (await session.askOnTheSide(question))) }
                return style.dim("Asking on the side…")
            default: return nil
            }
        },
        refuse: { text in
            guard let (name, _) = SlashCommands.parse(text), !commands.contains(where: { $0.name == name }),
                  !["exit", "quit"].contains(name) else { return nil }
            return "There's no /\(name) command. /help lists them."
        },
        completions: { kind, typed in
            if kind == "/" {
                return SlashCommands.matching(typed, in: commands).map {
                    Completion(text: $0.name, detail: ($0.argumentHint.isEmpty ? "" : $0.argumentHint + "  ") + $0.description,
                               runs: $0.runsWithoutArguments && $0.argumentHint.isEmpty)
                }
            }
            return Mentions.completions(typed, files: files.all, limit: 6).map { Completion(text: $0) }
        },
        // Not on the UI's queue: quitting stops the UI, which waits for that queue.
        interrupt: { DispatchQueue.main.async { interrupted() } },
        stop: { running.lock.withLock { running.task }?.cancel() },
        cycleMode: {
            let busy = running.lock.withLock { running.task } != nil
            if busy {
                let now = pick.lock.withLock { pick.next ?? pick.running } ?? modeCycle.pendingMode ?? session.mode
                let next = order[((order.firstIndex(of: now) ?? 0) + 1) % order.count]
                pick.lock.withLock { pick.next = next }
                live.ui?.update { $0.nextMode = next.displayName }
            } else {
                // Steps on from the last press, and applies the presses in order (`ModeCycle`).
                let next = modeCycle.step(from: session.mode, order: order)
                live.ui?.update { $0.mode = next.displayName }
            }
        },
        showRewind: {
            Task { @MainActor in
                if let list = await slash("rewind", "", allCommands()) { say(list) }
            }
        },
        attachImage: {
            let board = NSPasteboard.general
            guard let data = board.data(forType: .png) ?? board.data(forType: .tiff) else { return nil }
            return try? ImageStore.save(data, in: store.imagesDirectory(for: session.session.header))
        },
        saveHistory: { history.add($0) }))
    live.ui = ui
    session.takeQueued = { ui.takeMessages() }
    @Sendable func sync() {
        let model = session.model, mode = session.mode.displayName, limit = session.contextLimit
        let used = session.session.messages.last(where: { $0.meta?.usage != nil })?.meta?.usage?.totalTokens
        ui.update {
            $0.model = model
            $0.mode = mode
            $0.nextMode = nil
            $0.contextLimit = limit
            if let used { $0.contextUsed = used }
        }
        ui.setSpent(CostSummary(session.session.costs))
    }
    sync()
    ui.start()
    /// What goes in the scrollback for what was just sent; the composer is empty again.
    func echo(_ text: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var shown = lines.prefix(6).map { style.bold("› " + $0) }.joined(separator: "\n")
        if lines.count > 6 { shown += "\n" + style.dim("  … \(lines.count - 6) more lines") }
        ui.put("\n" + shown + "\n")
    }
    var first = options.prompt
    var stopped = false
    while true {
        let text: String
        if let f = first {
            first = nil
            text = f
        } else {
            guard let typed = await ui.next(stopped: stopped) else { break }
            text = typed
        }
        echo(text)
        // A Shift-Tab just before sending: the run starts in the mode the status line shows.
        await modeCycle.settled()
        ui.setBusy(true)
        session.pendingImages = ui.takeImages()
        let stop = await act(on: text)
        stopped = !(stop == nil || stop == .completed || stop == .truncated)
        if let mode = pick.lock.withLock({ () -> PermissionMode? in defer { pick.next = nil }; return pick.next }) {
            try? await session.setMode(mode)
        }
        ui.setBusy(false)
        sync()
    }
    ui.stop()
}

/// Shows an escalation offer and asks; the hand-over message to send on yes. For a run that changed files the first
/// choice is a review of the change on the offer's model (decision 4); after it, the findings can go to the session's
/// model to fix, or the request to the stronger model.
func askEscalation(_ offer: EscalationOffer) async -> String? {
    say("This may need a stronger model: \(offer.reasonText).")
    if offer.canReview {
        let first = await ask("r: \(offer.reviewTitle); e: \(offer.buttonTitle); or neither? [r/e/N] ")
        if PromptWord.says(first, "e", "escalate") { return await session.decide(offer, accept: true) }
        guard PromptWord.says(first, "r", "review") else { return await session.decide(offer, accept: false) }
        say("Reviewing on \(offer.toLabel)…")
        guard let (text, review) = await stoppable({ await session.reviewForEscalation(offer) }) else {
            say("(stopped)")
            return nil
        }
        say(text)
        guard let review, review.verdict != .looksRight else { return nil }
        // Handing over is listed first only when the review found the change wrong (`CodeReview.escalates`).
        let fix = review.findings.isEmpty ? "" : "f: send the findings to \(session.model) to fix; "
        let up = "e: \(offer.buttonTitle); "
        let then = await ask((review.escalates ? up + fix : fix + up) + "or neither? [\(fix.isEmpty ? "" : "f/")e/N] ")
        if PromptWord.says(then, "f", "fix"), !review.findings.isEmpty { return review.fixRequest }
        guard PromptWord.says(then, "e", "escalate") else { return nil }
        return await session.decide(offer, accept: true)
    }
    let yes = PromptWord.yes(await ask(offer.buttonTitle + "? [y/N] "))
    return await session.decide(offer, accept: yes)
}

@MainActor @Sendable func slash(_ name: String, _ arguments: String, _ commands: [SlashCommand]) async -> String? {
    switch name {
    case "exit", "quit":
        live.ui?.stop()
        await session.hub?.shutdown()
        exit(0)
    case "help":
        return (commands.map { "/\($0.name)\($0.argumentHint.isEmpty ? "" : " " + $0.argumentHint)  \($0.description)" }
                + ["/exit  Quit"]).joined(separator: "\n")
    case "clear":
        session.clear()
        return "New session."
    case "compact":
        return await stoppable {
            do { return try await session.compact(focus: arguments) }
            catch { return "Couldn't summarize: \(error)" }
        } ?? "Stopped: the conversation stays as it was."
    case "context":
        return session.contextSummary
    case "agents":
        return await session.agentsSummary()
    case "skills":
        return Skills.listing(root: cwd, builtin: session.builtinSkills)
    case "memory":
        return Memory.listing(root: session.workspace.root)
    case "good", "bad":
        return await session.rateLatestRun(up: name == "good", note: arguments)
    case "diff":
        let words = arguments.split(separator: " ").map { $0.lowercased() }
        guard words.first == "revert" else { return await session.diff(arguments) }
        // /diff revert N [session]: one part, as /diff parts numbers them, after a yes.
        guard let n = words.dropFirst().first.flatMap({ Int($0) }) else { return "Which part? /diff parts lists them; /diff revert N reverts one." }
        let scope: ProjectSnapshots.Scope = words.dropFirst(2).first?.hasPrefix("s") == true ? .session : .lastRun
        guard let found = try? await session.parts(scope), found.parts.indices.contains(n - 1) else {
            return "There's no part \(n): /diff parts" + (scope == .session ? " session" : "") + " lists them."
        }
        let part = found.parts[n - 1]
        guard part.revertable else { return "\(part.change.path) changed again since; revert the whole file instead (/rewind)." }
        say("Part \(n): \(part.change.path)  \(part.hunk.first ?? "")\n" + part.hunk.dropFirst().prefix(20)
            .map { "  " + String($0.hasSuffix("\r") ? $0.dropLast() : $0) }.joined(separator: "\n"))
        guard PromptWord.yes(await ask("Revert this part? [y/N] ")) else { return "Not reverted." }
        return await session.revertPart(part, from: found.from)
    case "rewind":
        let points = await session.rewindPoints()
        guard !points.isEmpty else { return "Nothing to rewind to yet." }
        let words = arguments.split(separator: " ").map(String.init)
        guard let n = words.first.flatMap(Int.init) else {
            return "Requests (/rewind N goes back to just before request N; add files or chat to take back only that):\n"
                + points.map { p in
                    "  \(p.number). " + (p.date.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) + "  " } ?? "")
                        + p.text + (p.files.map { "  (\($0) file\($0 == 1 ? "" : "s"))" } ?? "")
                }.joined(separator: "\n")
        }
        guard let point = points.first(where: { $0.number == n }) else { return "There's no request \(n) (1–\(points.count))." }
        let word = words.dropFirst().first?.lowercased() ?? ""
        let choice: RewindChoice = word.hasPrefix("f") ? .files : (word.hasPrefix("c") || word.hasPrefix("conv")) ? .conversation : .both
        let plan = await session.rewindPlan(to: point.message)
        say(plan.summary(choice, root: session.root.path))
        guard PromptWord.yes(await ask("Rewind? [y/N] ")) else { return "Not rewound." }
        do {
            let (restored, request) = try await session.rewind(to: point.message, choice: choice)
            var out = choice.restoresFiles ? "Restored \(restored.count) file\(restored.count == 1 ? "" : "s")." : "Files left as they are."
            if let request { out += " The conversation now ends before request \(n), which was:\n" + request }
            else if choice == .files { out += " The model is told on your next message." }
            return out
        } catch { return "Rewind failed: \(error.localizedDescription)" }
    case "model":
        guard !arguments.isEmpty else { return "This session uses \(session.model) on \(session.endpoint.name). /model <model> or <endpoint>:<model>." }
        // Loading a model on LM Studio can take minutes: Esc or Ctrl-C stops the wait.
        return await stoppable {
            do {
                let cost = try await session.setModel(arguments)
                let line = (try await session.prepareModel()) ?? "The next reply uses \(session.model) on \(session.endpoint.name)."
                return line + (cost.map { " " + $0 } ?? "")
            } catch { return "\(error)" }
        } ?? "Stopped. The next reply uses \(session.model) on \(session.endpoint.name)."
    case "btw":
        return arguments.isEmpty ? "Give the question: /btw <question>." : "On the side: " + (await session.askOnTheSide(arguments))
    case "status":
        return session.statusReport
    case "worktrees":
        return (try? await SetupCommands.describeWorktrees(GitRepo(root: session.root))) ?? "This project isn't a git repository."
    case "rename":
        guard !arguments.isEmpty else { return "Give the new title: /rename <title>." }
        do {
            try await session.rename(arguments)
            return "Renamed."
        } catch { return "\(error)" }
    case "copy":
        guard let reply = session.session.messages.last(where: { $0.role == .assistant && !$0.content.isEmpty })?.content else {
            return "There's no reply to copy yet."
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        return "Copied the last reply (\(reply.count) characters)."
    case "export":
        let name = arguments.isEmpty ? "kurtkode-\(session.session.header.id.uuidString.prefix(8).lowercased()).md" : arguments
        let url = URL(fileURLWithPath: (name as NSString).expandingTildeInPath, relativeTo: cwd)
        do {
            try session.exportMarkdown().write(to: url, atomically: true, encoding: .utf8)
            return "Saved \(url.path)."
        } catch { return "Couldn't save it: \(error.localizedDescription)" }
    case "resume":
        let list = (try? await session.sessions()) ?? []
        guard !list.isEmpty else { return "There are no other sessions in this project." }
        guard !arguments.isEmpty else {
            let fmt = DateFormatter()
            fmt.dateFormat = "MMM d HH:mm"
            return "Sessions in this project (/resume N):\n" + list.prefix(20).enumerated().map { i, s in
                "  \(i + 1). \(fmt.string(from: s.updatedAt))  \(s.title)  (\(s.messageCount) messages)"
                    + (s.id == session.session.header.id ? "  ← this one" : "")
            }.joined(separator: "\n")
        }
        let pick = Int(arguments).flatMap { list.indices.contains($0 - 1) ? list[$0 - 1] : nil }
            ?? list.first { $0.id.uuidString.lowercased().hasPrefix(arguments.lowercased()) }
        guard let pick else { return "There's no session \(arguments) here: /resume lists them." }
        do {
            try await session.resume(pick.id)
            _ = try? await session.prepareModel()
            return "Resumed \"\(pick.title)\" (\(pick.messageCount) messages) on \(session.model). Mode stays \(session.mode.displayName)."
                + (CacheLedger.coldResumeNote(last: session.session.lastReplyCost).map { "\n" + $0 } ?? "")
        } catch { return "\(error)" }
    case "mode":
        let modes: [String: PermissionMode] = ["ask": .ask, "edits": .acceptEdits, "plan": .plan, "auto": .fullAuto]
        guard let m = modes[arguments.lowercased()] else { return "Mode: \(session.mode.displayName). /mode ask, edits, plan, or auto." }
        try? await session.setMode(m)
        return "Mode: \(m.displayName)."
    default:
        return nil
    }
}

/// Does what was typed: a `!command`, a note, a /command, or a message and whatever it leads to. Returns how the last run
/// ended, when there was one.
@MainActor @discardableResult
func act(on text: String) async -> AgentStop? {
    let renderer = makeRenderer()
    if let command = UserShell.command(in: text) {
        // Its output streams as it runs; Ctrl-C stops it.
        let stop = await runTurn(renderer) {
            let m = try await session.runUserCommand(command) { emit($0) }
            if let code = m.userCommand?.exitCode, code != 0 { say("(exit \(code))") }
            return nil
        }
        fileIndex.refresh(session.workspace)
        return stop
    }
    // "# fact": kept in the project's memory, not sent (B6).
    if let note = Memory.note(in: text) {
        do { say("Remembered (\(try Memory.remember(note, root: session.workspace.root).path)).") }
        catch { say("Couldn't save it: \(error)") }
        return nil
    }
    var message = PastedText.withoutMark(text)
    if let (name, arguments) = SlashCommands.parse(text) {
        let commands = allCommands()
        guard let command = commands.first(where: { $0.name == name }) ?? (["exit", "quit"].contains(name) ? SlashCommand(name: name, description: "") : nil) else {
            say("There's no /\(name) command. /help lists them.")
            return nil
        }
        switch command.kind {
        case .custom(let template, _):
            message = SlashCommands.expand(template, arguments: arguments)
        case .mcpPrompt(let server, let prompt, let promptArguments):
            // The server fills the prompt in; its text is sent as the message, its images with it.
            guard let hub = session.hub else { say("MCP is off in this session."); return nil }
            do {
                let values = try MCPPrompts.values(promptArguments, typed: arguments, command: name)
                let filled = try await hub.prompt(server: server, name: prompt, arguments: values)
                if !filled.images.isEmpty {
                    if session.acceptsImages {
                        let dir = settings.sessionStore.imagesDirectory(for: session.session.header)
                        session.pendingImages += filled.images.compactMap { try? ImageStore.save($0.data, in: dir) }
                    } else {
                        say("The prompt has \(filled.images.count) image\(filled.images.count == 1 ? "" : "s"), and \(session.model) can't see images, so "
                            + (filled.images.count == 1 ? "it's" : "they're") + " left out.")
                    }
                }
                guard !filled.text.isEmpty || !session.pendingImages.isEmpty else {
                    say("The \(server) MCP server's \(prompt) prompt came back empty.")
                    return nil
                }
                message = filled.text.isEmpty ? "[The \(prompt) prompt's images.]" : filled.text
            } catch let f as ToolFailure {
                say(f.message)
                return nil
            } catch {
                say("The \(server) MCP server couldn't fill in \(prompt): \(error.localizedDescription)")
                return nil
            }
        case .builtIn:
            if name == "init" { message = SlashCommands.initPrompt }
            else if name == "retry" {
                return await runTurn(renderer) { try await session.retry() }
            }
            else if name == "bad", settings.run.escalationOffers {
                say(await session.rateLatestRun(up: false, note: arguments))
                guard let offer = await session.escalationOffer(reasons: ["you marked the reply wrong"], source: "user"),
                      let handOver = await askEscalation(offer) else { return nil }
                message = handOver
            }
            else if name == "escalate" {
                guard let offer = await session.escalationOffer(reasons: ["you asked to escalate" + (arguments.isEmpty ? "" : ": " + arguments)],
                                                                source: "asked", unknownTier: .standard),
                      let handOver = await session.decide(offer, accept: true) else {
                    say("There's no stronger main model in the pool to escalate \(session.model) to (`kurtkode pool`).")
                    return nil
                }
                say("Escalating to \(offer.toLabel)…")
                message = handOver
            }
            else if name == "research" {
                let (run, refusal) = session.startResearch(arguments)
                guard let run else { say(refusal ?? ""); return nil }
                say("Researching; the report goes to \(run.report).")
                let stop = await runTurn(makeRenderer()) { try await session.send(run.prompt) }
                fileIndex.refresh(session.workspace)
                guard let outcome = await stoppable({ await session.finishResearch(stop: stop) { say($0) } }) else {
                    say("(citation check stopped)")
                    return stop
                }
                if let outcome { say(outcome.text) }
                return stop
            }
            else if name == "goal" || name == "loop" {
                if arguments.lowercased() == "stop" {
                    say("No \(name) is running. Esc stops one while it runs.")
                    return nil
                }
                let spent = await session.spentSoFar()
                let (r, refusal) = name == "goal" ? RepeatRun.goal(arguments, spentBefore: spent) : RepeatRun.loop(arguments, spentBefore: spent)
                guard let r else { say(refusal ?? ""); return nil }
                return await runRepeating(r)
            }
            else if name == "schedule" {
                let program = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                say(Schedules.command(Schedules.words(arguments), folder: session.workspace.root.path,
                                      model: session.endpoint.name + ":" + session.model, mode: Schedules.modeName(session.mode),
                                      program: program).text)
                return nil
            }
            else if name == "check-citations" {
                say("Checking citations…")
                guard let (text, _) = await stoppable({ await session.checkCitations(arguments) }) else {
                    say("(stopped)")
                    return nil
                }
                say(text)
                return nil
            }
            else if name == "review" {
                say("Reviewing…")
                guard let (text, review) = await stoppable({ await session.review(arguments) }) else {
                    say("(stopped)")
                    return nil
                }
                say(text)
                guard let review, !review.findings.isEmpty,
                      PromptWord.yes(await ask("Send the findings to \(session.model) to fix? [y/N] ")) else { return nil }
                message = review.fixRequest
            }
            else {
                if let reply = await slash(name, arguments, commands) { say(reply) }
                return nil
            }
        }
    }
    var next: String? = message
    var last: AgentStop?
    while let toSend = next {
        next = nil
        let turnStarted = Date()
        last = await runTurn(makeRenderer()) { try await session.send(toSend) }
        // A long run ended: ring the terminal's bell, so a user in another window hears it.
        if settings.run.notify, Date().timeIntervalSince(turnStarted) > 30 { _ = try? FileHandle.standardError.write(contentsOf: Data("\u{7}".utf8)) }
        fileIndex.refresh(session.workspace)
        // A4: a run that looks wrong earns an offer of the next tier's model; nothing happens without a yes.
        if settings.run.escalationOffers, let offer = await session.escalationOffer() {
            next = await askEscalation(offer)
        } else if let review = session.reviewToFix {
            // The automatic review found problems, not a wrong change: its findings, to fix on this model.
            say(review.text)
            if !review.findings.isEmpty,
               PromptWord.yes(await ask("Send the findings to \(session.model) to fix? [y/N] ")) {
                next = review.fixRequest
            }
        }
    }
    return last
}

if useLiveScreen {
    await runLiveScreen()
} else {
    var first = options.prompt
    while true {
        print("")
        // Plain: libedit moves a prompt's escape sequences (the › came out after the bold was reset).
        let line: String
        if let f = first {
            first = nil
            line = f
        } else {
            guard let typed = await ask("› ", remember: true) else { break }
            line = typed
        }
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { continue }
        await act(on: text)
    }
}
await session.hub?.shutdown()
