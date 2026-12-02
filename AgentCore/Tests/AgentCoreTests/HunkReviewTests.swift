import Foundation
import Testing
@testable import AgentCore

// USABILITY_PLAN.md U10: reverting one part (hunk) of a change, on the first, last and adjacent parts, CRLF files and
// files without a final newline; the parts of a scope numbered for the CLI.

private func temp(_ name: String) throws -> URL {
    let d = FileManager.default.temporaryDirectory.appending(path: "kk-hunk-\(name)-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

@discardableResult
private func sh(_ command: String, in dir: URL) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.currentDirectoryURL = dir
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"; env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

private func write(_ text: String, _ rel: String, in dir: URL) throws {
    let url = dir.appending(path: rel)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func read(_ rel: String, in dir: URL) -> String? {
    (try? Data(contentsOf: dir.appending(path: rel))).map { String(decoding: $0, as: UTF8.self) }
}

/// Lines "line 1" … "line N", joined with `eol`, with or without a final one.
private func lines(_ n: Int, eol: String = "\n", final: Bool = true, changing: [Int: String] = [:]) -> String {
    (1...n).map { changing[$0] ?? "line \($0)" }.joined(separator: eol) + (final ? eol : "")
}

/// A project with `text` committed as f.txt, a snapshot before `edited` replaces it, and the change's parts.
private func changed(_ text: String, to edited: String) async throws
    -> (project: URL, snaps: ProjectSnapshots, session: UUID, from: String, change: ProjectSnapshots.Change, parts: [[Substring]]) {
    let p = try temp("proj")
    try write(text, "f.txt", in: p)
    try sh("git init -q && git add -A && git commit -qm init", in: p)
    let snaps = ProjectSnapshots(project: p, root: try temp("snaps"))
    let session = UUID()
    let start = try await snaps.take(session: session, turn: nil, run: nil, phase: .start)
    try write(edited, "f.txt", in: p)
    let change = try #require(try await snaps.changes(session: session, from: start.commit, to: nil).first)
    let parts = UnifiedDiff.split(try await snaps.patch(session: session, from: start.commit, to: nil, change: change)).hunks
    return (p, snaps, session, start.commit, change, parts)
}

@Suite struct HunkReviewTests {
    @Test func revertsTheFirstMiddleOrLastPartAlone() async throws {
        let before = lines(30)
        let after = lines(30, changing: [2: "TWO", 15: "FIFTEEN", 29: "TWENTY-NINE"])
        for k in 0..<3 {
            let t = try await changed(before, to: after)
            #expect(t.parts.count == 3)
            try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[k])
            let expected = lines(30, changing: [2: "TWO", 15: "FIFTEEN", 29: "TWENTY-NINE"].filter { $0.key != [2, 15, 29][k] })
            #expect(read("f.txt", in: t.project) == expected, "reverting part \(k + 1)")
        }
    }

    @Test func adjacentPartsStaySeparate() async throws {
        // Seven unchanged lines between: two hunks whose context lines nearly meet.
        let t = try await changed(lines(30), to: lines(30, changing: [10: "TEN", 18: "EIGHTEEN"]))
        #expect(t.parts.count == 2)
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[1])
        #expect(read("f.txt", in: t.project) == lines(30, changing: [10: "TEN"]))
        // The other one is still there to revert, found again by its content.
        let rest = UnifiedDiff.split(try await t.snaps.patch(session: t.session, from: t.from, to: nil, change: t.change)).hunks
        #expect(rest.count == 1)
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[0])
        #expect(read("f.txt", in: t.project) == lines(30))
    }

    @Test func keepsCRLFLineEndings() async throws {
        let t = try await changed(lines(30, eol: "\r\n"), to: lines(30, eol: "\r\n", changing: [3: "THREE", 25: "TWENTY-FIVE"]))
        #expect(t.parts.count == 2)
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[0])
        #expect(read("f.txt", in: t.project) == lines(30, eol: "\r\n", changing: [25: "TWENTY-FIVE"]))
    }

    @Test func aFileWithoutAFinalNewline() async throws {
        let t = try await changed(lines(30, final: false), to: lines(30, final: false, changing: [2: "TWO", 30: "THIRTY"]))
        #expect(t.parts.count == 2)
        #expect(t.parts[1].contains { $0.hasPrefix("\\ No newline") })
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[1])
        #expect(read("f.txt", in: t.project) == lines(30, final: false, changing: [2: "TWO"]))
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[0])
        #expect(read("f.txt", in: t.project) == lines(30, final: false))
    }

    @Test func aPartTheUserChangedSinceIsRefusedAndOthersStillRevert() async throws {
        let t = try await changed(lines(30), to: lines(30, changing: [2: "TWO", 25: "TWENTY-FIVE"]))
        try write(lines(30, changing: [2: "TWO, edited by hand", 25: "TWENTY-FIVE"]), "f.txt", in: t.project)
        await #expect(throws: (any Error).self) {
            try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[0])
        }
        #expect(read("f.txt", in: t.project) == lines(30, changing: [2: "TWO, edited by hand", 25: "TWENTY-FIVE"]))
        try await t.snaps.revertHunk(session: t.session, from: t.from, change: t.change, hunk: t.parts[1])
        #expect(read("f.txt", in: t.project) == lines(30, changing: [2: "TWO, edited by hand"]))
    }

    @Test func aCRLFFileDoesntHideTheNextFilesHeader() {
        // Before the fix a "diff --git" line after a CRLF line was part of that line, so a withheld file went through.
        let patch = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-one\r\n+ONE\r\n"
            + "diff --git a/.env b/.env\n--- a/.env\n+++ b/.env\n@@ -1 +1 @@\n-K=1\n+K=2\n"
        let (kept, dropped) = UnifiedDiff.withholding(patch, patterns: [".env"])
        #expect(dropped == [".env"])
        #expect(!kept.contains("K=2") && kept.contains("+ONE"))
        #expect(UnifiedDiff.lines("a\r\nb\nc").map(String.init) == ["a\r", "b", "c"])
    }

    @Test func aScopesPartsAreNumberedFileByFile() async throws {
        let p = try temp("proj")
        try write(lines(30), "a.txt", in: p)
        try write(lines(10), "b.txt", in: p)
        try sh("git init -q && git add -A && git commit -qm init", in: p)
        let snaps = ProjectSnapshots(project: p, root: try temp("snaps"))
        let session = UUID()
        _ = try await snaps.take(session: session, turn: nil, run: nil, phase: .start)
        try write(lines(30, changing: [2: "TWO", 25: "TWENTY-FIVE"]), "a.txt", in: p)
        try write(lines(10, changing: [5: "FIVE"]), "b.txt", in: p)
        try write("new\n", "c.txt", in: p)
        _ = try await snaps.take(session: session, turn: nil, run: nil, phase: .end)
        let parts = try #require(try await snaps.parts(session: session, scope: .lastRun))
        #expect(parts.parts.map(\.change.path) == ["a.txt", "a.txt", "b.txt"])        // a new file has no parts to pick
        #expect(parts.parts.allSatisfy { $0.revertable })
        // A file changed again after the run: listed, not revertable by part.
        try write(lines(10, changing: [5: "FIVE", 9: "NINE"]), "b.txt", in: p)
        let again = try #require(try await snaps.parts(session: session, scope: .lastRun))
        #expect(again.parts.map(\.revertable) == [true, true, false])
        try await snaps.revertHunk(session: session, from: again.from, change: again.parts[1].change, hunk: again.parts[1].hunk)
        #expect(read("a.txt", in: p) == lines(30, changing: [2: "TWO"]))
    }
}

// U11: review on git bases and commits, without touching the tree.
@Suite struct GitReviewTests {
    @Test func parsesWhatToReview() {
        #expect(ReviewTarget.parse([]) == .snapshots(.lastRun))
        #expect(ReviewTarget.parse(["session"]) == .snapshots(.session))
        #expect(ReviewTarget.parse(["uncommitted"]) == .git(.uncommitted))
        #expect(ReviewTarget.parse(["un"]) == .git(.uncommitted))
        #expect(ReviewTarget.parse(["branch"]) == .git(.branch("")))
        #expect(ReviewTarget.parse(["branch", "release/2"]) == .git(.branch("release/2")))
        #expect(ReviewTarget.parse(["commit", "a1B2c3"]) == .commit("a1B2c3"))         // a ref keeps its case
        #expect(ReviewTarget.parse(["commit"]) == .commit("HEAD"))
        #expect(ReviewTarget.parse(["b"]) == .snapshots(.lastRun))                      // one letter is too little to tell
    }

    /// A repository with two commits on main, a branch with one more, and uncommitted work on top.
    private func repo() throws -> URL {
        let p = try temp("git")
        try write(lines(10), "f.txt", in: p)
        try sh("git init -q -b main && git add -A && git commit -qm 'first'", in: p)
        try write(lines(10, changing: [3: "THREE"]), "f.txt", in: p)
        try sh("git commit -qam 'Capitalize three' -m 'Because the spec says so.'", in: p)
        try sh("git checkout -qb feature", in: p)
        try write(lines(10, changing: [3: "THREE", 7: "SEVEN"]), "f.txt", in: p)
        try sh("git commit -qam 'Capitalize seven'", in: p)
        try write(lines(10, changing: [3: "THREE", 7: "SEVEN", 9: "NINE"]), "f.txt", in: p)
        try write("new\n", "n.txt", in: p)
        return p
    }

    private func session(_ p: URL) -> Session {
        var s = Session(header: SessionHeader(endpointID: UUID(), model: "m", workspace: p.path), messages: [.user("Tidy f.txt")], model: "m")
        s.runs = [AgentRunRecord.test(agent: "main")]
        return s
    }

    @Test func reviewsWhatIsNotCommitted() async throws {
        let p = try repo()
        let before = try sh("git status --porcelain && git stash list && git rev-parse HEAD", in: p)
        let input = try await ReviewInput.gather(.git(.uncommitted), session: session(p), snapshots: nil, root: p)
        #expect(input.diff.contains("+NINE") && !input.diff.contains("+SEVEN"))
        #expect(input.diff.contains("n.txt"))                                           // a new file counts
        #expect(input.request.contains("Tidy f.txt") && input.request.contains("the uncommitted changes"))
        #expect(input.run == nil)                                                       // not one run's: no judgment
        #expect(try sh("git status --porcelain && git stash list && git rev-parse HEAD", in: p) == before)   // the tree as it was
    }

    @Test func reviewsABranchsWork() async throws {
        let p = try repo()
        let input = try await ReviewInput.gather(.git(.branch("main")), session: session(p), snapshots: nil, root: p)
        #expect(input.diff.contains("+SEVEN") && input.diff.contains("+NINE") && !input.diff.contains("+THREE"))
        let byDefault = try await ReviewInput.gather(.git(.branch("")), session: session(p), snapshots: nil, root: p)
        #expect(byDefault.diff == input.diff)                                           // the default branch, found
    }

    @Test func reviewsOneCommitWithItsMessage() async throws {
        let p = try repo()
        let input = try await ReviewInput.gather(.commit("main"), session: session(p), snapshots: nil, root: p)
        #expect(input.request.contains("Capitalize three") && input.request.contains("Because the spec says so."))
        #expect(input.diff.contains("-line 3") && input.diff.contains("+THREE") && !input.diff.contains("SEVEN"))
        let first = try await ReviewInput.gather(.commit("main~1"), session: session(p), snapshots: nil, root: p)
        #expect(first.diff.contains("+line 1"))                                          // a root commit has a diff too
        await #expect(throws: (any Error).self) {
            _ = try await ReviewInput.gather(.commit("nosuch"), session: session(p), snapshots: nil, root: p)
        }
        await #expect(throws: (any Error).self) {                                        // an option isn't a ref
            _ = try await ReviewInput.gather(.commit("--output=/tmp/x"), session: session(p), snapshots: nil, root: p)
        }
    }

    @Test func notARepository() async throws {
        let p = try temp("plain")
        await #expect(throws: (any Error).self) {
            _ = try await ReviewInput.gather(.git(.uncommitted), session: session(p), snapshots: nil, root: p)
        }
    }
}
