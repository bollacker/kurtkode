import Foundation

/// Saves an "always allow" past the session, as an allow rule in a settings file (Claude Code's format), so the next
/// session doesn't ask again. A project's rule goes in its `.kurtkode/settings.local.json` (personal: git-ignored, as
/// Claude Code's `settings.local.json`); a chat's, which has no project, in the user's `~/.kurtkode/settings.json`.
///
/// A project's allow rules run only once the user has approved them (`PermissionApprovals`, by fingerprint), so a cloned
/// repository can't grant itself commands. The user's own saved rule mustn't make them approve the project's rules
/// again: when the project's allow rules were approved (or there were none), the new set is approved too. When some
/// were waiting for approval, they still wait, the saved rule with them.
public struct RuleSaver: Sendable {
    /// The project, or nil for the user's own file.
    public let root: URL?
    public let approvals: PermissionApprovals
    public let home: URL

    public init(root: URL?, approvals: PermissionApprovals, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = root
        self.approvals = approvals
        self.home = home
    }

    /// Where a saved rule goes.
    public var file: URL {
        root.map { $0.appending(path: ".kurtkode/settings.local.json") } ?? home.appending(path: ".kurtkode/settings.json")
    }

    /// Where it applies, for the card: "this project" or "every session".
    public var scope: String { root == nil ? "every session" : "this project" }

    /// The file as the user knows it: `~/…` for one in the home folder, else relative to the project.
    public var fileName: String {
        if let root, file.path.hasPrefix(root.path + "/") { return String(file.path.dropFirst(root.path.count + 1)) }
        return file.path.hasPrefix(home.path + "/") ? "~/" + file.path.dropFirst(home.path.count + 1) : file.path
    }

    /// A session rule as a settings-file rule (`Write`, `Bash(git status:*)`, `WebFetch(domain:example.com)`), or nil
    /// when the file's format can't say the same thing: a command with `*` in it would become a wildcard there.
    public static func text(_ rule: AllowRule) -> String? {
        switch rule.kind {
        case .tool:
            return PermissionRules.claudeNames[rule.value] ?? rule.value
        case .webDomain:
            let d = rule.value.trimmingCharacters(in: .whitespaces)
            guard !d.isEmpty, !d.contains(where: { "()* ".contains($0) }) else { return nil }
            return "WebFetch(domain:\(d))"
        case .commandPrefix:
            // The session rule matches by leading words; `:*` is the file's way of saying the same.
            let words = rule.value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty, !words.contains("*"), !words.contains("\n") else { return nil }
            return "Bash(\(words):*)"
        }
    }

    /// Whether this rule can be saved.
    public func canSave(_ rule: AllowRule) -> Bool { Self.text(rule) != nil }

    /// Adds the rule to the file's `permissions.allow` (once), keeping everything else in it. Returns the rule's text.
    @discardableResult
    public func save(_ rule: AllowRule) throws -> String {
        guard let text = Self.text(rule) else { throw SaveError("\(rule.displayName) can't be written as a settings rule") }
        // Read the project's allow rules before the change, to know whether the user had approved them.
        let approvedBefore = root.map { root in
            let allow = PermissionRules.projectAllow(root)
            return allow.isEmpty || approvals.isApproved(PermissionsSection(allow: allow.map(\.rule)).allowFingerprint, workspace: root)
        } ?? true

        let fm = FileManager.default
        var object: [String: Any] = [:]
        let existed = fm.fileExists(atPath: file.path)
        if existed {
            let data = try Data(contentsOf: file)
            if !data.isEmpty {
                guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw SaveError("\(fileName) isn't a JSON object; the rule wasn't saved")
                }
                object = parsed
            }
        }
        var permissions = object["permissions"] as? [String: Any] ?? [:]
        if object["permissions"] != nil, object["permissions"] as? [String: Any] == nil {
            throw SaveError("\(fileName) has a \"permissions\" that isn't an object; the rule wasn't saved")
        }
        var allow = permissions["allow"] as? [String] ?? []
        if permissions["allow"] != nil, permissions["allow"] as? [String] == nil {
            throw SaveError("\(fileName) has a \"permissions.allow\" that isn't a list of strings; the rule wasn't saved")
        }
        guard !allow.contains(text) else { return text }
        allow.append(text)
        permissions["allow"] = allow
        object["permissions"] = permissions

        let folder = file.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let out = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (out + Data("\n".utf8)).write(to: file, options: .atomic)
        // A new personal file in a project stays out of git, unless the folder already says what to ignore.
        if root != nil, !existed {
            let ignore = folder.appending(path: ".gitignore")
            if !fm.fileExists(atPath: ignore.path) { try? Data("settings.local.json\n".utf8).write(to: ignore, options: .atomic) }
        }
        if let root, approvedBefore {
            let allowNow = PermissionRules.projectAllow(root).map(\.rule)
            try approvals.approve(PermissionsSection(allow: allowNow).allowFingerprint, workspace: root)
        }
        return text
    }

    public struct SaveError: Error, LocalizedError {
        public let message: String
        init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}
