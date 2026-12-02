import Foundation
import Testing
@testable import AgentCore

/// One Keychain item for every secret, read once per process (`SecretVault`), so a run asks for the password once.
struct SecretVaultTests {
    static let endpoint = "org.mlcommons.kurt.kurtkode.endpoint"
    static let mcp = "org.mlcommons.kurt.kurtkode.mcp"
    static let chatgpt = "org.mlcommons.kurt.kurtkode.chatgpt"

    static func legacy(_ b: SecretVault.MemoryBackend, _ service: String, _ account: String, _ value: String) throws {
        try b.write(Data(value.utf8), service: service, account: account)
    }

    @Test func testsNeverOpenTheUsersKeychain() {
        #expect(SecretVault.runningTests)
        #expect(SecretVault.shared.backend is SecretVault.MemoryBackend)
    }

    @Test func aRunReadsTheKeychainOnceForAllItsSecrets() throws {
        let b = SecretVault.MemoryBackend()
        let setup = SecretVault(backend: b, lockFile: nil)
        for (i, k) in ["sk-or", "sk-ant", "sk-oai"].enumerated() {
            try KeychainStore(vault: setup).setAPIKey(k, for: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)")!)
        }
        try KeychainStore(service: Self.mcp, vault: setup).setSecret("tok", account: "srv@host")
        let before = b.reads
        let run = SecretVault(backend: b, lockFile: nil)   // a new process
        let keys = KeychainStore(vault: run)
        for i in 0..<3 { for _ in 0..<5 { _ = keys.apiKey(for: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)")!) } }
        #expect(keys.apiKey(for: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) == "sk-ant")
        #expect(KeychainStore(service: Self.mcp, vault: run).secret(account: "srv@host") == "tok")
        #expect(b.reads - before == 1)
    }

    @Test func olderItemsAreCopiedInOnceAndDeleted() throws {
        let b = SecretVault.MemoryBackend()
        let id = UUID()
        try Self.legacy(b, Self.endpoint, id.uuidString, " sk-old\n")
        try Self.legacy(b, Self.mcp, "srv@host", "tok")
        try Self.legacy(b, Self.chatgpt, id.uuidString, "{}")
        let first = SecretVault(backend: b, lockFile: nil)
        #expect(KeychainStore(vault: first).apiKey(for: id) == "sk-old")
        #expect(KeychainStore(service: Self.chatgpt, vault: first).secret(account: id.uuidString) == "{}")
        #expect(!b.has(service: Self.endpoint, account: id.uuidString) && !b.has(service: Self.mcp, account: "srv@host"))
        #expect(b.has(service: SecretVault.service, account: SecretVault.account))
        // The next process reads the one item only.
        let before = b.reads
        #expect(KeychainStore(service: Self.mcp, vault: SecretVault(backend: b, lockFile: nil)).secret(account: "srv@host") == "tok")
        #expect(b.reads - before == 1)
    }

    @Test func aValueSavedInTheVaultBeatsAnOlderItem() throws {
        let b = SecretVault.MemoryBackend()
        let id = UUID()
        try KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).setAPIKey("sk-new", for: id)
        try Self.legacy(b, Self.endpoint, id.uuidString, "sk-old")   // an older build saved it after
        #expect(KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: id) == "sk-new")
        #expect(!b.has(service: Self.endpoint, account: id.uuidString))
    }

    @Test func anItemThatCantBeReadIsKeptAndAskedForNextRun() throws {
        let b = SecretVault.MemoryBackend()
        let id = UUID()
        try Self.legacy(b, Self.endpoint, id.uuidString, "sk-old")
        b.unreadable = [SecretVault.key(service: Self.endpoint, account: id.uuidString)]
        #expect(KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: id) == nil)
        #expect(b.has(service: Self.endpoint, account: id.uuidString))
        b.unreadable = []
        #expect(KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: id) == "sk-old")
    }

    @Test func anItemThatWontDeleteIsntCopiedOrAskedForAgain() throws {
        let b = SecretVault.MemoryBackend()
        let id = UUID()
        try Self.legacy(b, Self.endpoint, id.uuidString, "sk-old")
        b.undeletable = [SecretVault.key(service: Self.endpoint, account: id.uuidString)]
        _ = KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: id)
        #expect(b.has(service: Self.endpoint, account: id.uuidString))
        let before = b.reads
        #expect(KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: id) == "sk-old")
        #expect(b.reads - before == 1)
    }

    @Test func twoProcessesWritingKeepEachOthersChanges() throws {
        let b = SecretVault.MemoryBackend()
        let app = SecretVault(backend: b, lockFile: nil), cli = SecretVault(backend: b, lockFile: nil)
        let x = UUID(), y = UUID()
        _ = KeychainStore(vault: app).apiKey(for: x)   // the app has read (and holds) the vault
        try KeychainStore(vault: cli).setAPIKey("sk-x", for: x)
        try KeychainStore(vault: app).setAPIKey("sk-y", for: y)
        let later = KeychainStore(vault: SecretVault(backend: b, lockFile: nil))
        #expect(later.apiKey(for: x) == "sk-x" && later.apiKey(for: y) == "sk-y")
        // Memory is the process's view until a fresh read.
        try KeychainStore(vault: cli).setAPIKey("sk-x2", for: x)
        #expect(KeychainStore(vault: app).secret(account: x.uuidString) == "sk-x")
        #expect(KeychainStore(vault: app).secret(account: x.uuidString, fresh: true) == "sk-x2")
        KeychainStore(vault: app).removeAPIKey(for: y)
        #expect(KeychainStore(vault: SecretVault(backend: b, lockFile: nil)).apiKey(for: y) == nil)
    }

    @Test func aChatGPTRefreshInAnotherProcessIsSeenUnderTheLock() throws {
        let b = SecretVault.MemoryBackend()
        let app = ChatGPTPlan.KeychainCredentials(keychain: KeychainStore(service: Self.chatgpt, vault: SecretVault(backend: b, lockFile: nil)))
        let cli = ChatGPTPlan.KeychainCredentials(keychain: KeychainStore(service: Self.chatgpt, vault: SecretVault(backend: b, lockFile: nil)))
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = ChatGPTPlan.Credentials(email: nil, subject: "s", clientID: "c", hostID: "h", idToken: "i", accessToken: "old",
                                          refreshToken: "r1", expiresAt: now, scopes: [ChatGPTPlan.planScope], savedAt: now)
        try app.save(old, account: "e")
        #expect(app.load("e")?.accessToken == "old")
        var new = old
        new.accessToken = "new"; new.refreshToken = "r2"
        try cli.save(new, account: "e")
        #expect(app.load("e")?.accessToken == "old")
        #expect(app.reload("e")?.refreshToken == "r2")
    }
}
