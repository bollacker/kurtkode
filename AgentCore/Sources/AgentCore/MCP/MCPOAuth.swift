import CryptoKit
import Foundation

/// Signing in to a remote MCP server with OAuth (U5), as MCP's 2026-07-28 "Authorization" says a client does:
///
/// 1. The server answers 401 with `WWW-Authenticate: Bearer resource_metadata="…", scope="…"`. Its protected resource
///    metadata (RFC 9728) comes from that URL, else from the well-known URLs (path-inserted, then the root).
/// 2. The metadata names the authorization server; its own metadata comes from the well-known URLs in the spec's order
///    (RFC 8414, then OpenID Connect discovery), and its `issuer` must be the one asked about. No S256 PKCE, no sign-in.
/// 3. The client: an app registered for the server's config (`"oauth": {"clientId": …}`), else the one kurtkode
///    registered at this issuer before, else Dynamic Client Registration (`application_type: native`). Client ID
///    Metadata Documents need an https page for kurtkode, which it doesn't have.
/// 4. The browser opens the authorization page (code flow, PKCE S256, state, `resource`); the redirect comes to
///    127.0.0.1 (`ChatGPTPlan.Callback`). Its `state` and, when given or required, `iss` are checked before anything in
///    it is used; then the code is exchanged (again with `resource`).
///
/// The credentials go in the Keychain vault by server name and host, bound to the issuer. Requests get a token from
/// `TokenSource`, which refreshes it (once across processes, with a file lock) before it lapses or after a 401.
public enum MCPOAuth {
    /// The loopback ports for the redirect when the config doesn't name one.
    public static let callbackPorts: ClosedRange<UInt16> = 47213...47223
    public static let callbackPath = "/callback"

    // MARK: - WWW-Authenticate

    /// A Bearer challenge's parameters.
    public struct Challenge: Sendable, Equatable, Codable {
        public var resourceMetadata: String?
        public var scope: String?
        public var error: String?
        public var errorDescription: String?

        public init(resourceMetadata: String? = nil, scope: String? = nil, error: String? = nil, errorDescription: String? = nil) {
            self.resourceMetadata = resourceMetadata
            self.scope = scope
            self.error = error
            self.errorDescription = errorDescription
        }

        /// The Bearer challenge in a WWW-Authenticate header, which may also carry other schemes' challenges.
        public static func parse(_ header: String?) -> Challenge? {
            guard let header else { return nil }
            let chars = Array(header)
            var i = 0
            func skip(_ set: Set<Character>) { while i < chars.count, set.contains(chars[i]) { i += 1 } }
            func token() -> String {
                let start = i
                while i < chars.count, !" \t,=\"".contains(chars[i]) { i += 1 }
                return String(chars[start..<i])
            }
            var inBearer = false, found = false
            var params: [String: String] = [:]
            while i < chars.count {
                skip([" ", "\t", ","])
                let name = token()
                if name.isEmpty { i += 1; continue }
                skip([" ", "\t"])
                guard i < chars.count, chars[i] == "=" else {
                    // A scheme name: a new challenge starts.
                    if inBearer { break }
                    inBearer = name.lowercased() == "bearer"
                    found = found || inBearer
                    continue
                }
                i += 1
                skip([" ", "\t"])
                var value = ""
                if i < chars.count, chars[i] == "\"" {
                    i += 1
                    while i < chars.count, chars[i] != "\"" {
                        if chars[i] == "\\", i + 1 < chars.count { i += 1 }
                        value.append(chars[i])
                        i += 1
                    }
                    i += 1
                } else {
                    value = token()
                    while i < chars.count, chars[i] == "=" { value.append("="); i += 1 }     // token68 padding
                }
                if inBearer { params[name.lowercased()] = value }
            }
            guard found else { return nil }
            return Challenge(resourceMetadata: params["resource_metadata"], scope: params["scope"], error: params["error"],
                             errorDescription: params["error_description"])
        }
    }

    // MARK: - Discovery

    /// Where a server's protected resource metadata may be, in the order to try: with the server's path inserted
    /// after `/.well-known/oauth-protected-resource`, then at the root.
    public static func resourceMetadataURLs(for server: URL) -> [URL] {
        guard var c = URLComponents(url: server, resolvingAgainstBaseURL: false) else { return [] }
        let path = c.percentEncodedPath
        c.query = nil
        c.fragment = nil
        var out: [URL] = []
        if !path.isEmpty, path != "/" {
            c.percentEncodedPath = "/.well-known/oauth-protected-resource" + path
            if let u = c.url { out.append(u) }
        }
        c.percentEncodedPath = "/.well-known/oauth-protected-resource"
        if let u = c.url { out.append(u) }
        return out
    }

    /// Where an authorization server's metadata may be, in the spec's order.
    public static func serverMetadataURLs(issuer: URL) -> [URL] {
        guard var c = URLComponents(url: issuer, resolvingAgainstBaseURL: false) else { return [] }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        c.query = nil
        c.fragment = nil
        func at(_ p: String) -> URL? { var d = c; d.percentEncodedPath = p; return d.url }
        let list = path.isEmpty
            ? [at("/.well-known/oauth-authorization-server"), at("/.well-known/openid-configuration")]
            : [at("/.well-known/oauth-authorization-server" + path), at("/.well-known/openid-configuration" + path),
               at(path + "/.well-known/openid-configuration")]
        return list.compactMap { $0 }
    }

    public struct ResourceMetadata: Sendable, Equatable {
        public var resource: String?
        public var authorizationServers: [String]
        public var scopesSupported: [String]?
    }

    public struct ServerMetadata: Sendable, Equatable {
        public var issuer: String
        public var authorizationEndpoint: URL
        public var tokenEndpoint: URL
        public var registrationEndpoint: URL?
        public var revocationEndpoint: URL?
        public var scopesSupported: [String]?
        public var pkceMethods: [String]?
        public var issParameterSupported: Bool
    }

    /// Whether kurtkode will talk to this URL in a sign-in: https, or http on this machine.
    static func safe(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" || (url.scheme?.lowercased() == "http" && HTTPTransport.isLoopback(url))
    }

    static func getJSON(_ url: URL, session: URLSession) async -> [String: Any]? {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(MCPClient.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        guard let (data, response) = try? await session.data(for: r), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func strings(_ v: Any?) -> [String]? { (v as? [Any])?.compactMap { $0 as? String } }

    public static func resourceMetadata(server: URL, challenge: Challenge?, session: URLSession) async throws -> ResourceMetadata {
        var urls = resourceMetadataURLs(for: server)
        if let s = challenge?.resourceMetadata, let u = URL(string: s), safe(u) { urls.insert(u, at: 0) }
        for url in urls {
            guard let o = await getJSON(url, session: session), let servers = strings(o["authorization_servers"]), !servers.isEmpty else { continue }
            return ResourceMetadata(resource: o["resource"] as? String, authorizationServers: servers,
                                    scopesSupported: strings(o["scopes_supported"]))
        }
        throw SignInError.notProtected(server.host() ?? server.absoluteString)
    }

    public static func serverMetadata(issuer: String, session: URLSession) async throws -> ServerMetadata {
        guard let url = URL(string: issuer), safe(url) else { throw SignInError.unsafe(issuer) }
        for candidate in serverMetadataURLs(issuer: url) {
            guard let o = await getJSON(candidate, session: session) else { continue }
            // The metadata must be about the issuer asked for, character for character.
            guard (o["issuer"] as? String) == issuer else { throw SignInError.issuerMismatch(issuer, o["issuer"] as? String) }
            guard let auth = (o["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
                  let token = (o["token_endpoint"] as? String).flatMap(URL.init(string:)) else {
                throw SignInError.server("\(issuer)'s metadata names no authorization or token endpoint")
            }
            for u in [auth, token] where !safe(u) { throw SignInError.unsafe(u.absoluteString) }
            func optionalURL(_ key: String) -> URL? { (o[key] as? String).flatMap(URL.init(string:)).flatMap { safe($0) ? $0 : nil } }
            return ServerMetadata(issuer: issuer, authorizationEndpoint: auth, tokenEndpoint: token,
                                  registrationEndpoint: optionalURL("registration_endpoint"),
                                  revocationEndpoint: optionalURL("revocation_endpoint"),
                                  scopesSupported: strings(o["scopes_supported"]), pkceMethods: strings(o["code_challenge_methods_supported"]),
                                  issParameterSupported: o["authorization_response_iss_parameter_supported"] as? Bool ?? false)
        }
        throw SignInError.server("couldn't read \(issuer)'s authorization server metadata")
    }

    /// The `resource` to ask a token for: the metadata's, when it's this server (same origin, and the server's URL
    /// starts with its path); else the server's URL without a fragment.
    static func resource(_ metadata: ResourceMetadata, server: URL) throws -> String {
        var c = URLComponents(url: server, resolvingAgainstBaseURL: false)
        c?.fragment = nil
        let own = c?.string ?? server.absoluteString
        guard let r = metadata.resource else { return own }
        guard let ru = URL(string: r), SameOriginRedirects.allows(from: ru, to: server) else { throw SignInError.wrongResource(r) }
        var prefix = ru.path()
        while prefix.hasSuffix("/") { prefix.removeLast() }
        let path = server.path()
        guard prefix.isEmpty || path == prefix || path.hasPrefix(prefix + "/") else { throw SignInError.wrongResource(r) }
        return r
    }

    /// The scopes to ask for: the config's; else the 401's; else all the server lists, with offline_access when the
    /// authorization server offers it (for a refresh token). A step-up adds the scopes asked for to the ones held.
    static func scopes(config: MCPServerConfig.OAuth?, challenge: Challenge?, resource: ResourceMetadata, server: ServerMetadata,
                       held: [String], stepUp: [String]) -> [String] {
        func split(_ s: String?) -> [String] { (s ?? "").split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }
        var out: [String]
        if let s = config?.scopes { out = split(s) }
        else if let s = challenge?.scope, !s.isEmpty { out = split(s) }
        else { out = resource.scopesSupported ?? [] }
        for s in held + stepUp where !s.isEmpty && !out.contains(s) { out.append(s) }
        if !out.isEmpty, config?.scopes == nil, server.scopesSupported?.contains("offline_access") == true, !out.contains("offline_access") {
            out.append("offline_access")
        }
        return out
    }

    // MARK: - Credentials

    public struct Credentials: Codable, Sendable, Hashable {
        public var issuer: String
        public var clientID: String
        public var clientSecret: String?
        /// The redirect URL kurtkode registered this client with (Dynamic Client Registration), to reuse it.
        public var registeredRedirect: String?
        public var tokenEndpoint: URL
        public var revocationEndpoint: URL?
        public var resource: String
        public var accessToken: String
        public var refreshToken: String?
        public var expiresAt: Date?
        public var scopes: [String]
        /// Scopes a 403 asked for that this token doesn't have: the next sign-in asks for them too.
        public var stepUp: [String]?
        public var savedAt: Date

        /// Refresh a minute before it lapses, so a request never goes out with a token about to expire.
        public func needsRefresh(now: Date = Date()) -> Bool { expiresAt.map { $0.timeIntervalSince(now) < 60 } ?? false }
    }

    /// Credentials by server name and host (`KeychainStore.mcpAccount`), as JSON in the vault.
    public struct Store: Sendable {
        let keychain: KeychainStore
        public init(keychain: KeychainStore = KeychainStore(service: "org.mlcommons.kurt.kurtkode.mcp-oauth")) { self.keychain = keychain }

        static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }()
        static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

        public func load(server: String, url: String, fresh: Bool = false) -> Credentials? {
            keychain.secret(account: KeychainStore.mcpAccount(server: server, url: url), fresh: fresh)
                .flatMap { try? Self.decoder.decode(Credentials.self, from: Data($0.utf8)) }
        }
        public func save(_ c: Credentials, server: String, url: String) throws {
            try keychain.setSecret(String(decoding: try Self.encoder.encode(c), as: UTF8.self),
                                   account: KeychainStore.mcpAccount(server: server, url: url))
        }
        public func remove(server: String, url: String) { keychain.removeSecret(account: KeychainStore.mcpAccount(server: server, url: url)) }
    }

    // MARK: - Errors

    public enum SignInError: Error, LocalizedError, Equatable {
        case notProtected(String)
        case unsafe(String)
        case issuerMismatch(String, String?)
        case noPKCE(String)
        case wrongResource(String)
        case noRegistration(issuer: String, server: String, port: Int)
        case stateMismatch
        case issMismatch
        case declined
        case server(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .notProtected(let host): "\(host) doesn't ask for a sign-in (no OAuth metadata found)."
            case .unsafe(let url): "\(url) isn't https, so kurtkode won't sign in through it."
            case .issuerMismatch(let asked, let got): "The authorization server's metadata is for \(got ?? "no issuer"), not \(asked); not signing in."
            case .noPKCE(let issuer): "\(issuer) doesn't offer PKCE (S256), which MCP requires, so kurtkode won't sign in there."
            case .wrongResource(let r): "The server's metadata is for \(r), not this server; not signing in."
            case .noRegistration(let issuer, let server, let port):
                "\(issuer) doesn't let apps register themselves. Register an OAuth app there with the callback URL "
                    + "http://127.0.0.1:\(port)\(MCPOAuth.callbackPath), put it in \(server)'s config as \"oauth\": "
                    + "{\"clientId\": \"…\", \"callbackPort\": \(port)}, and sign in again (kurtkode mcp login \(server) "
                    + "--client-secret, if the app has a secret)."
            case .stateMismatch: "The browser's answer didn't belong to this sign-in (its state didn't match); nothing was saved."
            case .issMismatch: "The browser's answer came from another authorization server than the one asked; nothing was saved."
            case .declined: "The sign-in was declined in the browser."
            case .server(let m): "The authorization server said: \(m)"
            case .timedOut: "No answer from the browser within 10 minutes."
            }
        }
    }

    /// A token endpoint's refusal. Some servers (GitHub) send it with HTTP 200.
    public struct TokenError: Error, LocalizedError, Equatable {
        public let status: Int
        public let code: String?
        public let message: String
        /// The refresh token can't be used again: sign in again.
        public var needsSignIn: Bool { ["invalid_grant", "invalid_token", "unauthorized_client", "invalid_client"].contains(code ?? "") }
        public var errorDescription: String? { "The token server answered HTTP \(status): \(message)" }
    }

    // MARK: - Signing in

    /// One attempt's secrets.
    struct Attempt {
        let verifier = ChatGPTPlan.randomToken(32)
        let state = ChatGPTPlan.randomToken(16)
        var challenge: String { ChatGPTPlan.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    }

    public static func authorizationURL(_ server: ServerMetadata, clientID: String, redirect: URL, scopes: [String], resource: String,
                                        state: String, challenge: String) -> URL {
        var c = URLComponents(url: server.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items = c.queryItems ?? []
        items += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientID),
                  URLQueryItem(name: "redirect_uri", value: redirect.absoluteString)]
        if !scopes.isEmpty { items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        items += [URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge", value: challenge),
                  URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "resource", value: resource)]
        c.percentEncodedQuery = items.map { "\(ChatGPTPlan.strictlyEncoded($0.name))=\(ChatGPTPlan.strictlyEncoded($0.value ?? ""))" }
            .joined(separator: "&")
        return c.url!
    }

    /// The callback's code, after checking its state and issuer (RFC 9207: `iss` must match when present, and must be
    /// there when the server says it sends it). An error in an answer that fails either check isn't shown.
    static func code(from url: URL, state: String, server: ServerMetadata) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == state else { throw SignInError.stateMismatch }
        if let iss = value("iss") { guard iss == server.issuer else { throw SignInError.issMismatch } }
        else if server.issParameterSupported { throw SignInError.issMismatch }
        if let e = value("error") {
            throw e == "access_denied" ? SignInError.declined : SignInError.server(e + (value("error_description").map { ": \($0)" } ?? ""))
        }
        guard let code = value("code"), !code.isEmpty else { throw SignInError.server("no code in the callback") }
        return code
    }

    struct TokenResponse {
        var accessToken: String
        var refreshToken: String?
        var expiresIn: Double?
        var scope: String?
    }

    /// POSTs a form and reads a token response: JSON, or form-encoded from a server that ignores Accept.
    static func postForm(_ url: URL, _ fields: [(String, String)], session: URLSession) async throws -> TokenResponse {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpBody = ChatGPTPlan.form(fields)
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        var o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if o == nil, let c = URLComponents(string: "?" + String(decoding: data, as: UTF8.self)) {
            o = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") as (String, Any) }, uniquingKeysWith: { a, _ in a })
        }
        let code = o?["error"] as? String
        guard status == 200, code == nil, let access = o?["access_token"] as? String, !access.isEmpty else {
            throw TokenError(status: status, code: code,
                             message: (o?["error_description"] as? String) ?? code ?? String(decoding: data.prefix(300), as: UTF8.self))
        }
        let expires = (o?["expires_in"] as? Double) ?? (o?["expires_in"] as? String).flatMap(Double.init)
        return TokenResponse(accessToken: access, refreshToken: (o?["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                             expiresIn: expires, scope: o?["scope"] as? String)
    }

    /// Registers kurtkode with Dynamic Client Registration (RFC 7591) as a native app with this redirect.
    static func register(_ endpoint: URL, redirect: URL, scopes: [String], session: URLSession) async throws -> (id: String, secret: String?) {
        var body: [String: Any] = ["client_name": "kurtkode", "application_type": "native", "redirect_uris": [redirect.absoluteString],
                                   "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                   "token_endpoint_auth_method": "none"]
        if !scopes.isEmpty { body["scope"] = scopes.joined(separator: " ") }
        var r = URLRequest(url: endpoint, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: r)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard [200, 201].contains((response as? HTTPURLResponse)?.statusCode ?? 0), let id = o?["client_id"] as? String, !id.isEmpty else {
            let why = (o?["error_description"] as? String) ?? (o?["error"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw SignInError.server("registering kurtkode failed: \(why)")
        }
        return (id, (o?["client_secret"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Asks the server without a token, for its 401 challenge. nil when it doesn't send one.
    static func probe(_ url: URL, headers: [String: String], session: URLSession) async -> Challenge? {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue(MCPClient.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        for (k, v) in headers where k.lowercased() != "authorization" { r.setValue(v, forHTTPHeaderField: k) }
        let initialize: [String: Any] = ["jsonrpc": "2.0", "id": 0, "method": "initialize",
                                         "params": ["protocolVersion": MCPClient.protocolVersion, "capabilities": [String: Any](),
                                                    "clientInfo": ["name": "kurtkode", "version": "1"]]]
        r.httpBody = try? JSONSerialization.data(withJSONObject: initialize)
        guard let (_, response) = try? await session.data(for: r, delegate: SameOriginRedirects()),
              let http = response as? HTTPURLResponse, http.statusCode == 401 else { return nil }
        return Challenge.parse(http.value(forHTTPHeaderField: "WWW-Authenticate")) ?? Challenge()
    }

    /// The whole sign-in for one server. `previous`: its saved credentials (their registration is reused at the same
    /// issuer, their scopes kept, and a pending step-up's scopes added). `clientSecret`: the registered app's, when the
    /// config names one. `status` hears what's happening, with the URL to open by hand. Returns the credentials to keep;
    /// nothing is saved here.
    public static func signIn(server name: String, config: MCPServerConfig, previous: Credentials?, clientSecret: String? = nil,
                              session: URLSession = .shared, timeout: TimeInterval = 600, ports: ClosedRange<UInt16>? = nil,
                              now: @Sendable () -> Date = Date.init, status: @Sendable (String) -> Void = { _ in },
                              open: @Sendable (URL) -> Void) async throws -> Credentials {
        guard let raw = config.url, let url = URL(string: raw) else { throw SignInError.server("\(name) has no URL") }
        guard safe(url) else { throw SignInError.unsafe(raw) }
        let challenge = await probe(url, headers: config.headers ?? [:], session: session)
        let resourceMeta = try await resourceMetadata(server: url, challenge: challenge, session: session)
        let resource = try resource(resourceMeta, server: url)
        let issuer = resourceMeta.authorizationServers[0]
        let meta = try await serverMetadata(issuer: issuer, session: session)
        guard meta.pkceMethods?.contains("S256") == true else { throw SignInError.noPKCE(issuer) }
        let sameIssuer = previous?.issuer == issuer ? previous : nil

        // The redirect: the config's port, else the port of this issuer's earlier registration (when it's free), else
        // any free one.
        let done = "kurtkode is signed in to \(name.filter { $0.isLetter || $0.isNumber || "-_. ".contains($0) })."
        let configured = config.oauth?.callbackPort.flatMap { UInt16(exactly: $0) }
        let earlier = sameIssuer?.registeredRedirect.flatMap { URL(string: $0)?.port }.flatMap { UInt16(exactly: $0) }
        let callback: ChatGPTPlan.Callback
        if let p = configured { callback = try ChatGPTPlan.Callback(ports: p...p, path: callbackPath, done: done) }
        else if ports == nil, let p = earlier, let c = try? ChatGPTPlan.Callback(ports: p...p, path: callbackPath, done: done) { callback = c }
        else { callback = try ChatGPTPlan.Callback(ports: ports ?? callbackPorts, path: callbackPath, done: done) }

        let requested = scopes(config: config.oauth, challenge: challenge, resource: resourceMeta, server: meta,
                               held: sameIssuer?.scopes ?? [], stepUp: sameIssuer?.stepUp ?? [])
        // The client.
        var clientID: String, secret: String?, registered: String?
        if let id = config.oauth?.clientId, !id.isEmpty {
            clientID = id
            secret = clientSecret ?? (sameIssuer?.clientID == id ? sameIssuer?.clientSecret : nil)
        } else if let p = sameIssuer, p.registeredRedirect == callback.redirect.absoluteString {
            (clientID, secret, registered) = (p.clientID, p.clientSecret, p.registeredRedirect)
        } else if let endpoint = meta.registrationEndpoint {
            status("Registering kurtkode with \(issuer)…")
            do { (clientID, secret) = try await register(endpoint, redirect: callback.redirect, scopes: requested, session: session) }
            catch { callback.cancel(); throw error }
            registered = callback.redirect.absoluteString
        } else {
            callback.cancel()
            throw SignInError.noRegistration(issuer: issuer, server: name, port: config.oauth?.callbackPort ?? Int(callbackPorts.lowerBound))
        }

        let attempt = Attempt()
        let page = authorizationURL(meta, clientID: clientID, redirect: callback.redirect, scopes: requested, resource: resource,
                                    state: attempt.state, challenge: attempt.challenge)
        status("Opening the browser to sign in to \(name). If it doesn't open, go to:\n\(page.absoluteString)")
        open(page)
        let answer = try await withTaskCancellationHandler {
            try await callback.wait(timeout: timeout)
        } onCancel: { callback.cancel() }
        let code = try code(from: answer, state: attempt.state, server: meta)
        var fields = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", callback.redirect.absoluteString),
                      ("client_id", clientID), ("code_verifier", attempt.verifier), ("resource", resource)]
        if let secret { fields.append(("client_secret", secret)) }
        let t = try await postForm(meta.tokenEndpoint, fields, session: session)
        let at = now()
        let granted = t.scope.map { $0.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }
        return Credentials(issuer: issuer, clientID: clientID, clientSecret: secret, registeredRedirect: registered,
                           tokenEndpoint: meta.tokenEndpoint, revocationEndpoint: meta.revocationEndpoint, resource: resource,
                           accessToken: t.accessToken, refreshToken: t.refreshToken, expiresAt: t.expiresIn.map { at.addingTimeInterval($0) },
                           scopes: granted ?? requested, stepUp: nil, savedAt: at)
    }

    /// New tokens for `c`. A rotated refresh token replaces the old one.
    public static func refresh(_ c: Credentials, session: URLSession = .shared, now: Date = Date()) async throws -> Credentials {
        guard let rt = c.refreshToken else { throw TokenError(status: 0, code: "invalid_grant", message: "no refresh token was issued") }
        var fields = [("grant_type", "refresh_token"), ("refresh_token", rt), ("client_id", c.clientID), ("resource", c.resource)]
        if let s = c.clientSecret { fields.append(("client_secret", s)) }
        let t = try await postForm(c.tokenEndpoint, fields, session: session)
        var n = c
        n.accessToken = t.accessToken
        n.refreshToken = t.refreshToken ?? c.refreshToken
        n.expiresAt = t.expiresIn.map { now.addingTimeInterval($0) }
        if let s = t.scope { n.scopes = s.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }
        n.savedAt = now
        return n
    }

    /// Signs out: tells the authorization server the refresh token is done with (when it has a revocation endpoint),
    /// then deletes the credentials. Returns a note when the server didn't confirm it.
    @discardableResult
    public static func signOut(server: String, url: String, store: Store, session: URLSession = .shared) async -> String? {
        guard let c = store.load(server: server, url: url) else { return nil }
        store.remove(server: server, url: url)
        guard let endpoint = c.revocationEndpoint, let token = c.refreshToken ?? (c.accessToken.isEmpty ? nil : c.accessToken) else { return nil }
        var r = URLRequest(url: endpoint, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var fields = [("token", token), ("token_type_hint", c.refreshToken != nil ? "refresh_token" : "access_token"), ("client_id", c.clientID)]
        if let s = c.clientSecret { fields.append(("client_secret", s)) }
        r.httpBody = ChatGPTPlan.form(fields)
        let ok = ((try? await session.data(for: r))?.1 as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        return ok ? nil : "The authorization server didn't confirm the sign-out; the tokens are deleted here."
    }

    // MARK: - Tokens for requests

    /// An HTTP server's token for each request: the saved one, refreshed before it lapses or after the server refused
    /// it. Refreshes are serialized across processes with a file lock (a refresh token works once). nil: not signed in,
    /// or the sign-in can't be renewed.
    public struct TokenSource: Sendable {
        public let server: String
        public let url: String
        public let store: Store
        public let session: URLSession
        public let lockDirectory: URL
        public let now: @Sendable () -> Date

        public init(server: String, url: String, store: Store, session: URLSession = .shared,
                    lockDirectory: URL = ChatGPTPlan.lockDirectory, now: @escaping @Sendable () -> Date = Date.init) {
            self.server = server
            self.url = url
            self.store = store
            self.session = session
            self.lockDirectory = lockDirectory
            self.now = now
        }

        /// Read afresh: another process (kurtkode mcp login, the app) may have signed in since this one last looked.
        public var signedIn: Bool { store.load(server: server, url: url, fresh: true).map { !$0.accessToken.isEmpty } ?? false }

        /// The saved credentials; read afresh when this process has none, or only a dead sign-in, in case another
        /// process has signed in since.
        func current() -> Credentials? {
            if let c = store.load(server: server, url: url), !c.accessToken.isEmpty { return c }
            return store.load(server: server, url: url, fresh: true)
        }

        /// `rejected`: the token the server just answered 401 to.
        public func token(rejected: String? = nil) async throws -> String? {
            guard let c = current(), !c.accessToken.isEmpty else { return nil }
            if rejected == nil, !c.needsRefresh(now: now()) { return c.accessToken }
            if let rejected, rejected != c.accessToken, !c.needsRefresh(now: now()) { return c.accessToken }
            try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
            let name = KeychainStore.mcpAccount(server: server, url: url).map { $0.isLetter || $0.isNumber ? $0 : "_" }
            let fd = open(lockDirectory.appending(path: "mcp-\(String(name)).lock").path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return c.accessToken }
            defer { close(fd) }
            flock(fd, LOCK_EX)
            defer { flock(fd, LOCK_UN) }
            // Another process may have refreshed while this one waited.
            guard let stored = store.load(server: server, url: url, fresh: true), !stored.accessToken.isEmpty else { return nil }
            if stored.accessToken != (rejected ?? c.accessToken), !stored.needsRefresh(now: now()) { return stored.accessToken }
            guard stored.refreshToken != nil else { return rejected == nil ? stored.accessToken : nil }
            do {
                let fresh = try await refresh(stored, session: session, now: now())
                try store.save(fresh, server: server, url: url)
                return fresh.accessToken
            } catch let e as TokenError where e.needsSignIn {
                var dead = stored
                dead.accessToken = ""
                dead.refreshToken = nil
                try? store.save(dead, server: server, url: url)
                return nil
            }
        }

        /// Remembers scopes a 403 asked for, for the next sign-in.
        public func noteStepUp(_ scope: String?) {
            guard let scope, var c = store.load(server: server, url: url) else { return }
            let wanted = scope.split(separator: " ").map(String.init).filter { !c.scopes.contains($0) }
            guard !wanted.isEmpty else { return }
            c.stepUp = Array(Set((c.stepUp ?? []) + wanted)).sorted()
            try? store.save(c, server: server, url: url)
        }
    }
}

/// Opens a URL in the user's browser. `KURTKODE_OPEN_URL` names a program to run with the URL instead (for a machine
/// with no browser, where `echo` will do, or tests that stand in for one).
public enum BrowserOpener {
    public static func open(_ url: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        let p = Process()
        if let program = environment["KURTKODE_OPEN_URL"], !program.isEmpty {
            p.executableURL = URL(fileURLWithPath: program)
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        }
        p.arguments = [url.absoluteString]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
