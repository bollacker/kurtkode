import Foundation

/// API keys and other secrets, by service and account, kept together in one Keychain item (`SecretVault`) so a run
/// asks for the login password once at most.
public struct KeychainStore: Sendable {
    public let service: String
    let vault: SecretVault

    public init(service: String = "org.mlcommons.kurt.kurtkode.endpoint", vault: SecretVault = .shared) {
        self.service = service
        self.vault = vault
    }

    public enum KeychainError: Error, Sendable {
        case status(OSStatus)
    }

    public func apiKey(for endpointID: UUID) -> String? { secret(account: endpointID.uuidString) }
    public func setAPIKey(_ key: String, for endpointID: UUID) throws { try setSecret(key, account: endpointID.uuidString) }
    public func removeAPIKey(for endpointID: UUID) { removeSecret(account: endpointID.uuidString) }

    /// From memory after the run's first read; `fresh` reads the Keychain again (`SecretVault.secret`).
    public func secret(account: String, fresh: Bool = false) -> String? {
        // A key pasted with a line break or spaces around it: a header value with a line break is dropped (the
        // server then says the key is missing), so keys are trimmed both ways.
        vault.secret(service: service, account: account, fresh: fresh)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func setSecret(_ value: String, account: String) throws {
        try vault.set(value.trimmingCharacters(in: .whitespacesAndNewlines), service: service, account: account)
    }

    public func removeSecret(account: String) {
        try? vault.set(nil, service: service, account: account)
    }

    /// Where MCP server tokens are kept: one item per server name and host, so a token set for a server is
    /// never sent to another host that a config later gives the same name.
    public static let mcp = KeychainStore(service: "org.mlcommons.kurt.kurtkode.mcp")

    public static func mcpAccount(server: String, url: String) -> String {
        "\(server)@\(URL(string: url)?.host() ?? url)"
    }
}
