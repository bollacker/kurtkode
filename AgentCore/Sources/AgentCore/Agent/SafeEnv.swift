import Foundation

/// Variable assignments in front of a command (`SDL_VIDEODRIVER=dummy python3 -m pytest`, `export PATH="$HOME/.local/bin:$PATH"
/// && uv run pytest`) that don't change what the command is: the read-only check and "always allow" rules look past
/// them to the command itself. Models write them all the time, and they hid the command from every rule.
///
/// An assignment is looked past only when it can't change which program runs, what code it loads, or which config it
/// reads. So the value is plain (letters, digits and `_.,:=+@%-`: no `/`, space, quote or `$`), and the name isn't one
/// that names a program (`PAGER`, `EDITOR`, `CC`, `GIT_SSH_COMMAND`), a path to load code or config from (`PYTHONPATH`,
/// `HOME`, `XDG_CONFIG_HOME`, `DYLD_INSERT_LIBRARIES`), or options for an interpreter or build tool (`NODE_OPTIONS`,
/// `RUSTFLAGS`, `GOFLAGS`). `PATH` is the exception that's common: it may add the usual folders where the user's own
/// tools are installed (`~/.local/bin`, Homebrew's, cargo's), never the project or a temp folder, where commands can
/// write. Anything else keeps the command as it was: asked about, and offered as that whole command line.
public enum SafeEnv {
    /// Names that pick a program, a code or config location, or a tool's options.
    static let unsafeNames: Set<String> = [
        "HOME", "SHELL", "ENV", "BASH_ENV", "ZDOTDIR", "IFS", "PS4", "PROMPT_COMMAND", "SHELLOPTS", "BASHOPTS", "CDPATH",
        "PAGER", "MANPAGER", "EDITOR", "VISUAL", "BROWSER", "TMPDIR", "TERMINFO",
        "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONUSERBASE", "PYTHONEXECUTABLE", "PYTHONPYCACHEPREFIX",
        "NODE_OPTIONS", "NODE_PATH", "RUBYOPT", "RUBYLIB", "PERL5OPT", "PERL5LIB", "PERLLIB", "CLASSPATH",
        "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "GEM_HOME", "GEM_PATH", "BUNDLE_GEMFILE",
        "CC", "CXX", "CPP", "LD", "AR", "AS", "NM", "RANLIB", "MAKE", "MAKEFLAGS", "MFLAGS", "GOFLAGS", "RUSTFLAGS",
        "RUSTC", "RUSTC_WRAPPER", "RUSTDOCFLAGS", "CFLAGS", "CXXFLAGS", "LDFLAGS", "CPPFLAGS", "SSH_ASKPASS", "SUDO_ASKPASS",
        "SSH_AUTH_SOCK", "KUBECONFIG", "DOCKER_HOST",
    ]
    /// Name prefixes for the same, by family.
    static let unsafePrefixes = ["DYLD_", "LD_", "GIT_", "XDG_", "LESS", "BASH_FUNC", "PIP_", "UV_", "POETRY_", "NPM_CONFIG_",
                                 "YARN_", "PNPM_", "CARGO_", "CGO_", "GO", "SWIFT", "XCODE", "DEVELOPER_DIR", "SDKROOT", "PYTEST_ADDOPTS",
                                 "PYTEST_PLUGINS", "COMPOSER", "MAVEN_", "GRADLE_"]

    /// Where `PATH` may add folders: the user's own tool folders and the system's, never the project or temp folders.
    static func pathFolders(home: String) -> Set<String> {
        let mine = [".local/bin", "bin", ".cargo/bin", "go/bin", ".bun/bin", ".deno/bin", ".npm-global/bin", ".pyenv/shims",
                    ".rbenv/shims", ".nodenv/shims", ".volta/bin", ".swiftly/bin"].map { home + "/" + $0 }
        return Set(mine + ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin", "/usr/bin", "/bin",
                           "/usr/sbin", "/sbin", "/Library/Apple/usr/bin"])
    }

    static let plainValue = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.,:=+@%-")

    /// Whether one `NAME=value` word (as `ShellSplit` leaves it: quotes removed, a substitution as `$(…)`) can be looked past.
    public static func isSafe(_ assignment: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        guard ShellSplit.isAssignment(assignment), let eq = assignment.firstIndex(of: "=") else { return false }
        let name = String(assignment[..<eq]), value = String(assignment[assignment.index(after: eq)...])
        if name == "PATH" { return safePath(value, home: home) }
        let upper = name.uppercased()
        guard !unsafeNames.contains(upper), !unsafePrefixes.contains(where: { upper.hasPrefix($0) }) else { return false }
        guard value.unicodeScalars.allSatisfy(plainValue.contains), value != ".", !value.contains("..") else { return false }
        return true
    }

    /// `PATH` made of `$PATH` and the usual tool folders (`$HOME/…`, `${HOME}/…` and `~/…` for the home folder).
    static func safePath(_ value: String, home: String) -> Bool {
        let allowed = pathFolders(home: home)
        let entries = value.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard entries.contains(where: { $0 == "$PATH" || $0 == "${PATH}" }) else { return false }   // it adds, never replaces
        return entries.allSatisfy { e in
            if e == "$PATH" || e == "${PATH}" { return true }
            var p = e
            for h in ["$HOME/", "${HOME}/", "~/"] where p.hasPrefix(h) { p = home + "/" + p.dropFirst(h.count) }
            while p.count > 1, p.hasSuffix("/") { p.removeLast() }
            return !p.contains("$") && !p.contains("..") && allowed.contains(p)
        }
    }

    /// The command after its leading assignments, when they are all safe; nil when one isn't. A command with none
    /// comes back as it is.
    public static func strip(_ words: [String]) -> [String]? {
        var i = 0
        while i < words.count, ShellSplit.isAssignment(words[i]) {
            guard isSafe(words[i]) else { return nil }
            i += 1
        }
        return Array(words[i...])
    }

    /// `export A=1 B=2` with only safe assignments: it changes nothing a later rule looks at.
    public static func isSafeExport(_ words: [String]) -> Bool {
        guard words.first == "export", words.count > 1 else { return false }
        return words.dropFirst().allSatisfy { isSafe($0) }
    }
}
