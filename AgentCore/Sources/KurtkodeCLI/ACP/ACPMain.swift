import AgentCore
import Darwin
import Foundation

/// `kurtkode acp [options]`: the ACP agent on stdio (U17). The options are the CLI's and apply to every session.
public enum ACPMain {
    public static let usage = """
        kurtkode acp [-m endpoint:model] [--mode ask|edits|plan|auto] [other options]

        Runs kurtkode as an Agent Client Protocol agent on stdin and stdout, for an editor such as Zed. In Zed's
        settings.json:
          "agent_servers": { "kurtkode": { "type": "custom", "command": "/usr/local/bin/kurtkode",
                                            "args": ["acp", "-m", "lmstudio:qwen/qwen3-coder-30b"], "env": {} } }
        KURTKODE_ACP_LOG=FILE records every message (credentials blanked).
        """

    public static func run(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) async -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            print(usage)
            return 0
        }
        let options: CLIOptions
        do { options = try CLIOptions.parse(arguments) }
        catch {
            FileHandle.standardError.write(Data("kurtkode acp: \(error)\n".utf8))
            return 2
        }
        // ACP owns stdout and stdin. Anything else that prints goes to stderr, and commands the agent runs read
        // /dev/null instead of the client's messages.
        let out = dup(STDOUT_FILENO), input = dup(STDIN_FILENO)
        guard out >= 0, input >= 0 else { return 1 }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let null = open("/dev/null", O_RDONLY)
        if null >= 0 { dup2(null, STDIN_FILENO); close(null) }

        let log = environment["KURTKODE_ACP_LOG"].flatMap { ACPLog(path: $0) }
        let wire = ACPWire(log: log) { line in writeAll(out, line + "\n") }
        let settings = AppSettings()
        let server = ACPServer(settings: settings, options: options, wire: wire)
        atexit {
            RunningCommands.stopAll()
            StdioTransport.terminateAll()
        }
        for await message in lines(from: input, wire: wire, log: log) {
            await server.handle(message)
        }
        wire.close()
        await server.shutdown()
        return 0
    }

    /// Messages from the client, a line each; responses to our own requests go straight to the wire, so they arrive
    /// while a request is being handled.
    static func lines(from fd: Int32, wire: ACPWire, log: ACPLog?) -> AsyncStream<JSONValue> {
        AsyncStream { continuation in
            OwnThread.run("kurtkode.acp.read") {
                var buffer = Data()
                let chunk = 65_536
                var bytes = [UInt8](repeating: 0, count: chunk)
                func take(_ line: Data) {
                    guard let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
                    guard let message = ACPJSON.parse(text) else {
                        log?.record(.in, .string(text))
                        wire.fail(.null, code: -32700, "That isn't JSON.")
                        return
                    }
                    log?.record(.in, message)
                    if message["method"] == nil, wire.deliver(message) { return }
                    continuation.yield(message)
                }
                while true {
                    let n = read(fd, &bytes, chunk)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { break }
                    buffer.append(contentsOf: bytes[0..<n])
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        take(buffer[buffer.startIndex..<nl])
                        buffer.removeSubrange(buffer.startIndex...nl)
                    }
                }
                if !buffer.isEmpty { take(buffer) }
                continuation.finish()
            }
        }
    }

    static func writeAll(_ fd: Int32, _ s: String) {
        let data = Array(s.utf8)
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
            if n < 0 {
                if errno == EINTR { continue }
                return   // the client went away; reading stdin will end too
            }
            offset += n
        }
    }
}
