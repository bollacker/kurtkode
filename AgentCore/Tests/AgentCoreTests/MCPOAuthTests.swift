import Foundation
import Testing
@testable import AgentCore

/// Runs mock_oauth_mcp_server.py (an OAuth-protected MCP server and its authorization server) with options; stops it
/// when released.
private final class FakeAuthServer: @unchecked Sendable {
    let process = Process()
    let stdin = Pipe()
    let log: URL
    var url: URL!
    var base: String { "http://127.0.0.1:\(url.port!)" }

    init(_ options: [String] = []) throws {
        let script = try #require(Bundle.module.url(forResource: "mock_oauth_mcp_server", withExtension: "py", subdirectory: "Fixtures"))
        log = FileManager.default.temporaryDirectory.appending(path: "kk-oauth-\(UUID().uuidString.prefix(8)).log")
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--log", log.path] + options
        process.standardInput = stdin
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        var line = Data()
        while !line.contains(0x0A) {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            line.append(chunk)
        }
        let port = try #require(String(decoding: line, as: UTF8.self).split(separator: " ").last
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        url = URL(string: "http://127.0.0.1:\(port)/mcp")!
    }

    /// The log's entries.
    var entries: [[String: Any]] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }
    func entries(_ key: String) -> [[String: Any]] { entries.compactMap { $0[key] as? [String: Any] } }

    func admin(_ what: String) async throws {
        var r = URLRequest(url: URL(string: base + "/admin/" + what)!)
        r.httpMethod = "POST"
        r.httpBody = Data()
        _ = try await URLSession.shared.data(for: r)
    }

    deinit {
        try? stdin.fileHandleForWriting.close()
        process.terminate()
        try? FileManager.default.removeItem(at: log)
    }
}

/// Stands in for the browser: loads the authorization page, whose redirect reaches kurtkode's loopback callback.
private let browser: @Sendable (URL) -> Void = { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } }

private func memoryStore() -> MCPOAuth.Store {
    MCPOAuth.Store(keychain: KeychainStore(service: "test.mcp-oauth", vault: SecretVault(backend: SecretVault.MemoryBackend(), lockFile: nil)))
}

/// A hub whose user config has `servers`, with its own sign-in store.
private func hub(_ servers: [String: MCPServerConfig], store: MCPOAuth.Store) throws -> (MCPHub, URL) {
    let home = FileManager.default.temporaryDirectory.appending(path: "kk-oauthhub-\(UUID().uuidString.prefix(8))")
    let file = MCPConfigFile.userFile(home: home)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(MCPConfigFile.File(mcpServers: servers)).write(to: file)
    let hub = MCPHub(workspace: nil, approvals: MCPApprovals(fileURL: home.appending(path: "a.json")), home: home,
                     token: { _ in nil }, oauth: store, lockDirectory: home.appending(path: "locks"))
    return (hub, home)
}

private func state(_ hub: MCPHub, _ name: String) async -> MCPHub.State? {
    await hub.statusList.first { $0.entry.name == name }?.state
}

private func call(_ hub: MCPHub, _ tool: String) async throws -> String {
    let t = try #require(await hub.allTools.first { $0.name == "mcp__remote__\(tool)" })
    let context = ToolContext(workspace: Workspace(root: FileManager.default.temporaryDirectory))
    return try await t.run(ToolArguments([:]), context: context).text
}

@Suite(.serialized) struct MCPOAuthTests {
    @Test func parsesChallenges() {
        let c = MCPOAuth.Challenge.parse(#"Basic realm="x", Bearer resource_metadata="https://a.example/.well-known/oauth-protected-resource/mcp", scope="read write", error="insufficient_scope", error_description="needs \"write\"""#)
        #expect(c == MCPOAuth.Challenge(resourceMetadata: "https://a.example/.well-known/oauth-protected-resource/mcp", scope: "read write",
                                        error: "insufficient_scope", errorDescription: "needs \"write\""))
        #expect(MCPOAuth.Challenge.parse("bearer scope=repo, Basic realm=y")?.scope == "repo")      // stops at the next scheme
        #expect(MCPOAuth.Challenge.parse("Bearer") == MCPOAuth.Challenge())
        #expect(MCPOAuth.Challenge.parse(#"Basic realm="x""#) == nil)
        #expect(MCPOAuth.Challenge.parse(nil) == nil)
    }

    @Test func discoveryURLsFollowTheSpecsOrder() {
        #expect(MCPOAuth.resourceMetadataURLs(for: URL(string: "https://api.example.com/mcp/?x=1")!).map(\.absoluteString)
                == ["https://api.example.com/.well-known/oauth-protected-resource/mcp/", "https://api.example.com/.well-known/oauth-protected-resource"])
        #expect(MCPOAuth.resourceMetadataURLs(for: URL(string: "https://mcp.example.com")!).map(\.absoluteString)
                == ["https://mcp.example.com/.well-known/oauth-protected-resource"])
        #expect(MCPOAuth.serverMetadataURLs(issuer: URL(string: "https://github.com/login/oauth")!).map(\.absoluteString)
                == ["https://github.com/.well-known/oauth-authorization-server/login/oauth",
                    "https://github.com/.well-known/openid-configuration/login/oauth",
                    "https://github.com/login/oauth/.well-known/openid-configuration"])
        #expect(MCPOAuth.serverMetadataURLs(issuer: URL(string: "https://auth.example.com/")!).map(\.absoluteString)
                == ["https://auth.example.com/.well-known/oauth-authorization-server", "https://auth.example.com/.well-known/openid-configuration"])
    }

    @Test func checksTheCallbacksStateAndIssuer() throws {
        let meta = MCPOAuth.ServerMetadata(issuer: "https://as.example", authorizationEndpoint: URL(string: "https://as.example/a")!,
                                           tokenEndpoint: URL(string: "https://as.example/t")!, registrationEndpoint: nil, revocationEndpoint: nil,
                                           scopesSupported: nil, pkceMethods: ["S256"], issParameterSupported: true)
        func code(_ query: String, _ m: MCPOAuth.ServerMetadata = meta) throws -> String {
            try MCPOAuth.code(from: URL(string: "http://127.0.0.1:1/callback?" + query)!, state: "s1", server: m)
        }
        #expect(try code("code=c&state=s1&iss=https%3A%2F%2Fas.example") == "c")
        #expect(throws: MCPOAuth.SignInError.stateMismatch) { try code("code=c&state=s2&iss=https%3A%2F%2Fas.example") }
        #expect(throws: MCPOAuth.SignInError.issMismatch) { try code("code=c&state=s1") }                     // required, absent
        #expect(throws: MCPOAuth.SignInError.issMismatch) { try code("error=access_denied&state=s1&iss=https%3A%2F%2Fevil") }
        var optional = meta
        optional.issParameterSupported = false
        #expect(try code("code=c&state=s1", optional) == "c")
        #expect(throws: MCPOAuth.SignInError.declined) { try code("error=access_denied&state=s1", optional) }
    }

    @Test func signsInWithRegistrationAndPKCEThenUsesTheToken() async throws {
        let server = try FakeAuthServer()
        let store = memoryStore()
        let (hub, home) = try hub(["remote": MCPServerConfig(type: "http", url: server.url.absoluteString)], store: store)
        defer { try? FileManager.default.removeItem(at: home) }
        await hub.reload()
        await hub.waitForStartup()
        guard case .needsLogin(let why)? = await state(hub, "remote") else { Issue.record("expected needsLogin"); return }
        #expect(why.contains("remote needs you to sign in: kurtkode mcp login remote"))

        try await hub.login("remote", timeout: 20, open: browser)
        #expect(await state(hub, "remote") == .ready)
        #expect(await hub.isSignedIn("remote"))
        let whoami = try await call(hub, "whoami")
        #expect(whoami.hasPrefix("client=dyn-") && whoami.hasSuffix("scopes=read offline_access"))

        let registration = try #require(server.entries("register").first)
        #expect(registration["application_type"] as? String == "native")
        #expect((registration["redirect_uris"] as? [String])?.first?.hasPrefix("http://127.0.0.1:4721") == true)
        let authorize = try #require(server.entries("authorize").first)
        #expect(authorize["code_challenge_method"] as? String == "S256")
        #expect(authorize["resource"] as? String == server.url.absoluteString)
        #expect(authorize["scope"] as? String == "read offline_access")              // the 401's scope, plus offline_access
        let token = try #require(server.entries("token").first)
        #expect(token["resource"] as? String == server.url.absoluteString)
        #expect(token["grant_type"] as? String == "authorization_code")

        // A second sign-in reuses the registration (same issuer, same redirect).
        try await hub.login("remote", timeout: 20, open: browser)
        #expect(server.entries("register").count == 1)

        // Signing out deletes it and tells the server; the server then needs a sign-in again.
        #expect(await hub.logout("remote") == nil)
        #expect(server.entries("revoke").count == 1)
        guard case .needsLogin? = await state(hub, "remote") else { Issue.record("expected needsLogin after logout"); return }
        await hub.shutdown()
    }

    @Test func findsTheWellKnownMetadataWithoutAHeader() async throws {
        let server = try FakeAuthServer(["--no-header", "--iss"])
        let c = try await MCPOAuth.signIn(server: "remote", config: MCPServerConfig(type: "http", url: server.url.absoluteString),
                                          previous: nil, timeout: 20, open: browser)
        #expect(c.issuer == server.base + "/auth")
        #expect(c.scopes == ["read", "write", "admin", "offline_access"])            // no challenge scope: all the server lists
        #expect(server.entries.compactMap { $0["get"] as? String }.first == "/.well-known/oauth-protected-resource/mcp")
    }

    @Test func refusesUnsafeServers() async throws {
        for (options, expected) in [(["--no-pkce"], "doesn't offer PKCE"), (["--wrong-issuer"], "metadata is for http://127.0.0.1:1/elsewhere"),
                                    (["--bad-iss"], "another authorization server")] {
            let server = try FakeAuthServer(options)
            do {
                _ = try await MCPOAuth.signIn(server: "remote", config: MCPServerConfig(type: "http", url: server.url.absoluteString),
                                              previous: nil, timeout: 20, open: browser)
                Issue.record("expected a refusal for \(options)")
            } catch {
                #expect(error.localizedDescription.contains(expected), "\(options): \(error.localizedDescription)")
            }
            #expect(server.entries("token").isEmpty)
        }
        do {
            _ = try await MCPOAuth.signIn(server: "remote", config: MCPServerConfig(type: "http", url: "http://example.com/mcp"),
                                          previous: nil, timeout: 5, open: browser)
            Issue.record("expected plain http to be refused")
        } catch { #expect(error.localizedDescription.contains("isn't https")) }
    }

    @Test func usesARegisteredAppAndItsSecret() async throws {
        let server = try FakeAuthServer(["--preregistered", "--github"])
        let url = server.url.absoluteString
        do {
            _ = try await MCPOAuth.signIn(server: "remote", config: MCPServerConfig(type: "http", url: url), previous: nil, timeout: 20, open: browser)
            Issue.record("expected no registration")
        } catch {
            #expect(error.localizedDescription.contains("doesn't let apps register themselves"))
            #expect(error.localizedDescription.contains("callback URL http://127.0.0.1:47213/callback, put it in remote's config as "
                                                        + "\"oauth\": {\"clientId\": \"…\", \"callbackPort\": 47213}"))
        }
        let config = MCPServerConfig(type: "http", url: url, oauth: .init(clientId: "kk-pre"))
        do {
            _ = try await MCPOAuth.signIn(server: "remote", config: config, previous: nil, timeout: 20, open: browser)
            Issue.record("expected the token server to want the secret")
        } catch {
            #expect(error.localizedDescription.contains("wrong client secret"))      // an error sent with HTTP 200
        }
        let c = try await MCPOAuth.signIn(server: "remote", config: config, previous: nil, clientSecret: "s3cret", timeout: 20, open: browser)
        #expect(c.clientID == "kk-pre" && c.clientSecret == "s3cret")
        #expect(c.scopes == ["read", "offline_access"])                            // comma-separated in the response
        #expect(server.entries("token").last?["client_secret"] as? String == "s3cret")
        #expect(server.entries("token").last?["accept"] == nil)
        // A refresh sends the secret too.
        let r = try await MCPOAuth.refresh(c)
        #expect(r.accessToken != c.accessToken && r.refreshToken != c.refreshToken)
    }

    @Test func refreshesBeforeExpiryAndAfterA401() async throws {
        let server = try FakeAuthServer(["--expires", "3600"])
        let store = memoryStore()
        let (hub, home) = try hub(["remote": MCPServerConfig(type: "http", url: server.url.absoluteString)], store: store)
        defer { try? FileManager.default.removeItem(at: home) }
        await hub.reload()
        await hub.waitForStartup()
        try await hub.login("remote", timeout: 20, open: browser)
        let first = try #require(store.load(server: "remote", url: server.url.absoluteString))

        // The server stops accepting the access token: the next call refreshes and retries, unseen.
        try await server.admin("expire")
        #expect(try await call(hub, "whoami").hasPrefix("client=dyn-"))
        let second = try #require(store.load(server: "remote", url: server.url.absoluteString))
        #expect(second.accessToken != first.accessToken && second.refreshToken != first.refreshToken)
        #expect(server.entries("token").filter { $0["grant_type"] as? String == "refresh_token" }.count == 1)

        // About to lapse: refreshed before the request.
        var soon = second
        soon.expiresAt = Date().addingTimeInterval(30)
        try store.save(soon, server: "remote", url: server.url.absoluteString)
        #expect(try await call(hub, "whoami").hasPrefix("client=dyn-"))
        #expect(server.entries("token").filter { $0["grant_type"] as? String == "refresh_token" }.count == 2)

        // Revoked everywhere: the call says to sign in again, and a restart waits for it.
        try await server.admin("revoke")
        do {
            _ = try await call(hub, "whoami")
            Issue.record("expected the revoked sign-in to fail")
        } catch {
            #expect(error.localizedDescription.contains("remote didn't accept its sign-in, and it couldn't be renewed. Sign in again: kurtkode mcp login remote"))
        }
        #expect(store.load(server: "remote", url: server.url.absoluteString)?.accessToken == "")
        await hub.restart("remote")
        guard case .needsLogin? = await state(hub, "remote") else { Issue.record("expected needsLogin after a revocation"); return }
        await hub.shutdown()
    }

    @Test func stepsUpWhenAToolNeedsMoreScope() async throws {
        let server = try FakeAuthServer()
        let store = memoryStore()
        let url = server.url.absoluteString
        let (hub, home) = try hub(["remote": MCPServerConfig(type: "http", url: url)], store: store)
        defer { try? FileManager.default.removeItem(at: home) }
        await hub.reload()
        await hub.waitForStartup()
        try await hub.login("remote", timeout: 20, open: browser)
        do {
            _ = try await call(hub, "board")
            Issue.record("expected insufficient_scope")
        } catch {
            #expect(error.localizedDescription.contains("remote needs more access for this (scope read admin). Sign in again"))
        }
        #expect(store.load(server: "remote", url: url)?.stepUp == ["admin"])
        try await hub.login("remote", timeout: 20, open: browser)
        #expect(server.entries("authorize").last?["scope"] as? String == "read offline_access admin")
        #expect(try await call(hub, "board") == "the admin board")
        #expect(store.load(server: "remote", url: url)?.stepUp == nil)
        await hub.shutdown()
    }

    @Test func aRunningSessionSeesASignInFromAnotherProcess() async throws {
        let server = try FakeAuthServer()
        let url = server.url.absoluteString
        // Two processes: each has its own vault (and cache) over the one Keychain.
        let keychain = SecretVault.MemoryBackend()
        func store() -> MCPOAuth.Store {
            MCPOAuth.Store(keychain: KeychainStore(service: "test.mcp-oauth", vault: SecretVault(backend: keychain, lockFile: nil)))
        }
        let sessionStore = store(), loginStore = store()
        let (hub, home) = try hub(["remote": MCPServerConfig(type: "http", url: url)], store: sessionStore)
        defer { try? FileManager.default.removeItem(at: home) }
        await hub.reload()
        await hub.waitForStartup()
        try await hub.login("remote", timeout: 20, open: browser)
        #expect(try await call(hub, "whoami").hasPrefix("client=dyn-"))
        try await server.admin("revoke")
        await #expect(throws: (any Error).self) { try await call(hub, "whoami") }      // the session's sign-in is now dead
        // `kurtkode mcp login remote` in another terminal:
        let c = try await MCPOAuth.signIn(server: "remote", config: MCPServerConfig(type: "http", url: url),
                                          previous: loginStore.load(server: "remote", url: url), timeout: 20, open: browser)
        try loginStore.save(c, server: "remote", url: url)
        #expect(try await call(hub, "whoami").hasPrefix("client=dyn-"))                 // the running session uses it
        await hub.shutdown()
    }

    @Test func aConfigsOwnHeaderIsNotReplacedBySigningIn() async throws {
        let server = try FakeAuthServer()
        let (hub, home) = try hub(["remote": MCPServerConfig(type: "http", url: server.url.absoluteString, headers: ["Authorization": "Bearer nope"])],
                                  store: memoryStore())
        defer { try? FileManager.default.removeItem(at: home) }
        await hub.reload()
        await hub.waitForStartup()
        guard case .failed(let why)? = await state(hub, "remote") else { Issue.record("expected failed"); return }
        #expect(why.contains("HTTP 401") && why.contains("token wasn't accepted"))
        await hub.shutdown()
    }
}
