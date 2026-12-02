import Foundation
import Testing
@testable import AgentCore

/// Many child processes at once mustn't use up GCD's shared pool (about 64 threads): with the waits for a child, its
/// pipe reads, and its stdin writes all in that pool, enough at once queued work no thread was left to run, and every
/// caller waited forever (the full suite hung for 5 hours). They now block threads of their own (`OwnThread`).
@Suite struct ThreadStarvationTests {
    @Test(.timeLimit(.minutes(1))) func manyGitCommandsWithInputAtOnceAllFinish() async throws {
        let ws = try makeProject(git: true)
        let repo = GitRepo(root: ws.root)
        let n = 150
        let hashes = try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<n {
                group.addTask { try await repo.git(["hash-object", "--stdin"], input: "blob \(i)\n") }
            }
            var all: [String] = []
            for try await h in group { all.append(h.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return all
        }
        #expect(hashes.count == n && Set(hashes).count == n && hashes.allSatisfy { $0.count == 40 })
    }
}
