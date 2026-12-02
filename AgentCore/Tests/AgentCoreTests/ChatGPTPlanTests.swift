import CryptoKit
import Foundation
import Security
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

/// CACHING_PLAN.md 3.2: Sign in with ChatGPT, offline: the authorization request, the callback, the ID token's checks,
/// the token exchange and refresh (against MockServer), and the loopback listener.
struct ChatGPTPlanTests {
    /// An RSA key pair, its JWK, and a signer for test ID tokens.
    struct Signer {
        let key: SecKey
        let jwk: ChatGPTPlan.JWK

        init() throws {
            let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
            var error: Unmanaged<CFError>?
            key = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, &error))
            let pub = try #require(SecKeyCopyPublicKey(key))
            let der = try #require(SecKeyCopyExternalRepresentation(pub, nil) as Data?)
            let (n, e) = try Self.modulusAndExponent(der)
            jwk = ChatGPTPlan.JWK(kid: "k1", kty: "RSA", n: ChatGPTPlan.base64URL(n), e: ChatGPTPlan.base64URL(e))
        }

        /// PKCS#1 RSAPublicKey: SEQUENCE { INTEGER n, INTEGER e }.
        static func modulusAndExponent(_ der: Data) throws -> (Data, Data) {
            let b = [UInt8](der)
            var i = 0
            func length() -> Int {
                let first = Int(b[i]); i += 1
                guard first & 0x80 != 0 else { return first }
                var n = 0
                for _ in 0..<(first & 0x7f) { n = n << 8 | Int(b[i]); i += 1 }
                return n
            }
            func integer() -> Data { i += 1; let n = length(); defer { i += n }; return Data(b[i..<i + n]) }
            i += 1; _ = length()
            return (integer(), integer())
        }

        func token(_ claims: [String: Any], kid: String = "k1") throws -> String {
            let header = ChatGPTPlan.base64URL(try JSONSerialization.data(withJSONObject: ["alg": "RS256", "kid": kid]))
            let payload = ChatGPTPlan.base64URL(try JSONSerialization.data(withJSONObject: claims))
            let input = Data((header + "." + payload).utf8)
            var error: Unmanaged<CFError>?
            let sig = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, input as CFData, &error) as Data?)
            return header + "." + payload + "." + ChatGPTPlan.base64URL(sig)
        }
    }

    static func claims(nonce: String, aud: String = "oaiapp_123", exp: Date = Date().addingTimeInterval(3600)) -> [String: Any] {
        ["iss": "https://auth.openai.com", "aud": aud, "sub": "user-1", "email": "a@example.com", "nonce": nonce,
         "exp": exp.timeIntervalSince1970]
    }

    @Test func theFirstSignInRegistersAndLaterOnesReuseTheClient() throws {
        let redirect = URL(string: "http://127.0.0.1:1455/auth/callback")!
        let first = ChatGPTPlan.Attempt(redirect: redirect, clientID: nil)
        let url = ChatGPTPlan.authorizationURL(first, hostID: "urn:uuid:abc")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
        #expect(items["client_id"] == "dynamic_agent_client" && items["agent_name_hint"] == "kurtkode")
        #expect(items["ext_agent_host_id"] == "urn:uuid:abc" && items["resource"] == "https://api.openai.com/v1")
        #expect(items["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        #expect(items["code_challenge_method"] == "S256" && items["redirect_uri"] == redirect.absoluteString)
        // The challenge is the verifier's SHA-256, base64url without padding.
        #expect(items["code_challenge"] == ChatGPTPlan.base64URL(Data(SHA256.hash(data: Data(first.verifier.utf8)))))
        #expect(!(items["code_challenge"] ?? "=").contains("="))
        let again = ChatGPTPlan.Attempt(redirect: redirect, clientID: "oaiapp_123")
        let url2 = ChatGPTPlan.authorizationURL(again, hostID: "urn:uuid:abc", idTokenHint: "t.t.t", loginHint: "a@example.com")
        let s = url2.absoluteString
        #expect(s.contains("client_id=oaiapp_123") && !s.contains("agent_name_hint") && s.contains("id_token_hint=t.t.t"))
        #expect(s.contains("login_hint=a%40example.com"))
    }

    @Test func theCallbackIsCheckedBeforeAnythingIsKept() throws {
        let redirect = URL(string: "http://127.0.0.1:1455/auth/callback")!
        let a = ChatGPTPlan.Attempt(redirect: redirect, clientID: nil)
        func cb(_ q: String) -> URL { URL(string: redirect.absoluteString + "?" + q)! }
        let ok = try ChatGPTPlan.callbackResult(cb("code=C&state=\(a.state)&client_id=oaiapp_9&scope=openid"), for: a)
        #expect(ok.code == "C" && ok.clientID == "oaiapp_9")
        #expect(throws: ChatGPTPlan.SignInError.stateMismatch) { try ChatGPTPlan.callbackResult(cb("code=C&state=other&client_id=x"), for: a) }
        #expect(throws: ChatGPTPlan.SignInError.declined) { try ChatGPTPlan.callbackResult(cb("error=access_denied&state=\(a.state)"), for: a) }
        #expect(throws: ChatGPTPlan.SignInError.noClientID) { try ChatGPTPlan.callbackResult(cb("code=C&state=\(a.state)"), for: a) }
        let b = ChatGPTPlan.Attempt(redirect: redirect, clientID: "oaiapp_9")
        #expect(try ChatGPTPlan.callbackResult(cb("code=D&state=\(b.state)"), for: b).clientID == "oaiapp_9")
        #expect(throws: ChatGPTPlan.SignInError.clientChanged) { try ChatGPTPlan.callbackResult(cb("code=D&state=\(b.state)&client_id=oaiapp_other"), for: b) }
    }

    @Test func theIDTokenIsVerified() throws {
        let s = try Signer()
        let good = try s.token(Self.claims(nonce: "N"))
        let c = try ChatGPTPlan.verifyIDToken(good, keys: [s.jwk], clientID: "oaiapp_123", nonce: "N")
        #expect(c == ChatGPTPlan.Claims(subject: "user-1", email: "a@example.com"))
        func fails(_ token: String, _ why: String, nonce: String = "N", client: String = "oaiapp_123") {
            #expect(throws: ChatGPTPlan.SignInError.invalidIDToken(why)) {
                try ChatGPTPlan.verifyIDToken(token, keys: [s.jwk], clientID: client, nonce: nonce)
            }
        }
        fails(good, "nonce", nonce: "M")
        fails(good, "audience", client: "oaiapp_other")
        fails(try s.token(Self.claims(nonce: "N", exp: Date().addingTimeInterval(-10))), "expired")
        fails(try s.token(Self.claims(nonce: "N"), kid: "unknown"), "no matching signing key")
        // Another key's signature.
        let other = try Signer()
        fails(try other.token(Self.claims(nonce: "N")), "bad signature")
    }

    @Test func signingInAndRefreshingAgainstATokenServer() async throws {
        let s = try Signer()
        let redirect = URL(string: "http://127.0.0.1:1455/auth/callback")!
        let a = ChatGPTPlan.Attempt(redirect: redirect, clientID: nil)
        let t0 = Date(timeIntervalSince1970: 2_000_000_000)
        let id = try s.token(Self.claims(nonce: a.nonce, exp: t0.addingTimeInterval(3600)))
        let jwk = s.jwk
        let exchange = try JSONSerialization.data(withJSONObject: [
            "access_token": "AT1", "refresh_token": "RT1", "id_token": id, "expires_in": 3600,
            "scope": "chatgpt.tokens.use.direct email offline_access openid profile resource.invoke"])
        let refreshed = try JSONSerialization.data(withJSONObject: ["access_token": "AT2", "refresh_token": "RT2", "expires_in": 3600])
        let (client, host) = MockServer.client(.init(turns: [[exchange], [refreshed]]))
        let endpoint = URL(string: "http://\(host)/oauth/token")!
        let creds = try await ChatGPTPlan.finish(a, code: "C", clientID: "oaiapp_123", hostID: "urn:uuid:h", session: client.session,
                                                 keys: { [jwk] }, tokenEndpoint: endpoint, now: t0)
        #expect(creds.usesPlan && creds.accessToken == "AT1" && creds.refreshToken == "RT1" && creds.subject == "user-1")
        let form = String(decoding: try #require(MockServer.requestBodies(host).first), as: UTF8.self)
        #expect(form.contains("grant_type=authorization_code") && form.contains("code_verifier=\(a.verifier)"))
        #expect(form.contains("client_id=oaiapp_123") && form.contains("resource=https%3A%2F%2Fapi.openai.com%2Fv1"))

        let store = ChatGPTPlan.MemoryStore()
        try store.save(creds, account: "e1")
        let locks = FileManager.default.temporaryDirectory.appending(path: "kk-locks-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: locks) }
        // Within the hour: the stored token, no request.
        #expect(try await ChatGPTPlan.accessToken(account: "e1", store: store, lockDirectory: locks, session: client.session,
                                                  tokenEndpoint: endpoint, now: { t0.addingTimeInterval(600) }) == "AT1")
        #expect(MockServer.requestBodies(host).count == 1)
        // Near the end of it: refreshed, and the rotated refresh token kept with the new access token.
        #expect(try await ChatGPTPlan.accessToken(account: "e1", store: store, lockDirectory: locks, session: client.session,
                                                  tokenEndpoint: endpoint, now: { t0.addingTimeInterval(3400) }) == "AT2")
        let saved = try #require(store.load("e1"))
        #expect(saved.refreshToken == "RT2" && saved.accessToken == "AT2" && saved.usesPlan)
        let refreshForm = String(decoding: MockServer.requestBodies(host)[1], as: UTF8.self)
        #expect(refreshForm.contains("grant_type=refresh_token") && refreshForm.contains("refresh_token=RT1") && !refreshForm.contains("scope="))
    }

    @Test func aSignInWithoutThePlanScopeIsNotUsedForRequests() async throws {
        let store = ChatGPTPlan.MemoryStore()
        let c = ChatGPTPlan.Credentials(email: nil, subject: "s", clientID: "c", hostID: "h", idToken: "i", accessToken: "A",
                                        refreshToken: "R", expiresAt: Date().addingTimeInterval(3600), scopes: ["openid", "email"],
                                        savedAt: Date())
        try store.save(c, account: "e")
        await #expect(throws: ChatGPTPlan.NotSignedIn.self) {
            try await ChatGPTPlan.accessToken(account: "e", store: store, lockDirectory: FileManager.default.temporaryDirectory)
        }
        await #expect(throws: ChatGPTPlan.NotSignedIn.self) {
            try await ChatGPTPlan.accessToken(account: "none", store: store, lockDirectory: FileManager.default.temporaryDirectory)
        }
    }

    @Test func theLoopbackListenerReturnsTheCallback() async throws {
        let cb = try ChatGPTPlan.Callback(ports: 1466...1476)
        #expect(cb.redirect.absoluteString.hasPrefix("http://127.0.0.1:14") && cb.redirect.path == "/auth/callback")
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            _ = try? await URLSession.shared.data(from: URL(string: cb.redirect.absoluteString + "?code=C&state=S")!)
        }
        let url = try await cb.wait(timeout: 10)
        #expect(url.query == "code=C&state=S")
    }

    @Test func theHostIDIsMadeOnceAndKept() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "kk-host-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = ChatGPTPlan.hostID(in: dir)
        #expect(a.hasPrefix("urn:uuid:") && ChatGPTPlan.hostID(in: dir) == a)
    }
}

/// 3.4: the CLI's view of a ChatGPT sign-in, and signing out (offline: a sign-in without a refresh token has nothing
/// to revoke at OpenAI).
struct ChatGPTPlanCLITests {
    static func creds(scopes: [String] = ["openid", ChatGPTPlan.planScope], refresh: String? = nil, minutes: Double = 30) -> ChatGPTPlan.Credentials {
        ChatGPTPlan.Credentials(email: "a@example.com", subject: "s", clientID: "oaiapp_1", hostID: "urn:uuid:h", idToken: "i.d.t",
                                accessToken: "AT", refreshToken: refresh, expiresAt: Date().addingTimeInterval(minutes * 60),
                                scopes: scopes, savedAt: Date())
    }

    @Test func doctorSaysWhereTheSignInStands() throws {
        let e = Endpoint(name: "ChatGPT", kind: .chatgpt, baseURL: ChatGPTPlan.baseURL)
        let store = ChatGPTPlan.MemoryStore()
        #expect(SetupCommands.chatGPTCheck(e, store: store).text.contains("not signed in"))
        try store.save(Self.creds(scopes: ["openid"]), account: e.id.uuidString)
        #expect(SetupCommands.chatGPTCheck(e, store: store).text.contains("without plan use"))
        try store.save(Self.creds(refresh: "RT"), account: e.id.uuidString)
        let ok = SetupCommands.chatGPTCheck(e, store: store)
        #expect(ok.ok == true && ok.text.contains("a@example.com") && ok.text.contains("oaiapp_1") && ok.text.contains("more minutes"))
    }

    @Test func signingOutKeepsTheRegistration() async throws {
        let store = ChatGPTPlan.MemoryStore()
        try store.save(Self.creds(), account: "e")
        #expect(await ChatGPTPlan.signOut(account: "e", store: store) == nil)
        let after = try #require(store.load("e"))
        #expect(after.accessToken.isEmpty && after.refreshToken == nil && !after.usesPlan)
        #expect(after.clientID == "oaiapp_1" && after.idToken == "i.d.t" && after.email == "a@example.com")
        await #expect(throws: ChatGPTPlan.NotSignedIn.self) {
            try await ChatGPTPlan.accessToken(account: "e", store: store, lockDirectory: FileManager.default.temporaryDirectory)
        }
    }
}
