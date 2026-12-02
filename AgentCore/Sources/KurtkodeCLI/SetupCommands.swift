import AgentCore
import Darwin
import Foundation

/// The commands only the terminal has, beside the shared `SlashCommands.builtIns`.
public enum CLICommands {
    public static let all: [SlashCommand] = [
        SlashCommand(name: "status", description: "Show the session, model, mode, context and spending"),
        SlashCommand(name: "resume", description: "List this project's sessions, or go on with one", argumentHint: "[N | id]"),
        SlashCommand(name: "copy", description: "Copy the last reply to the clipboard"),
        SlashCommand(name: "export", description: "Save the conversation as Markdown", argumentHint: "[file]"),
        SlashCommand(name: "worktrees", description: "List this project's worktrees"),
    ]

    public static var names: [String] { all.map(\.name) + ["exit"] }
}

/// `kurtkode endpoint` and `kurtkode doctor`: setting up without the app.
public enum SetupCommands {
    public static let names: Set<String> = ["endpoint", "doctor", "worktree", "search", "mcp", "plugin", "recommended"]

    static let endpointUsage = """
        kurtkode endpoint list
        kurtkode endpoint add NAME URL [--key-env VARIABLE | --key-from-env | --no-key]
        kurtkode endpoint remove NAME
        kurtkode endpoint login chatgpt
        kurtkode endpoint logout chatgpt

        login chatgpt signs in with your ChatGPT account in the browser, so that requests on the "ChatGPT" endpoint use
        your ChatGPT plan (Plus, Pro or Go) instead of an API key: -m ChatGPT:MODEL. logout ends that sign-in.

        add saves a server the app and the command line share. Its API key is read from VARIABLE, or asked for at the
        terminal without showing it, and kept in the Keychain; never on the command line. A local server needs --no-key.
        --key-from-env saves no key: each run reads it from KURTKODE_API_KEY_<NAME> (or ANTHROPIC_API_KEY and the like),
        for CI.
        """

    public static func run(_ arguments: [String], settings: AppSettings, readKey: (String) -> String? = readHidden,
                           saveKey: (String, UUID) throws -> Void = { try KeychainStore().setAPIKey($0, for: $1) },
                           out: (String) -> Void) async -> Int32 {
        switch arguments.first {
        case "doctor": return await doctor(settings: settings, out: out)
        case "worktree": return await worktree(Array(arguments.dropFirst()), folder: URL(fileURLWithPath: FileManager.default.currentDirectoryPath), out: out)
        case "search": return search(Array(arguments.dropFirst()), settings: settings, readKey: readKey, out: out)
        case "mcp": return await mcp(Array(arguments.dropFirst()), settings: settings, readKey: readKey, out: out)
        case "plugin": return await PluginCommands.run(Array(arguments.dropFirst()), out: out)
        case "recommended": return await RecommendedCommands.run(Array(arguments.dropFirst()), out: out)
        default:
            let rest = Array(arguments.dropFirst())
            if rest.count == 2, rest[1].lowercased() == "chatgpt", rest[0] == "login" || rest[0] == "logout" {
                return await chatGPT(signIn: rest[0] == "login", settings: settings, out: out)
            }
            return endpoint(rest, settings: settings, readKey: readKey, saveKey: saveKey, out: out)
        }
    }

    // MARK: search

    static let searchUsage = """
        kurtkode search                 show the search service web_search uses
        kurtkode search brave [--key-env VARIABLE]
        kurtkode search off

        brave gives models without their provider's own search a web_search tool backed by Brave's Search API
        (api-dashboard.search.brave.com; billed per search). The key is read from VARIABLE, or asked for at the terminal
        without showing it, and kept in the Keychain; never on the command line. BRAVE_API_KEY in the environment is
        used instead of the saved key. off stops offering the tool and forgets the key.
        """

    /// `kurtkode search`: the backend for `web_search` (U1), shared with the app's Settings.
    static func search(_ args: [String], settings: AppSettings, readKey: (String) -> String?,
                       saveKey: (String) throws -> Void = { try WebSearchTool.keys.setSecret($0, account: WebSearchTool.braveAccount) },
                       removeKey: () -> Void = { WebSearchTool.keys.removeSecret(account: WebSearchTool.braveAccount) },
                       out: (String) -> Void) -> Int32 {
        let key = RunSettings.Key.searchBackend
        switch args.first {
        case nil:
            let backend = settings.run.searchBackend
            let env = settings.environmentValue("BRAVE_API_KEY") != nil
            out(backend == "brave" ? "web_search uses Brave Search" + (env ? " (with BRAVE_API_KEY from the environment).\n" : ".\n")
                : env ? "web_search uses Brave Search with BRAVE_API_KEY from the environment (nothing saved).\n"
                : "No search service is set up: only models with their provider's own search can search the web.\n")
            return 0
        case "off":
            settings.defaults.removeObject(forKey: key)
            removeKey()
            out("web_search is off; the saved Brave key is forgotten.\n")
            return 0
        case "brave":
            var value: String?
            if args.count == 3, args[1] == "--key-env" {
                guard let v = settings.environmentValue(args[2]) else { out("\(args[2]) isn't set.\n"); return 1 }
                value = v
            } else if args.count == 1 {
                value = readKey("Brave Search API key: ")
            } else {
                out(searchUsage + "\n")
                return 2
            }
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                out("No key given; nothing changed.\n")
                return 1
            }
            do { try saveKey(value) } catch { out("Couldn't save the key: \(error.localizedDescription)\n"); return 1 }
            settings.defaults.set("brave", forKey: key)
            out("web_search uses Brave Search from the next run, for models without their own search.\n")
            return 0
        case "--help", "-h", "help":
            out(searchUsage + "\n")
            return 0
        default:
            out(searchUsage + "\n")
            return 2
        }
    }

    // MARK: mcp

    static let mcpUsage = """
        kurtkode mcp tools              show how MCP tools are offered
        kurtkode mcp tools automatic|native|deferred
        kurtkode mcp login SERVER [--client-secret]
        kurtkode mcp logout SERVER

        native offers each MCP tool to the model by name. deferred offers two tools instead, mcp_search and mcp_call,
        and lists the tools' names in the conversation, so the tool list (and the prompt cache) stays the same while
        servers start and stop. automatic, the default, defers once the servers' tool schemas pass \(MCPOffer.threshold)
        tokens, and from then on in that session. The app's Settings → MCP sets the same thing.

        login signs in to a remote (http) server that asks for OAuth, in the browser, and keeps the sign-in in the
        Keychain; logout deletes it. A server whose authorization server doesn't let apps register themselves needs an
        app registered there, named in its config as "oauth": {"clientId": "…"}; --client-secret asks for that app's
        secret without showing it.
        """

    /// `kurtkode mcp`: MCP settings shared with the app's Settings → MCP.
    static func mcp(_ args: [String], settings: AppSettings, readKey: (String) -> String? = readHidden,
                    out: (String) -> Void) async -> Int32 {
        let key = RunSettings.Key.mcpToolMode
        switch (args.first, args.count) {
        case ("login", 2), ("login", 3) where args.count == 2 || args[2] == "--client-secret":
            return await mcpLogin(args[1], askSecret: args.count == 3, settings: settings, readKey: readKey, out: out)
        case ("logout", 2):
            return await mcpLogout(args[1], settings: settings, out: out)
        case ("tools", 1):
            let mode = settings.run.mcpToolMode
            out("MCP tools are offered " + Self.describe(mode) + ".\n")
            return 0
        case ("tools", 2):
            guard let mode = MCPToolMode(rawValue: args[1]) else { out(mcpUsage + "\n"); return 2 }
            if mode == .automatic { settings.defaults.removeObject(forKey: key) } else { settings.defaults.set(mode.rawValue, forKey: key) }
            out("MCP tools are offered " + Self.describe(mode) + ", from the next run.\n")
            return 0
        case ("--help", _), ("-h", _), ("help", _):
            out(mcpUsage + "\n")
            return 0
        default:
            out(mcpUsage + "\n")
            return 2
        }
    }

    /// The server named in the user's or this folder's MCP config, when it's a remote one kurtkode may sign in to.
    static func remoteServer(_ name: String, settings: AppSettings, out: (String) -> Void) -> MCPServerEntry? {
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let entries: [MCPServerEntry]
        do { entries = try MCPConfigFile.load(workspace: folder) }
        catch { out("\(error.localizedDescription)\n"); return nil }
        guard let entry = entries.first(where: { $0.name == name }) else {
            out("No MCP server named \(name) in ~/.kurtkode/mcp.json or this folder's .mcp.json"
                + (entries.isEmpty ? ".\n" : " (there's " + entries.map(\.name).joined(separator: ", ") + ").\n"))
            return nil
        }
        guard entry.config.isHTTP, entry.config.url != nil else { out("\(name) isn't a remote (http) server, so it has no sign-in.\n"); return nil }
        guard settings.mcpApprovals.isApproved(entry, workspace: folder) else {
            out("\(name) is this project's server and hasn't been approved yet: start kurtkode here (or open the project in the "
                + "app) and approve it first.\n")
            return nil
        }
        return entry
    }

    static func mcpLogin(_ name: String, askSecret: Bool, settings: AppSettings, readKey: (String) -> String?,
                         store: MCPOAuth.Store = MCPOAuth.Store(), session: URLSession = .shared,
                         open: @escaping @Sendable (URL) -> Void = { BrowserOpener.open($0) }, out: (String) -> Void) async -> Int32 {
        guard let entry = remoteServer(name, settings: settings, out: out), let url = entry.config.url else { return 1 }
        var secret: String?
        if askSecret {
            guard entry.config.oauth?.clientId != nil else {
                out("--client-secret is for an app registered with the server's authorization server: put its client id in "
                    + "\(name)'s config as \"oauth\": {\"clientId\": \"…\"} first.\n")
                return 2
            }
            guard let s = readKey("Client secret for \(name)'s app: "), !s.trimmingCharacters(in: .whitespaces).isEmpty else {
                out("No secret given; nothing changed.\n")
                return 1
            }
            secret = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let credentials: MCPOAuth.Credentials
        do {
            // The URL is needed while the sign-in waits, so status lines go straight to the terminal.
            credentials = try await MCPOAuth.signIn(server: name, config: entry.config, previous: store.load(server: name, url: url),
                                                    clientSecret: secret, session: session,
                                                    status: { _ = try? FileHandle.standardOutput.write(contentsOf: Data(($0 + "\n").utf8)) },
                                                    open: open)
            try store.save(credentials, server: name, url: url)
        } catch {
            out("Not signed in: \(error.localizedDescription)\n")
            return 1
        }
        // Check the sign-in works: connect and list the tools.
        let source = MCPOAuth.TokenSource(server: name, url: url, store: store, session: session)
        let client = MCPClient(transport: HTTPTransport(url: URL(string: url)!, headers: entry.config.headers ?? [:], session: session,
                                                        authorizer: { try await source.token(rejected: $0) }))
        let host = URL(string: url)?.host() ?? url
        do {
            _ = try await client.connect(timeout: 30)
            let tools = try await client.listTools()
            await client.close()
            out("Signed in to \(name) (\(host)) as kurtkode, with \(credentials.scopes.isEmpty ? "the server's default access" : "scopes " + credentials.scopes.joined(separator: " ")): \(tools.count) tool\(tools.count == 1 ? "" : "s").\n")
        } catch {
            await client.close()
            out("Signed in to \(name) (\(host)), but connecting with the new sign-in failed: \(error.localizedDescription)\n")
            return 1
        }
        if ProcessInfo.processInfo.environment["KURTKODE_NO_KEYCHAIN"] == "1" {
            out("KURTKODE_NO_KEYCHAIN=1: the sign-in isn't kept after this command.\n")
        }
        return 0
    }

    static func mcpLogout(_ name: String, settings: AppSettings, store: MCPOAuth.Store = MCPOAuth.Store(),
                          session: URLSession = .shared, out: (String) -> Void) async -> Int32 {
        guard let entry = remoteServer(name, settings: settings, out: out), let url = entry.config.url else { return 1 }
        guard store.load(server: name, url: url) != nil else { out("You aren't signed in to \(name).\n"); return 0 }
        let note = await MCPOAuth.signOut(server: name, url: url, store: store, session: session)
        out("Signed out of \(name); its sign-in is deleted.\n" + (note.map { $0 + "\n" } ?? ""))
        return 0
    }

    static func describe(_ mode: MCPToolMode) -> String {
        switch mode {
        case .automatic: "each by name until their schemas pass \(MCPOffer.threshold) tokens, then through mcp_search and mcp_call (automatic)"
        case .native: "each by name (native)"
        case .deferred: "through mcp_search and mcp_call (deferred)"
        }
    }

    // MARK: ChatGPT plan

    /// `kurtkode endpoint login|logout chatgpt`: Sign in with ChatGPT (`ChatGPTPlan`), keeping the credentials in the
    /// Keychain under the "ChatGPT" endpoint, which is added the first time.
    static func chatGPT(signIn: Bool, settings: AppSettings, store: any ChatGPTPlan.Store = ChatGPTPlan.defaultStore,
                        open: @escaping @Sendable (URL) -> Void = openInBrowser, out: (String) -> Void) async -> Int32 {
        let file = EndpointStore(fileURL: settings.support.appending(path: "endpoints.json"))
        let loaded = file.loadChecked()
        if loaded.unreadable, let problem = loaded.problem {
            out("Nothing changed: \(problem).\n")
            return 1
        }
        var list = loaded.value
        let existing = list.first { $0.kind == .chatgpt }
        guard signIn else {
            guard let e = existing else { out("You aren't signed in with ChatGPT.\n"); return 0 }
            let note = await ChatGPTPlan.signOut(account: e.id.uuidString, store: store)
            out("Signed out of ChatGPT; requests on \(e.name) won't use your plan until you sign in again.\n" + (note.map { $0 + "\n" } ?? ""))
            return 0
        }
        let e = existing ?? Endpoint(name: "ChatGPT", kind: .chatgpt, baseURL: ChatGPTPlan.baseURL)
        let previous = store.load(e.id.uuidString)
        out("Opening your browser to sign in with ChatGPT. Waiting for it (Ctrl-C to stop)…\n")
        let credentials: ChatGPTPlan.Credentials
        do {
            credentials = try await ChatGPTPlan.signIn(hostID: ChatGPTPlan.hostID(in: settings.support), previous: previous, open: open)
            try store.save(credentials, account: e.id.uuidString)
        } catch {
            out("Not signed in: \(error.localizedDescription)\n")
            return 1
        }
        if existing == nil {
            list.append(e)
            do { try file.save(list) } catch { out("Signed in, but couldn't add the endpoint: \(error.localizedDescription)\n"); return 1 }
        }
        let who = credentials.email ?? "your ChatGPT account"
        guard credentials.usesPlan else {
            out("Signed in as \(who), but without permission to use your plan, so kurtkode won't send requests through it. "
                + "Sign in again and allow plan use to turn it on.\n")
            return 0
        }
        out("Signed in as \(who). Requests on the \(e.name) endpoint now use your ChatGPT plan: -m \(e.name):MODEL.\n")
        if previous?.usesPlan != true { out(ChatGPTPlan.firstUseNotice + "\n") }
        if let models = try? await ChatClient(endpoint: e).models(), !models.isEmpty {
            out("Models on your plan: " + models.map(\.id).joined(separator: ", ") + "\n")
        }
        return 0
    }

    /// Opens a URL in the user's default browser.
    @Sendable static func openInBrowser(_ url: URL) { BrowserOpener.open(url) }

    // MARK: worktree

    static let worktreeUsage = """
        kurtkode worktree list
        kurtkode worktree remove NAME [--force] [--delete-branch]

        Sessions start in a worktree with kurtkode -w NAME. remove refuses a worktree with uncommitted files unless --force.
        Its branch stays, with its commits, unless --delete-branch.
        """

    static func worktree(_ args: [String], folder: URL, out: (String) -> Void) async -> Int32 {
        let repo = GitRepo(root: folder)
        do {
            switch args.first {
            case "list":
                out(try await describeWorktrees(repo) + "\n")
                return 0
            case "remove":
                let words = args.dropFirst().filter { !$0.hasPrefix("--") }
                guard words.count == 1 else {
                    out(worktreeUsage + "\n")
                    return 2
                }
                guard let w = try await repo.worktrees().first(where: { $0.name == words[0] && !$0.isMain }) else {
                    out("There's no worktree called \(words[0]).\n")
                    return 1
                }
                let state = try await repo.worktreeState(w)
                let delete = args.contains("--delete-branch")
                if delete, state.unmerged > 0, !args.contains("--force") {
                    out("\(w.branch ?? w.name) has \(state.unmerged) commit\(state.unmerged == 1 ? "" : "s") on no other branch. Add --force to delete them.\n")
                    return 1
                }
                try await repo.removeWorktree(w, force: args.contains("--force"), deleteBranch: delete)
                out("Removed \(w.name)." + (delete ? "\n" : " Its branch \(w.branch ?? "") stays.\n"))
                return 0
            default:
                out(worktreeUsage + "\n")
                return args.first == "--help" || args.first == "-h" ? 0 : 2
            }
        } catch {
            out("\(error.localizedDescription)\n")
            return 1
        }
    }

    /// One line a worktree, with what it holds.
    public static func describeWorktrees(_ repo: GitRepo) async throws -> String {
        var lines: [String] = []
        for w in try await repo.worktrees() where !w.isMain {
            let s = try await repo.worktreeState(w)
            var notes: [String] = []
            if s.uncommitted > 0 { notes.append("\(s.uncommitted) uncommitted") }
            if s.ignored > 0 { notes.append("\(s.ignored) ignored") }
            if s.unmerged > 0 { notes.append("\(s.unmerged) unmerged") }
            lines.append("\(w.name)  \(w.branch ?? "detached")" + (notes.isEmpty ? "" : "  " + notes.joined(separator: ", ")))
        }
        return lines.isEmpty ? "No worktrees." : lines.joined(separator: "\n")
    }

    // MARK: endpoint

    static func endpoint(_ args: [String], settings: AppSettings, readKey: (String) -> String?,
                         saveKey: (String, UUID) throws -> Void, out: (String) -> Void) -> Int32 {
        let store = EndpointStore(fileURL: settings.support.appending(path: "endpoints.json"))
        let loaded = store.loadChecked()
        var list = loaded.value
        // A file that can't be read isn't saved over: saving the list read from it would drop every endpoint it holds.
        if loaded.unreadable, args.first == "add" || args.first == "remove", let problem = loaded.problem {
            out("Nothing changed: \(problem). Fix it, or move it aside to start over, then try again.\n")
            return 1
        }
        switch args.first {
        case "list":
            if let problem = loaded.problem { out("Note: \(problem).\n") }
            for e in list {
                out("\(e.name)  \(e.baseURL.absoluteString)  \(e.kind.rawValue)\(e.usesAPIKey ? "  key" : "")\n")
            }
            return 0
        case "add":
            var words: [String] = [], keyEnv: String?, noKey = false, keyFromEnv = false
            var rest = args.dropFirst()
            while let a = rest.popFirst() {
                if a == "--key-env" { keyEnv = rest.popFirst() }
                else if a == "--no-key" { noKey = true }
                else if a == "--key-from-env" { keyFromEnv = true }
                else { words.append(a) }
            }
            guard words.count == 2, let url = URL(string: words[1]), url.scheme?.hasPrefix("http") == true else {
                out(endpointUsage + "\n")
                return 2
            }
            guard !list.contains(where: { $0.name.lowercased() == words[0].lowercased() }) else {
                out("There's already an endpoint called \(words[0]).\n")
                return 1
            }
            var key: String?
            if let keyEnv {
                key = settings.environmentValue(keyEnv)
                guard key != nil else {
                    out("\(keyEnv) isn't set.\n")
                    return 1
                }
            } else if !noKey && !keyFromEnv {
                key = readKey("API key for \(words[0]) (not shown; Enter for none): ")
            }
            var e = Endpoint(name: words[0], kind: Endpoint.detectedKind(url), baseURL: Endpoint.normalizedBaseURL(url))
            // --key-from-env (CI, U16's GitHub Action): a key, read from the environment at each run; nothing saved.
            e.usesAPIKey = key?.isEmpty == false || keyFromEnv
            if let key, !key.isEmpty {
                do { try saveKey(key, e.id) } catch {
                    out("Couldn't save the key: \(error.localizedDescription)\n")
                    return 1
                }
            }
            list.append(e)
            do { try store.save(list) } catch {
                out("Couldn't save: \(error.localizedDescription)\n")
                return 1
            }
            out("Added \(e.name). Use it with -m \(e.name):MODEL." + (keyFromEnv ? " Its key comes from KURTKODE_API_KEY_"
                + e.name.uppercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined() + "." : "") + "\n")
            return 0
        case "remove":
            guard args.count == 2, let i = list.firstIndex(where: { $0.name.lowercased() == args[1].lowercased() }) else {
                out(args.count == 2 ? "There's no endpoint called \(args[1]).\n" : endpointUsage + "\n")
                return args.count == 2 ? 1 : 2
            }
            guard list[i].id != Endpoint.localLMStudio.id else {
                out("This Mac's server stays on the list.\n")
                return 1
            }
            list.remove(at: i)
            do { try store.save(list) } catch {
                out("Couldn't save: \(error.localizedDescription)\n")
                return 1
            }
            out("Removed \(args[1]). Its Keychain entry, if any, stays until the app's Settings removes it.\n")
            return 0
        default:
            out(endpointUsage + "\n")
            return args.first == "--help" || args.first == "-h" ? 0 : 2
        }
    }

    /// Reads a line without showing it; nil without a terminal.
    public static func readHidden(_ prompt: String) -> String? {
        guard isatty(STDIN_FILENO) == 1 else { return nil }
        _ = try? FileHandle.standardError.write(contentsOf: Data(prompt.utf8))
        var saved = termios()
        tcgetattr(STDIN_FILENO, &saved)
        var quiet = saved
        quiet.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &quiet)
        defer {
            tcsetattr(STDIN_FILENO, TCSANOW, &saved)
            _ = try? FileHandle.standardError.write(contentsOf: Data("\n".utf8))
        }
        return readLine()
    }

    // MARK: doctor

    struct Check {
        var ok: Bool?                   // nil: only a note
        var text: String
    }

    /// What can be looked at without spending anything or reading a key from the Keychain (which would put up a prompt).
    static func doctor(settings: AppSettings, out: (String) -> Void) async -> Int32 {
        var checks: [Check] = []
        let fm = FileManager.default
        for tool in ["/usr/bin/sandbox-exec", "/usr/bin/git"] {
            checks.append(Check(ok: fm.isExecutableFile(atPath: tool), text: tool))
        }
        let support = settings.support
        checks.append(Check(ok: fm.fileExists(atPath: support.path) ? fm.isWritableFile(atPath: support.path) : true,
                            text: "data folder \(support.path)"))
        let term = ProcessInfo.processInfo.environment["TERM"] ?? "none"
        checks.append(Check(ok: nil, text: "terminal \(term); live screen \(TerminalUI.available ? "available" : "off (--plain)")"))
        for e in settings.endpoints {
            if e.kind == .chatgpt { checks.append(chatGPTCheck(e)); continue }
            checks.append(await reach(e))
        }
        checks.append(Check(ok: nil, text: "default model \(settings.defaultModel) on \(settings.defaultEndpoint.name)"))
        if let stale = PriceList.staleness() { checks.append(Check(ok: nil, text: stale)) }
        var problems = 0
        for c in checks {
            let mark = c.ok == nil ? "·" : c.ok == true ? "✓" : "✗"
            if c.ok == false { problems += 1 }
            out("\(mark) \(c.text)\n")
        }
        out(problems == 0 ? "All good.\n" : "\(problems) problem\(problems == 1 ? "" : "s").\n")
        return problems == 0 ? 0 : 1
    }

    /// Where a ChatGPT sign-in stands: who, whether the plan may be used, and when the access token lapses.
    static func chatGPTCheck(_ e: Endpoint, store: any ChatGPTPlan.Store = ChatGPTPlan.defaultStore, now: Date = Date()) -> Check {
        guard let c = store.load(e.id.uuidString), !c.accessToken.isEmpty else {
            return Check(ok: false, text: "\(e.name): not signed in (kurtkode endpoint login chatgpt)")
        }
        guard c.usesPlan else { return Check(ok: false, text: "\(e.name): signed in as \(c.email ?? "?") without plan use (sign in again and allow it)") }
        let minutes = Int(c.expiresAt.timeIntervalSince(now) / 60)
        let token = minutes > 0 ? "access token good for \(minutes) more minutes" : "access token lapsed (refreshed on the next request)"
        return Check(ok: c.refreshToken != nil, text: "\(e.name): ChatGPT plan as \(c.email ?? "?"), client \(c.clientID); \(token)")
    }

    /// A server answers at all: its model list, read without a key. A refusal still means it's there.
    static func reach(_ e: Endpoint) async -> Check {
        var request = URLRequest(url: e.baseURL.appending(path: "models"))
        request.timeoutInterval = 3
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return Check(ok: true, text: "\(e.name) answers (HTTP \(code))\(e.usesAPIKey ? "; key not checked" : "")")
        } catch {
            // A local server that's off is normal when hosted models are used.
            return Check(ok: e.isLocal ? nil : false, text: "\(e.name) doesn't answer: \(error.localizedDescription)")
        }
    }
}
