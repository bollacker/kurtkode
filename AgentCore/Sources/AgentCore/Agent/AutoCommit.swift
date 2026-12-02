import Foundation

/// Optional auto-commit per run (U18), off by default: after a run that finished, the files its edit tools changed are
/// committed, and only those (`git commit --only`, so what the user staged stays staged), with a message from the request
/// and a trailer the user sets. No model writes the message: it costs nothing.
///
/// It stays out of the user's way: nothing happens outside a git repository, after a run that stopped early, or when a
/// file the run changed already had uncommitted changes before the run (they'd be committed as the run's); then it says
/// why. Files changed by commands (a formatter, a build) aren't the run's to commit.
public enum AutoCommit {
    public static let defaultTrailer = "Generated-by: kurtkode ({model})"

    /// Paths with uncommitted changes (tracked or not), relative to the root; nil outside a git repository.
    public static func dirty(_ root: URL) async -> Set<String>? {
        let repo = GitRepo(root: root)
        guard let status = try? await repo.status() else { return nil }
        return Set(status.files.map(\.path))
    }

    /// The files the run's edit tools changed, in `messages` (the run's), as the project names them.
    public static func changedFiles(_ messages: [ChatMessage], root: URL) -> [String] {
        var facts = SessionFacts()
        facts.absorb(messages, root: root.path)
        return facts.changeOrder
    }

    /// The message: the request's first line as the subject (cut to 72 characters), the files, and the trailer with
    /// `{model}` filled in. An empty trailer adds none.
    public static func message(request: String, model: String, trailer: String, files: [String]) -> String {
        var subject = request.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if subject.isEmpty { subject = "Changes by kurtkode" }
        if subject.count > 72 { subject = String(subject.prefix(71)) + "…" }
        var text = subject + "\n\nFiles: " + files.joined(separator: ", ")
        let t = trailer.replacingOccurrences(of: "{model}", with: model).trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { text += "\n\n" + t }
        return text
    }

    /// What happened, for the user; nil when there was nothing to commit (not a repository, nothing changed).
    /// `changed`: the run's `filesChanged`; `dirtyBefore`: `dirty` from before the run.
    public static func commit(root: URL, changed: [String], dirtyBefore: Set<String>?, request: String, model: String,
                              trailer: String) async -> String? {
        guard let dirtyBefore, let dirtyNow = await dirty(root) else { return nil }
        let base = root.standardizedFileURL.path + "/"
        let paths = Array(Set(changed.map { $0.hasPrefix(base) ? String($0.dropFirst(base.count)) : $0 }))
            .filter { dirtyNow.contains($0) }.sorted()
        guard !paths.isEmpty else { return nil }
        let theirs = paths.filter { dirtyBefore.contains($0) }
        guard theirs.isEmpty else {
            return "Not committed: " + theirs.joined(separator: ", ") + " had"
                + " uncommitted changes of yours before the run, which a commit would take along. Commit it yourself."
        }
        let repo = GitRepo(root: root)
        do {
            try await repo.stage(paths)
            let line = try await repo.commit(message: message(request: request, model: model, trailer: trailer, files: paths), only: paths)
            return "Committed \(line) (\(paths.count) file\(paths.count == 1 ? "" : "s"))."
        } catch {
            return "The auto-commit failed: " + ((error as? LocalizedError)?.errorDescription ?? "\(error)")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

extension GitRepo {
    /// Commits `paths` only (`git commit --only`): what else is staged stays staged. Returns "abc1234 subject".
    @discardableResult
    public func commit(message: String, only paths: [String]) async throws -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure(message: "The commit message is empty.") }
        _ = try await git(["commit", "-q", "-F", "-", "--only", "--"] + paths, input: text)
        return try await lastCommit() ?? ""
    }
}
