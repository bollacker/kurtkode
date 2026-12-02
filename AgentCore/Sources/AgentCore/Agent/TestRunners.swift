import Foundation

/// Command lines that run a project's tests (`pytest`, `swift test`, `npm test`, `cd pkg && python3 -m pytest -q 2>&1 |
/// tail -20`, or the project's own `testCommand`): in Ask and Accept Edits they run without asking, in the sandbox Full
/// Auto would use (`AgentConfig.testsWithoutAsking`). They run the project's code, as any test does; the sandbox keeps
/// their writes to the project and temp folders. The rest of the line may only be `cd`, filters, commands that only
/// read, and safe exports, with no output to files.
public enum TestRunners {
    /// Whether `line` runs tests: one test command, and nothing else that does anything. `configured` is the
    /// project's `testCommand` (`TestSuite`), matched by its leading words.
    /// Commands that act on the Mac outside the sandbox (`SandboxedCommands`) never count, a configured one included
    /// (it may come from the repository's own settings).
    public static func isTestLine(_ line: String, configured: String? = nil) -> Bool {
        guard SandboxedCommands.allowed(line) else { return false }
        let commands = ShellSplit.commands(line)
        var found = false
        for words in commands {
            if ShellSplit.opaqueReason(words) != nil || PermissionPolicy.writesFile(words) { return false }
            let words = words.filter { !PermissionPolicy.isRedirection($0) }
            if SafeEnv.isSafeExport(words) { continue }
            guard let plain = SafeEnv.strip(words) else { return false }
            if isTestCommand(plain, configured: configured) { found = true; continue }
            // Beside it: `cd`, filters, and commands that only read (`which python3 && python3 -m pytest`).
            guard PermissionPolicy.passThrough(plain) || PermissionPolicy.readOnlyCommand(plain) else { return false }
        }
        return found
    }

    /// One command that runs tests.
    static func isTestCommand(_ words: [String], configured: String? = nil) -> Bool {
        if let configured {
            let want = configured.split(whereSeparator: \.isWhitespace).map(String.init)
            if !want.isEmpty, words.count >= want.count, Array(words.prefix(want.count)) == want { return true }
        }
        guard let first = words.first, !first.contains("/") else { return false }      // a project's own ./pytest isn't one
        let rest = Array(words.dropFirst())
        func second(_ allowed: Set<String>) -> Bool { rest.first.map(allowed.contains) ?? false }
        switch first {
        case "pytest", "py.test", "jest", "vitest", "rspec", "ctest", "phpunit", "tox", "nox": return true
        case "python", "python3": return rest.count >= 2 && rest[0] == "-m" && ["pytest", "unittest"].contains(rest[1])
        case "uv", "poetry", "pipenv", "pdm", "hatch":
            // `uv run pytest`, `poetry run python -m pytest`; uv's own options before `run` aren't read.
            guard rest.first == "run" else { return first == "hatch" && second(["test"]) }
            return isTestCommand(Array(rest.dropFirst()))
        case "bundle": return rest.first == "exec" && isTestCommand(Array(rest.dropFirst()))
        case "npx", "bunx": return isTestCommand(rest.filter { !$0.hasPrefix("-") })
        case "swift", "cargo", "go", "deno", "bun", "mix", "dotnet", "gradle", "mvn", "zig": return second(["test"])
        case "npm", "yarn", "pnpm":
            return second(["test", "t"]) || (rest.count >= 2 && rest[0] == "run" && ["test", "tests"].contains(rest[1]))
        case "make": return second(["test", "tests", "check"])
        case "xcodebuild": return rest.contains("test") && !rest.contains("-exportArchive")
        default: return false
        }
    }
}
