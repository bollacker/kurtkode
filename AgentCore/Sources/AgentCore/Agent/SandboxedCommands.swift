import Foundation

/// Which commands the "run commands in the sandbox without asking" setting (`AgentConfig.sandboxedWithoutAsking`) runs
/// unasked. The sandbox keeps a command's writes to the project and temp folders and, by default, off the network, but
/// macOS services stay reachable from inside it: `open`, `osascript` and `launchctl` can start things outside it, and
/// `kill` can stop the user's own programs. Those, `sudo`, and a command kurtkode can't read are still asked about.
/// (Code a command runs, a Python script say, can reach the same services: the setting trusts commands as Full Auto
/// does, which is why it's off by default.)
public enum SandboxedCommands {
    static let outside: Set<String> = [
        "open", "osascript", "launchctl", "kill", "pkill", "killall", "sudo", "doas", "su", "security", "defaults",
        "tccutil", "shortcuts", "automator", "networksetup", "scutil", "systemsetup", "pmset", "diskutil", "csrutil",
        "spctl", "nvram", "softwareupdate", "installer", "hdiutil", "mount", "umount", "crontab", "at", "screencapture",
        "pbcopy", "pbpaste", "lsappinfo", "xattr", "chflags", "dscl", "sysadminctl", "profiles", "kextload", "kmutil",
    ]

    public static func allowed(_ line: String) -> Bool {
        let commands = ShellSplit.commands(line)
        guard !commands.isEmpty else { return false }
        return commands.allSatisfy { words in
            guard ShellSplit.opaqueReason(words) == nil, ShellSplit.unreadableWrapper(words) == nil else { return false }
            let plain = ShellSplit.unwrap(words)
            // `sudo` and `doas` are wrappers to `unwrap`, which drops them: look at what it dropped too.
            let dropped = words.prefix(max(0, words.count - plain.count)).map(ShellSplit.basename)
            if dropped.contains(where: { outside.contains($0) }) { return false }
            guard let first = plain.first else { return true }
            return !outside.contains(ShellSplit.basename(first))
        }
    }
}
