import Foundation
import Security

/// All of kurtkode's secrets (endpoint keys, MCP tokens, the ChatGPT sign-in) in one Keychain item, read once per
/// process and kept in memory. macOS asks for the login password once per item a program reads, and again after
/// every rebuild (the binaries are signed ad hoc), so one item is one prompt per run at most.
///
/// Secrets saved one item each by older builds are copied in the first time a process finds them, then deleted; the
/// vault lists what it copied, so an item that won't delete isn't copied (or asked for) again.
public final class SecretVault: @unchecked Sendable {
    /// The Keychain, or memory in tests. `accounts` reads attributes only, which never asks for the password.
    public protocol Backend: Sendable {
        func read(service: String, account: String) -> Data?
        func write(_ data: Data, service: String, account: String) throws
        @discardableResult func delete(service: String, account: String) -> Bool
        func accounts(service: String) -> [String]
    }

    public static let service = "org.mlcommons.kurt.kurtkode.vault"
    public static let account = "secrets"
    /// Where older builds kept one item per secret.
    public static let legacyServices = ["org.mlcommons.kurt.kurtkode.endpoint", "org.mlcommons.kurt.kurtkode.mcp",
                                        "org.mlcommons.kurt.kurtkode.chatgpt"]

    struct Contents: Codable, Equatable {
        var version = 1
        /// By `key(service:account:)`.
        var secrets: [String: String] = [:]
        /// The older items copied in, by the same key.
        var migrated: [String] = []
    }

    static func key(service: String, account: String) -> String { service + "\n" + account }

    /// The process's vault: the login keychain, except in a test process, which gets memory. Opening it copies the
    /// older items in and deletes them, which a test run must never do to the user's own. KURTKODE_NO_KEYCHAIN=1 (an
    /// isolated run of the app or the CLI) also gets memory, so nothing it saves or reads (an MCP server's sign-in or
    /// token) reaches the Keychain.
    public static let shared = runningTests || ProcessInfo.processInfo.environment["KURTKODE_NO_KEYCHAIN"] == "1"
        ? SecretVault(backend: MemoryBackend(), lockFile: nil)
        : SecretVault(backend: KeychainBackend(), lockFile: ChatGPTPlan.lockDirectory.appending(path: "vault.lock"))

    static var runningTests: Bool {
        let p = ProcessInfo.processInfo
        if p.environment["XCTestConfigurationFilePath"] != nil || p.environment["XCTestBundlePath"] != nil { return true }
        if ["xctest", "swiftpm-testing-helper"].contains(p.processName) { return true }
        return Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }

    let backend: any Backend
    /// Serializes writes across processes (the app and the CLI can both be running); nil in tests.
    let lockFile: URL?
    private let lock = NSLock()
    private var cache: Contents?

    public init(backend: any Backend, lockFile: URL?) {
        self.backend = backend
        self.lockFile = lockFile
    }

    /// The secret, from memory after the process's first read. `fresh` reads the Keychain again, for a value another
    /// process may have changed (a ChatGPT token refresh).
    public func secret(service: String, account: String, fresh: Bool = false) -> String? {
        lock.withLock {
            if fresh || cache == nil { cache = load() }
            return cache?.secrets[Self.key(service: service, account: account)]
        }
    }

    /// Saves (or, with nil, removes) a secret. The vault is read again first, under the file lock, so a change another
    /// process made since this one read it is kept.
    public func set(_ value: String?, service: String, account: String) throws {
        try lock.withLock {
            try exclusively {
                var c = readVault() ?? Contents()
                c.secrets[Self.key(service: service, account: account)] = value
                try save(c)
                cache = c
            }
        }
    }

    /// The vault as stored, with any older items copied in.
    private func load() -> Contents {
        let stored = readVault()
        let pending = Self.legacyServices.flatMap { s in backend.accounts(service: s).map { (s, $0) } }
            .filter { !(stored?.migrated.contains(Self.key(service: $0.0, account: $0.1)) ?? false) }
        guard !pending.isEmpty else { return stored ?? Contents() }
        do {
            return try exclusively {
                var c = readVault() ?? Contents()
                var copied: [(String, String)] = []
                for (s, a) in pending where !c.migrated.contains(Self.key(service: s, account: a)) {
                    // Not copied when it can't be read (the prompt was denied): asked again on the next run.
                    guard let data = backend.read(service: s, account: a), let value = String(data: data, encoding: .utf8) else { continue }
                    let k = Self.key(service: s, account: a)
                    if c.secrets[k] == nil { c.secrets[k] = value }   // a newer value saved here wins
                    c.migrated.append(k)
                    copied.append((s, a))
                }
                if !copied.isEmpty {
                    try save(c)
                    for (s, a) in copied { backend.delete(service: s, account: a) }
                }
                return c
            }
        } catch {
            return stored ?? Contents()
        }
    }

    private func readVault() -> Contents? {
        backend.read(service: Self.service, account: Self.account).flatMap { try? JSONDecoder().decode(Contents.self, from: $0) }
    }

    private func save(_ c: Contents) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try backend.write(e.encode(c), service: Self.service, account: Self.account)
    }

    private func exclusively<T>(_ body: () throws -> T) throws -> T {
        guard let lockFile else { return try body() }
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// Generic-password items in the login keychain.
    public struct KeychainBackend: Backend {
        public init() {}

        private func query(_ service: String, _ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }

        public func read(service: String, account: String) -> Data? {
            var q = query(service, account)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
            return item as? Data
        }

        public func write(_ data: Data, service: String, account: String) throws {
            let q = query(service, account)
            let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = q
                add[kSecValueData as String] = data
                add[kSecAttrLabel as String] = "kurtkode secrets"
                let s = SecItemAdd(add as CFDictionary, nil)
                guard s == errSecSuccess else { throw KeychainStore.KeychainError.status(s) }
            } else if status != errSecSuccess {
                throw KeychainStore.KeychainError.status(status)
            }
        }

        @discardableResult public func delete(service: String, account: String) -> Bool {
            SecItemDelete(query(service, account) as CFDictionary) == errSecSuccess
        }

        public func accounts(service: String) -> [String] {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
            var items: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &items) == errSecSuccess, let list = items as? [[String: Any]] else { return [] }
            return list.compactMap { $0[kSecAttrAccount as String] as? String }
        }
    }

    /// For tests: items in memory, with a count of reads that would have asked for the password.
    public final class MemoryBackend: Backend, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        public private(set) var reads = 0
        public var unreadable: Set<String> = []
        public var undeletable: Set<String> = []
        public init() {}
        public func read(service: String, account: String) -> Data? {
            lock.withLock {
                reads += 1
                let k = SecretVault.key(service: service, account: account)
                return unreadable.contains(k) ? nil : items[k]
            }
        }
        public func write(_ data: Data, service: String, account: String) throws {
            lock.withLock { items[SecretVault.key(service: service, account: account)] = data }
        }
        @discardableResult public func delete(service: String, account: String) -> Bool {
            lock.withLock {
                let k = SecretVault.key(service: service, account: account)
                return undeletable.contains(k) ? false : items.removeValue(forKey: k) != nil
            }
        }
        public func accounts(service: String) -> [String] {
            lock.withLock { items.keys.filter { $0.hasPrefix(service + "\n") }.map { String($0.dropFirst(service.count + 1)) } }
        }
        public func has(service: String, account: String) -> Bool {
            lock.withLock { items[SecretVault.key(service: service, account: account)] != nil }
        }
    }
}
