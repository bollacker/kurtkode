import Foundation
import Testing
@testable import AgentCore
@testable import EvalKit

/// `--chain` (Chain.swift): each task's snapshot laid into the one project folder.
@Suite struct ChainTests {
    /// Two snapshots of one project: t2 has `b.txt` where t1 has `a.txt`.
    static func fixtures() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "kk-chain-\(UUID().uuidString.prefix(6))")
        for (id, file) in [("t1", "a.txt"), ("t2", "b.txt")] {
            let src = root.appending(path: "src-of-\(id)")
            try fm.createDirectory(at: src.appending(path: "src"), withIntermediateDirectories: true)
            try "\(id)\n".write(to: src.appending(path: "src/\(file)"), atomically: true, encoding: .utf8)
            #expect(shell("cd \(q(src.path)) && tar -czf ../\(id).tgz .").status == 0)
        }
        let json = """
        {"testCommand": "true", "tasks": [{"id": "t1", "title": "One", "prompt": "Do one."}, {"id": "t2", "title": "Two", "prompt": "Do two."}]}
        """
        try json.write(to: root.appending(path: "tasks.json"), atomically: true, encoding: .utf8)
        return root
    }

    @Test func eachTaskGetsItsOwnSnapshotOnOneHistory() throws {
        let root = try Self.fixtures()
        defer { try? FileManager.default.removeItem(at: root) }
        let tasks = try TaskBank.loadReal(from: root)
        let fm = FileManager.default
        let dir = root.appending(path: "run")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        #expect(try Chain.lay(tasks[0], in: dir) == "Do one.")
        #expect(fm.fileExists(atPath: dir.appending(path: "src/a.txt").path))
        #expect(fm.fileExists(atPath: dir.appending(path: ".kurtkode/settings.json").path))
        // The first task's run: an edit, a commit of its own, a stray file.
        try "changed\n".write(to: dir.appending(path: "src/a.txt"), atomically: true, encoding: .utf8)
        _ = shell("cd \(q(dir.path)) && git commit -qam work")
        try "x\n".write(to: dir.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        #expect(TaskBank.changedPaths(dir) == ["notes.txt", "src/a.txt"])

        #expect(try Chain.lay(tasks[1], in: dir) == "Do two.")
        #expect(!fm.fileExists(atPath: dir.appending(path: "src/a.txt").path))
        #expect(!fm.fileExists(atPath: dir.appending(path: "notes.txt").path))
        #expect(fm.fileExists(atPath: dir.appending(path: "src/b.txt").path))
        #expect(fm.fileExists(atPath: dir.appending(path: ".kurtkode/settings.json").path))
        // Clean, measured from the new snapshot, and on the same history (fixture, work, fixture).
        #expect(TaskBank.changedPaths(dir).isEmpty)
        #expect(shell("git -C \(q(dir.path)) status --porcelain").output.isEmpty)
        #expect(shell("git -C \(q(dir.path)) rev-list --count HEAD").output.trimmingCharacters(in: .whitespacesAndNewlines) == "3")
        let exclude = try String(contentsOf: dir.appending(path: ".git/info/exclude"), encoding: .utf8)
        #expect(exclude.components(separatedBy: ".kurtkode/").count == 2, "the exclude line is written once")
    }
}
