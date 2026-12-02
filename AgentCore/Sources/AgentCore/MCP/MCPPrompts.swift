import Foundation

/// MCP prompts as slash commands (U7): `/mcp__server__prompt` (Claude Code's form), its arguments given in order.
public enum MCPPrompts {
    /// Lowercase, as `SlashCommands.parse` reads a typed name.
    public static func commandName(server: String, prompt: String) -> String {
        "mcp__\(MCPTool.cleanName(server))__\(MCPTool.cleanName(prompt))".lowercased()
    }

    public static func command(server: String, _ p: MCPClient.PromptInfo) -> SlashCommand {
        let hint = p.arguments.map { $0.required ? "<\($0.name)>" : "[\($0.name)]" }.joined(separator: " ")
        return SlashCommand(name: commandName(server: server, prompt: p.name),
                            description: "[\(server) MCP prompt] " + (p.description.isEmpty ? p.name : p.description),
                            argumentHint: hint, kind: .mcpPrompt(server: server, prompt: p.name, arguments: p.arguments))
    }

    /// The prompt's arguments from what was typed after the command, in order: each takes a word (or a quoted
    /// phrase), and the last takes the rest of the line. A required one left out is an error that shows the form.
    public static func values(_ arguments: [MCPClient.PromptInfo.Argument], typed: String, command: String) throws -> [String: String] {
        var rest = Substring(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        var out: [String: String] = [:]
        for (i, a) in arguments.enumerated() {
            rest = rest.drop { $0.isWhitespace }
            guard !rest.isEmpty else { break }
            if i == arguments.count - 1 {
                out[a.name] = unquoted(String(rest))
                rest = ""
            } else if let q = rest.first, q == "\"" || q == "'", let end = rest.dropFirst().firstIndex(of: q) {
                out[a.name] = String(rest[rest.index(after: rest.startIndex)..<end])
                rest = rest[rest.index(after: end)...]
            } else {
                let word = rest.prefix { !$0.isWhitespace }
                out[a.name] = String(word)
                rest = rest.dropFirst(word.count)
            }
        }
        let missing = arguments.filter { $0.required && (out[$0.name] ?? "").isEmpty }
        guard missing.isEmpty else {
            let form = "/\(command) " + arguments.map { $0.required ? "<\($0.name)>" : "[\($0.name)]" }.joined(separator: " ")
            let about = missing.map { $0.name + ($0.description.isEmpty ? "" : " (\($0.description))") }.joined(separator: ", ")
            throw ToolFailure("/\(command) needs " + about + ". Use: " + form
                + (arguments.count > 1 ? " (quote a value with spaces, except the last)." : "."))
        }
        return out
    }

    static func unquoted(_ s: String) -> String {
        guard s.count >= 2, let q = s.first, q == "\"" || q == "'", s.last == q, !s.dropFirst().dropLast().contains(q) else { return s }
        return String(s.dropFirst().dropLast())
    }
}
