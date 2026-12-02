import AgentCore
import Darwin
import Foundation

/// `kurtkode plugin …` (U8): Claude Code plugins, installed for the user under ~/.kurtkode/plugins.
public enum PluginCommands {
    static let usage = """
        kurtkode plugin list
        kurtkode plugin add SOURCE [--yes]    SOURCE: a git URL, owner/repo on GitHub, or a folder
        kurtkode plugin info NAME
        kurtkode plugin update NAME | --all
        kurtkode plugin remove NAME
        kurtkode plugin enable NAME | disable NAME
        kurtkode plugin approve NAME

        A plugin bundles skills, commands, agents, hooks and MCP servers in Claude Code's format. Nothing in it runs when
        it's added. Its skills, commands and agents load once it's added; its hooks and MCP servers, which run on your
        Mac as you, outside the sandbox, only once you approve them: add asks at the terminal (--yes approves what it
        shows), and so does the first session that finds them waiting. An update that changes them asks again.
        """

    public static func run(_ args: [String], store: PluginStore = PluginStore(), confirm: (String) -> Bool = askYesNo,
                           out: (String) -> Void) async -> Int32 {
        let rest = Array(args.dropFirst())
        do {
            switch (args.first, rest.count) {
            case ("list", 0), (nil, 0):
                out(list(Plugins.installed(home: store.home), store: store))
            case ("info", 1):
                out(info(try plugin(rest[0], store: store)))
            case ("add", 1), ("add", 2) where rest.count == 1 || rest.contains("--yes"):
                let source = rest.first { $0 != "--yes" } ?? ""
                let installed = try await Plugins.add(source, store: store)
                out("Added \(installed.plugin.name)\(installed.plugin.version.map { " " + $0 } ?? "") from \(installed.plugin.record.source).\n")
                out(summary(installed.plugin) + "\n")
                report(installed, autoYes: rest.contains("--yes"), store: store, confirm: confirm, out: out)
            case ("update", 1):
                let names = rest[0] == "--all" ? store.records().map(\.name) : [rest[0]]
                for name in names {
                    let (installed, changed) = try await Plugins.update(name, store: store)
                    out("\(name): " + (changed ? "updated" : "no new commit") + (installed.plugin.version.map { " (\($0))" } ?? "") + ".\n")
                    report(installed, autoYes: false, store: store, confirm: confirm, out: out)
                }
            case ("remove", 1):
                try Plugins.remove(rest[0], store: store)
                out("Removed \(rest[0]) and its data.\n")
            case ("enable", 1), ("disable", 1):
                try Plugins.setEnabled(rest[0], args[0] == "enable", store: store)
                out("\(rest[0]) is \(args[0] == "enable" ? "on" : "off").\n")
            case ("approve", 1):
                let p = try plugin(rest[0], store: store)
                guard p.needsApproval else { out("\(p.name) has no hooks or MCP servers: nothing to approve.\n"); return 0 }
                out("Approved for \(p.name) (they run on your Mac as you, outside the sandbox):\n")
                out(p.approvalLines.map { "  " + $0 }.joined(separator: "\n") + "\n")
                try Plugins.approve(p, store: store)
            default:
                out(usage + "\n")
                return args.first == "help" ? 0 : 2
            }
            return 0
        } catch {
            out("kurtkode plugin: " + ((error as? ToolFailure)?.message ?? error.localizedDescription) + "\n")
            return 1
        }
    }

    static func plugin(_ name: String, store: PluginStore) throws -> Plugin {
        guard let p = Plugins.installed(home: store.home).first(where: { $0.name == name.lowercased() }) else {
            throw ToolFailure("No plugin named \(name). kurtkode plugin list shows the installed ones.")
        }
        return p
    }

    /// After add or update: what the scan found, then the approval its hooks and servers need.
    static func report(_ installed: Plugins.Installed, autoYes: Bool, store: PluginStore, confirm: (String) -> Bool,
                       out: (String) -> Void) {
        let p = installed.plugin
        if !installed.warnings.isEmpty {
            out("Warning: invisible characters, which can hide instructions from you but not from a model, in:\n"
                + installed.warnings.prefix(20).map { "  " + $0 }.joined(separator: "\n") + "\n")
        }
        for problem in p.problems { out("Problem: \(problem)\n") }
        guard installed.approvalNeeded else { return }
        let again = p.record.approved != nil
        out((again ? "Its hooks or MCP servers changed since you approved them" : "It has hooks or MCP servers")
            + ", which run on your Mac as you, outside the sandbox:\n" + p.approvalLines.map { "  " + $0 }.joined(separator: "\n") + "\n")
        if autoYes || confirm("Allow them? [y/N] ") {
            do { try Plugins.approve(p, store: store); out("Approved.\n") }
            catch { out("Couldn't save the approval: \(error.localizedDescription)\n") }
        } else {
            out("Not approved: its skills, commands and agents load, its hooks and servers don't. kurtkode plugin approve \(p.name) "
                + "when you're ready.\n")
        }
    }

    static func summary(_ p: Plugin) -> String {
        "  " + p.contents + (p.notes.isEmpty ? "" : "\n" + p.notes.map { "  Skipped: " + $0 }.joined(separator: "\n"))
    }

    static func list(_ plugins: [Plugin], store: PluginStore) -> String {
        guard !plugins.isEmpty else {
            return "No plugins. kurtkode plugin add SOURCE installs one (a git URL, owner/repo, or a folder).\n"
        }
        return plugins.map { p in
            let state = !p.record.enabled ? "off" : !p.needsApproval ? "on" : p.isApproved ? "on, approved" : "on, hooks and servers waiting for approval"
            let scan = Plugins.invisibleCharacters(in: store.root(p.name)).isEmpty ? "" : "\n    Warning: invisible characters (kurtkode plugin info \(p.name))"
            return "\(p.name)\(p.version.map { " " + $0 } ?? "")  (\(state))\n    \(p.contents)"
                + (p.description.isEmpty ? "" : "\n    " + p.description) + scan
        }.joined(separator: "\n") + "\n"
    }

    static func info(_ p: Plugin) -> String {
        var lines = ["\(p.name)\(p.version.map { " " + $0 } ?? "")" + (p.record.enabled ? "" : " (off)"),
                     "Source: \(p.record.source)" + (p.record.commit.map { " at \($0.prefix(12))" } ?? ""),
                     "Folder: \(p.root.path)"]
        if !p.description.isEmpty { lines.append(p.description) }
        if !p.skills.isEmpty { lines.append("Skills: " + p.skills.map(\.name).joined(separator: ", ")) }
        if !p.commands.isEmpty { lines.append("Commands: " + p.commands.map { "/" + $0.name }.joined(separator: ", ")) }
        if !p.agents.isEmpty { lines.append("Agents: " + p.agents.map(\.name).joined(separator: ", ")) }
        if p.needsApproval {
            lines.append(p.isApproved ? "Hooks and MCP servers (approved):" : "Hooks and MCP servers (waiting for approval: kurtkode plugin approve \(p.name)):")
            lines += p.approvalLines.map { "  " + $0 }
        }
        lines += p.notes.map { "Skipped: " + $0 }
        lines += p.problems.map { "Problem: " + $0 }
        let scan = Plugins.invisibleCharacters(in: p.root)
        if !scan.isEmpty { lines.append("Invisible characters:"); lines += scan.prefix(40).map { "  " + $0 } }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A y/N question at the terminal; no at once when there is none.
    public static func askYesNo(_ prompt: String) -> Bool {
        guard isatty(STDIN_FILENO) == 1 else { return false }
        FileHandle.standardOutput.write(Data(prompt.utf8))
        return ["y", "yes"].contains((readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased())
    }
}
