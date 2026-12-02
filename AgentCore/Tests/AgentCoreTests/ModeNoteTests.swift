import Foundation
import Testing
@testable import AgentCore

/// CACHING_PLAN.md decision 6: in app and CLI sessions the mode's rules are a note in the conversation, so switching
/// modes between turns leaves the system prompt (the cached prefix) as it was.
struct ModeNoteTests {
    @Test func theSystemPromptIsTheSameInEveryModeAndTheNoteSaysTheMode() async throws {
        let ws = try makeProject()
        let frozen = FrozenSystemPrompt()
        func prompt(_ mode: PermissionMode, sandbox: SandboxPolicy? = nil) async -> String {
            await frozen.text(workspace: ws, tools: AllTools.all, mode: mode, sandbox: sandbox, userPrompt: "", addendum: "",
                              modeInNote: true)
        }
        let ask = await prompt(.ask)
        #expect(ask.contains("[kurtkode: permission mode] note") && !ask.contains("You are in plan mode"))
        var history: [ChatMessage] = [.user("hi")]
        let first = try #require(frozen.takeModeNote(history: history))
        #expect(first.hasPrefix("[kurtkode: permission mode: \(PermissionMode.ask.displayName)]"))
        #expect(first.contains("The user approves or denies edits and commands"))
        history.append(FrozenSystemPrompt.noteMessage(first))
        // The same mode next turn: no note again.
        _ = await prompt(.ask)
        #expect(frozen.takeModeNote(history: history) == nil)
        // Plan mode: the same prompt, a new note.
        #expect(await prompt(.plan) == ask)
        let plan = try #require(frozen.takeModeNote(history: history))
        #expect(plan.contains("You are in plan mode"))
        history.append(FrozenSystemPrompt.noteMessage(plan))
        // A sandbox, likewise.
        #expect(await prompt(.fullAuto, sandbox: SandboxPolicy()) == ask)
        #expect(frozen.takeModeNote(history: history)?.contains("Commands run in a sandbox") == true)
    }

    @Test func withoutTheNoteTheRulesStayInThePrompt() async throws {
        // Subagents and the eval build their prompts this way: unchanged.
        let ws = try makeProject()
        let frozen = FrozenSystemPrompt()
        let plan = await frozen.text(workspace: ws, tools: AllTools.all, mode: .plan, sandbox: nil, userPrompt: "", addendum: "")
        #expect(plan.contains("You are in plan mode") && !plan.contains("[kurtkode: permission mode] note"))
        #expect(frozen.takeModeNote(history: []) == nil)
    }
}
