import AgentCore
import Foundation

/// `kurtkode recommended` (U9): the short list of add-ons in `Recommended.all`, and adding one.
public enum RecommendedCommands {
    static let usage = """
        kurtkode recommended                      the list, and which are added
        kurtkode recommended add NAME [--yes]
        kurtkode recommended add github [--client-id ID] [--callback-port PORT]

        context7 and github are MCP servers, added to your ~/.kurtkode/mcp.json. superpowers is a Claude Code plugin
        (kurtkode plugin): its hook waits for your approval. spec-kit is set up in the current folder by running its own
        installer (uvx, a pinned version), which writes .specify/ and .claude/skills/speckit-* there; it asks first,
        unless --yes.
        """

    public static func run(_ args: [String], catalog: [Recommended] = Recommended.all, store: PluginStore = PluginStore(),
                           folder: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                           path: String? = nil, confirm: (String) -> Bool = PluginCommands.askYesNo,
                           stream: @escaping @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) },
                           out: (String) -> Void) async -> Int32 {
        switch args.first {
        case nil, "list":
            guard args.count <= 1 else { out(usage + "\n"); return 2 }
            out(list(catalog, home: store.home, folder: folder))
            return 0
        case "add":
            var rest = Array(args.dropFirst()), yes = false, clientID: String?, port: Int?, names: [String] = []
            while !rest.isEmpty {
                let a = rest.removeFirst()
                switch a {
                case "--yes", "-y": yes = true
                case "--client-id":
                    guard !rest.isEmpty else { out(usage + "\n"); return 2 }
                    clientID = rest.removeFirst()
                case "--callback-port":
                    guard let p = rest.first.flatMap({ Int($0) }), (1...65535).contains(p) else { out("--callback-port takes a port number.\n"); return 2 }
                    rest.removeFirst()
                    port = p
                default: names.append(a)
                }
            }
            guard names.count == 1 else { out(usage + "\n"); return 2 }
            guard let entry = Recommended.named(names[0], in: catalog) else {
                out("There's no \(names[0]) on the list: " + catalog.map(\.id).joined(separator: ", ") + ".\n")
                return 1
            }
            var isServer = false
            if case .mcpServer = entry.kind { isServer = true }
            if (clientID != nil || port != nil) && !isServer {
                out("--client-id and --callback-port are for an MCP server's sign-in app.\n")
                return 2
            }
            return await add(entry, yes: yes, clientID: clientID, port: port, store: store, folder: folder, path: path,
                             confirm: confirm, stream: stream, out: out)
        case "help", "--help", "-h":
            out(usage + "\n")
            return 0
        default:
            out(usage + "\n")
            return 2
        }
    }

    static func list(_ catalog: [Recommended], home: URL, folder: URL) -> String {
        catalog.map { r in
            let state: String = switch r.state(home: home, project: folder) {
            case .notAdded: "not added"
            case .added(let how): "added: " + how
            case .needsProject: "per project"
            }
            return "\(r.id)  (\(r.kindLabel), \(state))\n    \(r.summary)\n    \(r.homepage)"
        }.joined(separator: "\n") + "\n\nkurtkode recommended add NAME adds one.\n"
    }

    static func add(_ entry: Recommended, yes: Bool, clientID: String?, port: Int?, store: PluginStore, folder: URL,
                    path: String?, confirm: (String) -> Bool, stream: @escaping @Sendable (String) -> Void,
                    out: (String) -> Void) async -> Int32 {
        do {
            switch entry.kind {
            case .mcpServer(let config):
                let c = Recommended.withSignInApp(config, clientID: clientID, callbackPort: port)
                out(try Recommended.addServer(entry.id, c, home: store.home) + " It starts with your next chat.\n")
            case .plugin(let source):
                if case .added = entry.state(home: store.home) {
                    out("\(entry.id) is installed already (kurtkode plugin update \(entry.id) gets the newest).\n")
                    return 0
                }
                let installed = try await Plugins.add(source, store: store)
                out("Added \(installed.plugin.name)\(installed.plugin.version.map { " " + $0 } ?? "") from \(installed.plugin.record.source).\n")
                out(PluginCommands.summary(installed.plugin) + "\n")
                PluginCommands.report(installed, autoYes: yes, store: store, confirm: confirm, out: out)
            case .projectSetup(let command, _):
                if case .added(let how) = entry.state(home: store.home, project: folder) {
                    out("\(entry.id) is \(how) already.\n")
                    return 0
                }
                out("This runs, in \(folder.path):\n  \(Recommended.display(command))\n"
                    + "It downloads \(entry.title) and runs it as you (not in the sandbox), and it writes into this folder.\n")
                guard yes || confirm("Run it? [y/N] ") else {
                    out("Nothing was run.\n")
                    return 1
                }
                let result = try await Recommended.runSetup(command, in: folder, path: path ?? LoginShell.path(), onOutput: stream)
                guard result.ok else {
                    out("\n\(entry.title)'s setup failed (\(result.ending)); see its output above.\n")
                    return 1
                }
                guard case .added = entry.state(home: store.home, project: folder) else {
                    out("\n\(entry.title)'s setup finished, but its skills aren't where kurtkode looks (.claude/skills/speckit-*).\n")
                    return 1
                }
                out("\n\(entry.title) is set up in \(folder.lastPathComponent).\n")
            }
            out("Next: \(entry.next)\n")
            return 0
        } catch {
            out("kurtkode recommended: " + ((error as? ToolFailure)?.message ?? error.localizedDescription) + "\n")
            return 1
        }
    }
}
