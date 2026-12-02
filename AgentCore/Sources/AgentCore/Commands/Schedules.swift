import Foundation

/// U16: prompts run on a schedule, by a launchd agent that runs `kurtkode -p` in the project. Each has a dollar limit
/// (D5): the schedule's `--limit`, or a /goal or /loop prompt's own. The plist in ~/Library/LaunchAgents is the
/// schedule's only record: listing reads them back. Each run ends with a desktop notification (`--notify`) and writes to
/// ~/Library/Logs/kurtkode/schedule-NAME.log.
public struct Schedule: Sendable, Equatable {
    public enum When: Sendable, Equatable {
        /// Every so many seconds (launchd's StartInterval).
        case every(TimeInterval)
        /// At a time of day, on some weekdays (0 Sunday … 6 Saturday; empty: every day).
        case at(hour: Int, minute: Int, weekdays: [Int])
    }

    public var name: String
    public var when: When
    public var prompt: String
    /// The project folder.
    public var folder: String
    /// Dollars a run may spend; nil when the prompt is a /goal or /loop, which has its own.
    public var limit: Double?
    public var steps: Int?
    public var time: TimeInterval?
    public var model: String?
    public var mode: String?
    /// The kurtkode command-line program that runs it.
    public var program: String
    /// The run's environment: PATH for its commands (launchd's own is only the system folders), and the home folder
    /// and kurtkode switches of the process that made it (`Schedules.environment`). Never keys.
    public var environment: [String: String]

    public init(name: String, when: When, prompt: String, folder: String, limit: Double?, steps: Int? = nil, time: TimeInterval? = nil,
                model: String? = nil, mode: String? = nil, program: String, environment: [String: String] = [:]) {
        self.name = name
        self.when = when
        self.prompt = prompt
        self.folder = folder
        self.limit = limit
        self.steps = steps
        self.time = time
        self.model = model
        self.mode = mode
        self.program = program
        self.environment = environment
    }

    public var label: String { Schedules.labelPrefix + name }

    /// What launchd runs.
    public var arguments: [String] {
        var a = [program, "-p", "--notify", "-C", folder]
        if let limit { a += ["--limit", Self.number(limit)] }
        if let steps { a += ["--max-steps", "\(steps)"] }
        if let time { a += ["--time", RepeatRun.durationText(time)] }
        if let model { a += ["-m", model] }
        if let mode { a += ["--mode", mode] }
        return a + ["--", prompt]
    }

    static func number(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }

    /// The launchd job.
    public func plist(log: URL) -> [String: Any] {
        var p: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments,
            "WorkingDirectory": folder,
            "StandardOutPath": log.path,
            "StandardErrorPath": log.path,
            "RunAtLoad": false,
            "ProcessType": "Background",
        ]
        if !environment.isEmpty { p["EnvironmentVariables"] = environment }
        switch when {
        case .every(let s): p["StartInterval"] = Int(s)
        case .at(let h, let m, let days):
            p["StartCalendarInterval"] = days.isEmpty ? ["Hour": h, "Minute": m] as [String: Any]
                : days.map { ["Hour": h, "Minute": m, "Weekday": $0] } as Any
        }
        return p
    }

    /// Read back from a plist this wrote; nil for anything else.
    public init?(plist p: [String: Any]) {
        guard let label = p["Label"] as? String, label.hasPrefix(Schedules.labelPrefix),
              let args = p["ProgramArguments"] as? [String], args.count >= 3, let dash = args.firstIndex(of: "--"), dash + 1 < args.count else { return nil }
        var o = Schedule(name: String(label.dropFirst(Schedules.labelPrefix.count)), when: .every(3600), prompt: args[(dash + 1)...].joined(separator: " "),
                         folder: p["WorkingDirectory"] as? String ?? "", limit: nil, program: args[0],
                         environment: p["EnvironmentVariables"] as? [String: String] ?? [:])
        var i = 1
        while i < dash {
            let v = i + 1 < dash ? args[i + 1] : ""
            switch args[i] {
            case "-C": o.folder = v; i += 1
            case "--limit": o.limit = Double(v); i += 1
            case "--max-steps": o.steps = Int(v); i += 1
            case "--time": o.time = RepeatRun.duration(v); i += 1
            case "-m": o.model = v; i += 1
            case "--mode": o.mode = v; i += 1
            default: break
            }
            i += 1
        }
        if let s = p["StartInterval"] as? Int { o.when = .every(TimeInterval(s)) }
        else if let c = p["StartCalendarInterval"] as? [String: Any] {
            o.when = .at(hour: c["Hour"] as? Int ?? 0, minute: c["Minute"] as? Int ?? 0, weekdays: (c["Weekday"] as? Int).map { [$0] } ?? [])
        } else if let list = p["StartCalendarInterval"] as? [[String: Any]], let first = list.first {
            o.when = .at(hour: first["Hour"] as? Int ?? 0, minute: first["Minute"] as? Int ?? 0, weekdays: list.compactMap { $0["Weekday"] as? Int })
        }
        self = o
    }

    static let dayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// "every 1h", "at 09:30 on mon, fri".
    public var whenText: String {
        switch when {
        case .every(let s): "every " + RepeatRun.durationText(s)
        case .at(let h, let m, let days):
            String(format: "at %02d:%02d", h, m) + (days.isEmpty ? " every day" : " on " + days.map { Self.dayNames[$0 % 7] }.joined(separator: ", "))
        }
    }

    /// One line for a listing.
    public var line: String {
        var limits: [String] = []
        if let limit { limits.append(String(format: "$%.2f a run", limit)) }
        if let steps { limits.append("\(steps) steps") }
        if let time { limits.append(RepeatRun.durationText(time)) }
        return "\(name): \(whenText) in \((folder as NSString).abbreviatingWithTildeInPath)"
            + (limits.isEmpty ? "" : " (\(limits.joined(separator: ", ")))") + (model.map { " on \($0)" } ?? "")
            + (mode.map { ", \($0) mode" } ?? "") + ": \(prompt)"
    }
}

/// Runs launchctl; tests give their own.
public struct Launchctl: Sendable {
    public var run: @Sendable ([String]) -> (status: Int32, output: String)

    public init(run: @escaping @Sendable ([String]) -> (status: Int32, output: String)) { self.run = run }

    public static let system = Launchctl { args in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The user's GUI domain ("gui/501").
    public static var domain: String { "gui/\(getuid())" }
}

public enum Schedules {
    public static let labelPrefix = "org.mlcommons.kurt.kurtkode.schedule."

    /// --mode's words, as the command line takes them.
    static let modes: [String: PermissionMode] = ["ask": .ask, "edits": .acceptEdits, "acceptedits": .acceptEdits,
                                                  "plan": .plan, "auto": .fullAuto, "fullauto": .fullAuto]

    /// The --mode word for a mode.
    public static func modeName(_ m: PermissionMode) -> String {
        switch m {
        case .ask: "ask"
        case .acceptEdits: "edits"
        case .plan: "plan"
        case .fullAuto: "auto"
        }
    }

    public static let usage = """
        Prompts that run on a schedule, by launchd, as `kurtkode -p` in a project. Each run can spend no more than its
        dollar limit, and ends with a desktop notification; its output goes to ~/Library/Logs/kurtkode/schedule-NAME.log.

          schedule add NAME (--every 1h | --at 09:30 [--on mon,wed,fri]) --limit DOLLARS [--steps N] [--time 30m]
                       [-m MODEL] [--mode edits|auto|plan|ask] "PROMPT"
                                  a /goal or /loop prompt carries its own --limit instead
          schedule list
          schedule remove NAME
          schedule run NAME       run it now
          schedule log NAME       the end of its log

        Nobody approves anything in a scheduled run: in ask mode, actions that need approval are refused, so give
        --mode edits (or auto) for a prompt that changes files. API keys come from the Keychain, as for the app.
        """

    public static func agentsDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/LaunchAgents")
    }

    public static func plistURL(_ name: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        agentsDirectory(home: home).appending(path: labelPrefix + name + ".plist")
    }

    public static func logURL(_ name: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/Logs/kurtkode/schedule-\(name).log")
    }

    /// The kurtkode program to schedule from the app: on PATH or in the usual places (`make install-cli` puts it in
    /// ~/.local/bin).
    public static func findProgram(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                   environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + [home.appending(path: ".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        return dirs.map { ($0 as NSString).appendingPathComponent("kurtkode") }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Words, a quoted one without its quotes ("PROMPT WITH SPACES").
    public static func words(_ text: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?, inWord = false
        for c in text {
            if let q = quote {
                if c == q { quote = nil } else { cur.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
                inWord = true
            } else if c.isWhitespace {
                if inWord { out.append(cur); cur = ""; inWord = false }
            } else {
                cur.append(c)
                inWord = true
            }
        }
        if inWord { out.append(cur) }
        return out
    }

    /// `add`'s arguments after the name, as a schedule; `folder`, `model` and `mode` are the defaults.
    /// What a scheduled run takes from the environment of the process that schedules it: PATH, and the home folder and
    /// kurtkode's switches when they're set (so a test's schedule stays in its test home). Keys stay out: a scheduled run
    /// reads them from the Keychain.
    public static func environment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        env.filter { k, _ in ["PATH", "CFFIXED_USER_HOME", "KURTKODE_NO_KEYCHAIN", "KURTKODE_NO_NOTIFY"].contains(k) }
    }

    public static func parseAdd(_ args: [String], folder: String, model: String?, mode: String?, program: String,
                                environment: [String: String] = Schedules.environment()) throws -> Schedule {
        guard let name = args.first, !name.hasPrefix("-") else { throw Failure(description: "Name the schedule: schedule add NAME …") }
        guard name.count <= 60, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else {
            throw Failure(description: "A schedule's name is letters, digits, - and _.")
        }
        var every: TimeInterval?, at: (Int, Int)?, days: [Int] = [], limit: Double?, steps: Int?, time: TimeInterval?
        var model = model, mode = mode, folder = folder, prompt: [String] = []
        var rest = args.dropFirst()
        func value(_ flag: String) throws -> String {
            guard let v = rest.popFirst() else { throw Failure(description: "\(flag) needs a value.") }
            return v
        }
        while let a = rest.popFirst() {
            switch a {
            case "--every":
                guard let s = RepeatRun.duration(try value(a)), s >= 60 else { throw Failure(description: "--every takes a duration of at least 1m, such as 30m or 1h.") }
                every = s
            case "--at":
                let v = try value(a), parts = v.split(separator: ":").map { Int($0) }
                guard parts.count == 2, let h = parts[0], let m = parts[1], (0..<24).contains(h), (0..<60).contains(m) else {
                    throw Failure(description: "--at takes a time of day, such as 09:30.")
                }
                at = (h, m)
            case "--on":
                for d in try value(a).lowercased().split(separator: ",") {
                    guard let i = Schedule.dayNames.firstIndex(of: String(d.prefix(3))) else {
                        throw Failure(description: "--on takes days such as mon,wed,fri.")
                    }
                    days.append(i)
                }
            case "--limit":
                let v = try value(a)
                guard let n = Double(v.hasPrefix("$") ? String(v.dropFirst()) : v), n > 0, n.isFinite else {
                    throw Failure(description: "--limit takes an amount in dollars above 0.")
                }
                limit = n
            case "--steps":
                guard let n = Int(try value(a)), n > 0 else { throw Failure(description: "--steps takes a number above 0.") }
                steps = n
            case "--time":
                guard let s = RepeatRun.duration(try value(a)) else { throw Failure(description: "--time takes a duration such as 30m.") }
                time = s
            case "-m", "--model": model = try value(a)
            case "--mode":
                let v = try value(a)
                guard modes[v.lowercased()] != nil else { throw Failure(description: "--mode is ask, edits, plan or auto.") }
                mode = v
            case "-C", "--cwd": folder = (try value(a) as NSString).expandingTildeInPath
            case "--": prompt += rest; rest = []
            default:
                guard !a.hasPrefix("--") else { throw Failure(description: "There's no \(a) option for a schedule.") }
                prompt.append(a)
            }
        }
        let text = prompt.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure(description: "Give the prompt to run.") }
        let when: Schedule.When
        switch (every, at) {
        case (let s?, nil):
            guard days.isEmpty else { throw Failure(description: "--on goes with --at.") }
            when = .every(s)
        case (nil, let t?): when = .at(hour: t.0, minute: t.1, weekdays: days.sorted())
        case (nil, nil): throw Failure(description: "Say when: --every 1h, or --at 09:30.")
        default: throw Failure(description: "Give --every or --at, not both.")
        }
        // D5: a dollar limit to start. A /goal or /loop prompt has its own, which it checks here as it would at its run.
        if let (command, arguments) = SlashCommands.parse(text), ["goal", "loop"].contains(command) {
            guard limit == nil else { throw Failure(description: "A /\(command) prompt has its own --limit; leave it off the schedule.") }
            let (r, refusal) = command == "goal" ? RepeatRun.goal(arguments, spentBefore: 0) : RepeatRun.loop(arguments, spentBefore: 0)
            if r == nil { throw Failure(description: refusal ?? "The /\(command) prompt isn't valid.") }
        } else if limit == nil {
            throw Failure(description: "A scheduled run goes unwatched, so it needs a dollar limit: add --limit DOLLARS (a local model's runs count nothing).")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            throw Failure(description: "\(folder) isn't a folder.")
        }
        return Schedule(name: name, when: when, prompt: text, folder: folder, limit: limit, steps: steps, time: time, model: model,
                        mode: mode, program: program, environment: environment)
    }

    /// Every schedule's plist in the LaunchAgents folder, by name.
    public static func list(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Schedule] {
        let dir = agentsDirectory(home: home)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.filter { $0.hasPrefix(labelPrefix) && $0.hasSuffix(".plist") }.sorted().compactMap { file in
            guard let data = FileManager.default.contents(atPath: dir.appending(path: file).path),
                  let p = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
            return Schedule(plist: p)
        }
    }

    /// Writes its plist and loads it (one of the same name is replaced).
    public static func add(_ s: Schedule, home: URL = FileManager.default.homeDirectoryForCurrentUser, launchctl: Launchctl = .system) throws {
        let fm = FileManager.default
        let url = plistURL(s.name, home: home), log = logURL(s.name, home: home)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) { _ = launchctl.run(["bootout", Launchctl.domain + "/" + s.label]) }
        let data = try PropertyListSerialization.data(fromPropertyList: s.plist(log: log), format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
        let (status, output) = launchctl.run(["bootstrap", Launchctl.domain, url.path])
        guard status == 0 else {
            try? fm.removeItem(at: url)
            throw Failure(description: "launchctl couldn't load it (\(status)): \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Unloads it and deletes its plist (its log stays).
    public static func remove(_ name: String, home: URL = FileManager.default.homeDirectoryForCurrentUser, launchctl: Launchctl = .system) throws {
        let url = plistURL(name, home: home)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure(description: "There's no schedule called \(name).") }
        _ = launchctl.run(["bootout", Launchctl.domain + "/" + labelPrefix + name])
        try FileManager.default.removeItem(at: url)
    }

    /// Starts it now.
    public static func runNow(_ name: String, home: URL = FileManager.default.homeDirectoryForCurrentUser, launchctl: Launchctl = .system) throws {
        guard FileManager.default.fileExists(atPath: plistURL(name, home: home).path) else { throw Failure(description: "There's no schedule called \(name).") }
        let (status, output) = launchctl.run(["kickstart", Launchctl.domain + "/" + labelPrefix + name])
        guard status == 0 else { throw Failure(description: "launchctl couldn't start it (\(status)): \(output.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    /// `schedule …` from the command line or `/schedule …` in a session: what to show. `folder`, `model` and `mode`:
    /// the defaults for `add` (the session's); `program`: the kurtkode that runs it, nil when there's none.
    public static func command(_ args: [String], folder: String, model: String?, mode: String?, program: String?,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser, launchctl: Launchctl = .system) -> (text: String, ok: Bool) {
        let verb = args.first ?? "list"
        do {
            switch verb {
            case "list":
                let all = list(home: home)
                return (all.isEmpty ? "No schedules. " + "schedule add NAME --every 1h --limit 1 \"PROMPT\" makes one." : all.map(\.line).joined(separator: "\n"), true)
            case "add":
                guard let program else {
                    return ("A schedule runs the kurtkode command-line program, which isn't installed: `make install-cli` puts it in ~/.local/bin.", false)
                }
                let s = try parseAdd(Array(args.dropFirst()), folder: folder, model: model, mode: mode, program: program)
                try add(s, home: home, launchctl: launchctl)
                var text = "Scheduled \(s.line)\nLog: \((logURL(s.name, home: home).path as NSString).abbreviatingWithTildeInPath)"
                if s.mode == nil || s.mode.flatMap({ modes[$0.lowercased()] }) == .ask {
                    text += "\nIt runs in ask mode unless Settings say otherwise, so actions that need approval are refused; --mode edits allows edits."
                }
                return (text, true)
            case "remove", "rm", "delete":
                guard args.count == 2 else { return ("schedule remove NAME", false) }
                try remove(args[1], home: home, launchctl: launchctl)
                return ("Removed the schedule \(args[1]).", true)
            case "run":
                guard args.count == 2 else { return ("schedule run NAME", false) }
                try runNow(args[1], home: home, launchctl: launchctl)
                return ("Started \(args[1]); its output goes to \((logURL(args[1], home: home).path as NSString).abbreviatingWithTildeInPath).", true)
            case "log":
                guard args.count == 2 else { return ("schedule log NAME", false) }
                guard let data = FileManager.default.contents(atPath: logURL(args[1], home: home).path) else { return ("\(args[1]) hasn't written a log yet.", true) }
                let text = String(decoding: data, as: UTF8.self)
                return (String(text.suffix(4000)), true)
            case "help", "--help", "-h":
                return (usage, true)
            default:
                return ("There's no `schedule \(verb)`.\n\n" + usage, false)
            }
        } catch {
            return ("\(error)", false)
        }
    }
}
