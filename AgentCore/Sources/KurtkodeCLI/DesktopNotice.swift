import Foundation

/// A macOS notification from the command line (U16: a goal, loop or scheduled run ended with nobody watching), posted
/// through `osascript` since a bare executable can't use the notification center. KURTKODE_NO_NOTIFY=1 turns it off
/// (tests).
public enum DesktopNotice {
    /// The AppleScript that posts it, with the text quoted for AppleScript.
    static func script(title: String, body: String) -> String {
        func quoted(_ s: String) -> String {
            "\"" + String(s.prefix(400)).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: " ") + "\""
        }
        return "display notification \(quoted(body)) with title \(quoted(title))"
    }

    /// Posts it and returns at once; nothing happens when it can't be shown.
    public static func post(title: String, body: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["KURTKODE_NO_NOTIFY"] != "1" else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script(title: title, body: body)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
