import CryptoKit
import Foundation
import Network
import Security

/// Sign in with ChatGPT for open-source clients, and the user's ChatGPT plan as the way kurtkode's requests are paid
/// for (CACHING_PLAN.md Phase 3; OpenAI's guide: developers.openai.com/siwc/token-sharing-open-source). The flow is
/// OAuth with PKCE through the system browser and a loopback callback; the first sign-in registers kurtkode as a
/// client of the user's account (`dynamic_agent_client`) and returns the client id to use from then on. No client
/// secret, no API key: requests carry the access token, which lasts an hour and is refreshed with a 30-day,
/// rotating refresh token.
public enum ChatGPTPlan {
    public static let issuer = "https://auth.openai.com"
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    public static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let discoveryURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    /// Where inference goes, and the token's audience.
    public static let resource = "https://api.openai.com/v1"
    public static let baseURL = URL(string: resource)!
    /// The scope that lets requests use the plan; without it the sign-in is identity only.
    public static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke " + planScope
    /// The name the user sees when kurtkode registers (and Codex app-server's `clientInfo.name`, should it be used).
    public static let agentName = "kurtkode"
    /// Where the user reviews kurtkode's use of their plan and sets its limit.
    public static let manageUsageURL = URL(string: "https://chatgpt.com/#settings/Usage")!
    public static let callbackPath = "/auth/callback"

    // MARK: - Credentials

    /// One signed-in account, as OpenAI's guide says to keep it: the issued client id, the verified identity, the
    /// tokens and what they allow.
    public struct Credentials: Codable, Sendable, Hashable {
        public var email: String?
        public var subject: String
        public var clientID: String
        public var hostID: String
        public var idToken: String
        public var accessToken: String
        public var refreshToken: String?
        public var expiresAt: Date
        public var scopes: [String]
        public var savedAt: Date

        /// The user let kurtkode use their plan (the scope was granted, not only the identity).
        public var usesPlan: Bool { scopes.contains(ChatGPTPlan.planScope) }
        /// Refresh a little before the hour is up, so a request never goes out with a token about to lapse.
        public func needsRefresh(now: Date = Date()) -> Bool { expiresAt.timeIntervalSince(now) < 300 }
    }

    /// Where credentials are kept. The Keychain in the app and CLI; tests use memory (no Keychain prompts).
    public protocol Store: Sendable {
        func load(_ account: String) -> Credentials?
        func save(_ c: Credentials, account: String) throws
        func remove(_ account: String)
        /// The credentials as stored now, for a check another process may have changed them (a refresh).
        func reload(_ account: String) -> Credentials?
    }

    /// The credentials as JSON in kurtkode's Keychain item (`SecretVault`), by endpoint id.
    public struct KeychainCredentials: Store {
        let keychain: KeychainStore
        public init(keychain: KeychainStore = KeychainStore(service: "org.mlcommons.kurt.kurtkode.chatgpt")) { self.keychain = keychain }
        public func load(_ account: String) -> Credentials? {
            keychain.secret(account: account).flatMap { try? decoder.decode(Credentials.self, from: Data($0.utf8)) }
        }
        public func save(_ c: Credentials, account: String) throws {
            try keychain.setSecret(String(decoding: try encoder.encode(c), as: UTF8.self), account: account)
        }
        public func remove(_ account: String) { keychain.removeSecret(account: account) }
        public func reload(_ account: String) -> Credentials? {
            keychain.secret(account: account, fresh: true).flatMap { try? decoder.decode(Credentials.self, from: Data($0.utf8)) }
        }
    }

    public final class MemoryStore: Store, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Credentials] = [:]
        public init() {}
        public func load(_ account: String) -> Credentials? { lock.withLock { items[account] } }
        public func save(_ c: Credentials, account: String) throws { lock.withLock { items[account] = c } }
        public func remove(_ account: String) { _ = lock.withLock { items.removeValue(forKey: account) } }
        public func reload(_ account: String) -> Credentials? { load(account) }
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    // MARK: - The host id

    /// This Mac's stable, opaque host id (`urn:uuid:…`), made once before the first sign-in and kept in `directory`.
    /// It isn't a secret or a credential; OpenAI uses it to tell one installation's usage from another's.
    public static func hostID(in directory: URL) -> String {
        let file = directory.appending(path: "chatgpt-host-id")
        if let s = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), s.hasPrefix("urn:") {
            return s
        }
        let id = "urn:uuid:" + UUID().uuidString.lowercased()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(id.utf8).write(to: file, options: .atomic)
        return id
    }

    // MARK: - Authorization

    /// One sign-in attempt's secrets: the PKCE verifier, the state and the nonce, fresh each time.
    public struct Attempt: Sendable {
        public let verifier: String
        public let state: String
        public let nonce: String
        public let redirect: URL
        /// The issued client id when signing in again; nil on the first sign-in (registration).
        public let clientID: String?

        public init(redirect: URL, clientID: String?) {
            verifier = ChatGPTPlan.randomToken(32)
            state = ChatGPTPlan.randomToken(16)
            nonce = ChatGPTPlan.randomToken(16)
            self.redirect = redirect
            self.clientID = clientID
        }

        public var challenge: String { ChatGPTPlan.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    }

    /// The page the browser opens. `idTokenHint`/`loginHint` pick the account on a later sign-in.
    public static func authorizationURL(_ a: Attempt, hostID: String, idTokenHint: String? = nil, loginHint: String? = nil) -> URL {
        var items = [
            URLQueryItem(name: "client_id", value: a.clientID ?? "dynamic_agent_client"),
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: a.redirect.absoluteString),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "state", value: a.state),
            URLQueryItem(name: "nonce", value: a.nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: a.challenge),
        ]
        // The app's name only when registering; the user may edit it before approving.
        if a.clientID == nil { items.append(URLQueryItem(name: "agent_name_hint", value: agentName)) }
        if let idTokenHint { items.append(URLQueryItem(name: "id_token_hint", value: idTokenHint)) }
        if let loginHint { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        var c = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        // `+` and other reserved characters in values must be encoded (URLComponents leaves `+` as is).
        c.percentEncodedQueryItems = items.map { URLQueryItem(name: $0.name, value: $0.value.map(strictlyEncoded)) }
        return c.url!
    }

    static func strictlyEncoded(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    public enum SignInError: Error, LocalizedError, Equatable {
        case declined
        case stateMismatch
        case noClientID
        case clientChanged
        case server(String)
        case invalidIDToken(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .declined: "The sign-in was declined in the browser."
            case .stateMismatch: "The browser's answer didn't belong to this sign-in (its state didn't match); nothing was saved."
            case .noClientID: "OpenAI didn't return a client id for kurtkode's registration, so the sign-in is incomplete."
            case .clientChanged: "OpenAI answered for a different client than this account's; nothing was replaced."
            case .server(let m): "OpenAI's sign-in server said: \(m)"
            case .invalidIDToken(let why): "OpenAI's ID token didn't check out (\(why)); nothing was saved."
            case .timedOut: "No answer from the browser within 10 minutes."
            }
        }
    }

    /// The callback's code and the client id it names, after checking the state. `error=access_denied` is a decline.
    public static func callbackResult(_ url: URL, for a: Attempt) throws -> (code: String, clientID: String) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == a.state else { throw SignInError.stateMismatch }
        if let e = value("error") { throw e == "access_denied" ? SignInError.declined : SignInError.server(e + (value("error_description").map { ": \($0)" } ?? "")) }
        guard let code = value("code") else { throw SignInError.server("no code in the callback") }
        if let saved = a.clientID {
            // A sign-in again may omit the id; one that names another client isn't this account's.
            if let named = value("client_id"), named != saved { throw SignInError.clientChanged }
            return (code, saved)
        }
        guard let issued = value("client_id"), issued != "dynamic_agent_client" else { throw SignInError.noClientID }
        return (code, issued)
    }

    struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: Double?
        let scope: String?
    }

    static func form(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(strictlyEncoded($0.0))=\(strictlyEncoded($0.1))" }.joined(separator: "&").utf8)
    }

    static func postForm(_ url: URL, _ fields: [(String, String)], session: URLSession) async throws -> Data {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = form(fields)
        let (data, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw SignInError.server("no HTTP response") }
        guard http.statusCode == 200 else { throw TokenError(status: http.statusCode, body: data) }
        return data
    }

    /// A token endpoint's refusal, with the OAuth error code when it gave one (`invalid_grant`, …).
    public struct TokenError: Error, LocalizedError {
        public let status: Int
        public let code: String?
        public let message: String
        init(status: Int, body: Data) {
            self.status = status
            let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            code = o?["error"] as? String
            message = (o?["error_description"] as? String) ?? code ?? String(decoding: body.prefix(300), as: UTF8.self)
        }
        /// The refresh token can't be used again: sign in again (with the saved client id).
        public var needsSignIn: Bool {
            ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated",
             "refresh_token_reused"].contains(code ?? "")
        }
        public var errorDescription: String? { "OpenAI's token server answered HTTP \(status): \(message)" }
    }

    /// Exchanges the callback's code, checks the ID token, and returns the credentials to keep. `previous`: the account
    /// signing in again, whose identity the new token must match.
    public static func finish(_ a: Attempt, code: String, clientID: String, hostID: String, previous: Credentials? = nil,
                              session: URLSession = .shared, keys: (@Sendable () async throws -> [JWK])? = nil,
                              tokenEndpoint: URL = tokenURL, now: Date = Date()) async throws -> Credentials {
        let data = try await postForm(tokenEndpoint, [("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
                                                 ("code_verifier", a.verifier), ("redirect_uri", a.redirect.absoluteString),
                                                 ("resource", resource)], session: session)
        let t = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard let idToken = t.id_token else { throw SignInError.invalidIDToken("none came back") }
        let jwks = try await (keys ?? { try await fetchKeys(session: session) })()
        let claims = try verifyIDToken(idToken, keys: jwks, clientID: clientID, nonce: a.nonce, now: now)
        if let previous, previous.subject != claims.subject { throw SignInError.invalidIDToken("it names another account") }
        return Credentials(email: claims.email, subject: claims.subject, clientID: clientID, hostID: hostID, idToken: idToken,
                           accessToken: t.access_token, refreshToken: t.refresh_token,
                           expiresAt: now.addingTimeInterval(t.expires_in ?? 3600),
                           scopes: (t.scope ?? "").split(separator: " ").map(String.init), savedAt: now)
    }

    /// New tokens for `c` (the scope is left out, which keeps the grant). The refresh token rotates: the returned
    /// credentials replace the old ones, together.
    public static func refresh(_ c: Credentials, session: URLSession = .shared, tokenEndpoint: URL = tokenURL,
                               now: Date = Date()) async throws -> Credentials {
        guard let rt = c.refreshToken else { throw TokenError(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8)) }
        let data = try await postForm(tokenEndpoint, [("grant_type", "refresh_token"), ("client_id", c.clientID), ("refresh_token", rt),
                                                 ("resource", resource)], session: session)
        let t = try JSONDecoder().decode(TokenResponse.self, from: data)
        var n = c
        n.accessToken = t.access_token
        n.refreshToken = t.refresh_token ?? c.refreshToken
        if let id = t.id_token { n.idToken = id }
        n.expiresAt = now.addingTimeInterval(t.expires_in ?? 3600)
        if let s = t.scope { n.scopes = s.split(separator: " ").map(String.init) }
        n.savedAt = now
        return n
    }

    /// Ends the renewable session on OpenAI's side (sign-out). An empty 200 is success, also for a token already
    /// invalid; the caller clears the tokens either way and says when this failed.
    public static func revoke(_ c: Credentials, session: URLSession = .shared) async throws {
        guard let rt = c.refreshToken else { return }
        let config = try JSONSerialization.jsonObject(with: try await session.data(from: discoveryURL).0) as? [String: Any]
        guard let endpoint = (config?["revocation_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw SignInError.server("OpenAI's configuration names no revocation endpoint")
        }
        _ = try await postForm(endpoint, [("token", rt), ("token_type_hint", "refresh_token"), ("client_id", c.clientID)], session: session)
    }

    // MARK: - The ID token

    /// A JSON Web Key: what's needed to check an RS256 signature.
    public struct JWK: Codable, Sendable {
        public let kid: String?
        public let kty: String
        public let n: String?
        public let e: String?
    }

    static func fetchKeys(session: URLSession) async throws -> [JWK] {
        let config = try JSONSerialization.jsonObject(with: try await session.data(from: discoveryURL).0) as? [String: Any]
        guard let uri = (config?["jwks_uri"] as? String).flatMap(URL.init(string:)) else { throw SignInError.invalidIDToken("no jwks_uri") }
        struct Set: Decodable { let keys: [JWK] }
        return try JSONDecoder().decode(Set.self, from: try await session.data(from: uri).0).keys
    }

    public struct Claims: Sendable, Equatable {
        public let subject: String
        public let email: String?
    }

    /// Checks the ID token's RS256 signature against OpenAI's published keys, and its issuer, audience, expiry and
    /// nonce. Returns the verified identity.
    public static func verifyIDToken(_ token: String, keys: [JWK], clientID: String, nonce: String, now: Date = Date()) throws -> Claims {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = base64URLDecode(parts[0]), let payloadData = base64URLDecode(parts[1]),
              let signature = base64URLDecode(parts[2]),
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw SignInError.invalidIDToken("not a JWT")
        }
        guard header["alg"] as? String == "RS256" else { throw SignInError.invalidIDToken("unexpected algorithm \(header["alg"] ?? "none")") }
        let kid = header["kid"] as? String
        guard let jwk = keys.first(where: { $0.kty == "RSA" && (kid == nil || $0.kid == kid) }), let key = publicKey(jwk) else {
            throw SignInError.invalidIDToken("no matching signing key")
        }
        var error: Unmanaged<CFError>?
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0] + "." + parts[1]).utf8) as CFData,
                                    signature as CFData, &error) else {
            throw SignInError.invalidIDToken("bad signature")
        }
        guard payload["iss"] as? String == issuer else { throw SignInError.invalidIDToken("issuer") }
        let audience: [String] = (payload["aud"] as? [String]) ?? ((payload["aud"] as? String).map { [$0] } ?? [])
        guard audience.contains(clientID) else { throw SignInError.invalidIDToken("audience") }
        guard let exp = payload["exp"] as? Double, Date(timeIntervalSince1970: exp) > now else { throw SignInError.invalidIDToken("expired") }
        guard payload["nonce"] as? String == nonce else { throw SignInError.invalidIDToken("nonce") }
        guard let sub = payload["sub"] as? String else { throw SignInError.invalidIDToken("no subject") }
        return Claims(subject: sub, email: payload["email"] as? String)
    }

    /// An RSA public key from a JWK's modulus and exponent (as the DER `RSAPublicKey` that Security takes).
    static func publicKey(_ jwk: JWK) -> SecKey? {
        guard let n = jwk.n.flatMap(base64URLDecode), let e = jwk.e.flatMap(base64URLDecode) else { return nil }
        func integer(_ bytes: Data) -> Data {
            var b = Data(bytes.drop { $0 == 0 })
            if let first = b.first, first & 0x80 != 0 { b.insert(0, at: 0) }
            return Data([0x02]) + length(b.count) + b
        }
        func length(_ n: Int) -> Data {
            if n < 128 { return Data([UInt8(n)]) }
            var bytes: [UInt8] = []
            var v = n
            while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
            return Data([0x80 | UInt8(bytes.count)] + bytes)
        }
        let body = integer(n) + integer(e)
        let der = Data([0x30]) + length(body.count) + body
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    // MARK: - The loopback callback

    /// Waits for the browser's redirect on 127.0.0.1 (port 1455, or the next free one up to 1465), answers it with a
    /// page saying the sign-in is done, and returns the URL it was called with. MCP sign-ins (`MCPOAuth`) use it with
    /// their own ports, path and page.
    public final class Callback: @unchecked Sendable {
        private let listener: NWListener
        public let redirect: URL
        private let path: String
        private let done: String
        private let lock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var result: Result<URL, Error>?

        public init(ports: ClosedRange<UInt16> = 1455...1465, path: String = ChatGPTPlan.callbackPath,
                    done: String = "kurtkode is signed in.") throws {
            self.path = path
            self.done = done
            var made: (NWListener, UInt16)?
            for p in ports {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!)
                params.allowLocalEndpointReuse = true
                if let l = try? NWListener(using: params) { made = (l, p); break }
            }
            guard let (l, port) = made else {
                throw SignInError.server("no free port for the sign-in callback (\(ports.lowerBound)–\(ports.upperBound))")
            }
            listener = l
            redirect = URL(string: "http://127.0.0.1:\(port)\(path)")!
            listener.newConnectionHandler = { [weak self] c in self?.serve(c) }
            listener.stateUpdateHandler = { [weak self] s in if case .failed(let e) = s { self?.complete(.failure(e)) } }
            listener.start(queue: .global())
        }

        private func serve(_ c: NWConnection) {
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
                guard let self else { return }
                let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let target = request.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let ok = target == self.path || target.hasPrefix(self.path + "?")
                let page = ok ? "<html><body style=\"font-family:-apple-system\"><h3>\(self.done)</h3>You can close this tab.</body></html>"
                              : "<html><body>Not found</body></html>"
                let response = "HTTP/1.1 \(ok ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                c.send(content: Data(response.utf8), completion: .contentProcessed { _ in c.cancel() })
                if ok, let url = URL(string: "http://127.0.0.1" + target) { self.complete(.success(url)) }
            }
        }

        private func complete(_ r: Result<URL, Error>) {
            let waiting: CheckedContinuation<URL, Error>? = lock.withLock {
                guard result == nil else { return nil }
                result = r
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: r)
            listener.cancel()
        }

        /// The callback's URL, or `SignInError.timedOut` after `timeout` seconds.
        public func wait(timeout: TimeInterval = 600) async throws -> URL {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.complete(.failure(SignInError.timedOut))
            }
            return try await withCheckedThrowingContinuation { c in
                let done: Result<URL, Error>? = lock.withLock {
                    if let result { return result }
                    continuation = c
                    return nil
                }
                if let done { c.resume(with: done) }
            }
        }

        public func cancel() { complete(.failure(CancellationError())) }
    }

    // MARK: - Signing in and out

    /// The whole sign-in: a listener on the loopback, the browser opened at OpenAI's page (`open`), the callback
    /// checked, the code exchanged, the ID token verified. `previous`: the account signing in again (its client id is
    /// reused, its ID token picks the account). Returns the credentials to keep; nothing is saved here.
    public static func signIn(hostID: String, previous: Credentials? = nil, session: URLSession = .shared,
                              timeout: TimeInterval = 600, open: @Sendable (URL) -> Void) async throws -> Credentials {
        let callback = try Callback()
        let attempt = Attempt(redirect: callback.redirect, clientID: previous?.clientID)
        open(authorizationURL(attempt, hostID: hostID, idTokenHint: previous.flatMap { $0.idToken.isEmpty ? nil : $0.idToken },
                              loginHint: previous?.email))
        let url = try await callback.wait(timeout: timeout)
        let (code, clientID) = try callbackResult(url, for: attempt)
        return try await finish(attempt, code: code, clientID: clientID, hostID: hostID, previous: previous, session: session)
    }

    /// Signs out: ends the renewable session at OpenAI, then clears the tokens and keeps the client id, the account and
    /// its ID token, so a later sign-in reuses the registration. Returns a note when OpenAI didn't confirm it.
    @discardableResult
    public static func signOut(account: String, store: Store, session: URLSession = .shared) async -> String? {
        guard var c = store.load(account) else { return nil }
        var note: String?
        do { try await revoke(c, session: session) }
        catch { note = "OpenAI didn't confirm the sign-out (\(error.localizedDescription)); the tokens are cleared here. "
            + "You can disconnect kurtkode in ChatGPT Settings → Security and login." }
        c.accessToken = ""
        c.refreshToken = nil
        c.scopes = []
        c.expiresAt = .distantPast
        try? store.save(c, account: account)
        return note
    }

    /// The first time an account is signed in with its plan: what OpenAI's guidelines ask apps to say once.
    public static let firstUseNotice = "You're using your ChatGPT plan: eligible requests in kurtkode count toward your plan's "
        + "Codex usage (Plus shares a five-hour limit with ChatGPT and Codex). Manage usage and set a limit for kurtkode in "
        + "ChatGPT Settings → Usage: \(manageUsageURL.absoluteString)"

    // MARK: - A fresh access token

    /// Where the app and the CLI keep credentials, and the lock directory for refreshes (Application Support's
    /// kurtkode/locks). Tests set their own.
    nonisolated(unsafe) public static var defaultStore: any Store = KeychainCredentials()
    nonisolated(unsafe) public static var lockDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "kurtkode/locks")

    /// An endpoint's token source for `ChatClient.bearer`.
    public static func bearer(for endpointID: UUID) -> @Sendable () async throws -> String {
        let store = defaultStore, locks = lockDirectory
        return { try await accessToken(account: endpointID.uuidString, store: store, lockDirectory: locks) }
    }

    /// The access token for an endpoint's requests, refreshed when it's about to lapse and saved back. Refreshes are
    /// serialized across processes with a file lock in `lockDirectory` (the app and the CLI can both be running, and
    /// a refresh token works once).
    public static func accessToken(account: String, store: Store, lockDirectory: URL, session: URLSession = .shared,
                                   tokenEndpoint: URL = tokenURL, now: @Sendable () -> Date = Date.init) async throws -> String {
        guard var c = store.load(account), !c.accessToken.isEmpty else { throw NotSignedIn() }
        guard c.usesPlan else { throw NotSignedIn(planDeclined: true) }
        guard c.needsRefresh(now: now()) else { return c.accessToken }
        try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
        let fd = open(lockDirectory.appending(path: "chatgpt-\(account).lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw SignInError.server("can't open the token lock") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        // Another process may have refreshed while this one waited for the lock.
        let stored = store.reload(account)
        if let fresh = stored, !fresh.needsRefresh(now: now()) { return fresh.accessToken }
        c = try await refresh(stored ?? c, session: session, tokenEndpoint: tokenEndpoint, now: now())
        try store.save(c, account: account)
        return c.accessToken
    }

    public struct NotSignedIn: Error, LocalizedError {
        public var planDeclined = false
        public var errorDescription: String? {
            planDeclined
                ? "This ChatGPT sign-in doesn't allow kurtkode to use your plan. Sign in again and allow it (kurtkode endpoint login chatgpt), or use another endpoint."
                : "Not signed in with ChatGPT: kurtkode endpoint login chatgpt (or Settings → Endpoints → Continue with ChatGPT)."
        }
    }

    // MARK: - Encoding

    static func randomToken(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return base64URL(Data(b))
    }

    static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
}
