import Foundation

/// The cheap model of a warm pair (I8_ROUTING_PLAN.md): it takes some of the main run's steps on the same conversation.
/// Each model keeps its own prompt cache, and one that comes back reads it up to where it last stopped (the I8 probe), so
/// a step on the worker costs its cache-read price, not a rewrite. Its reasoning setting stays fixed for the session: a
/// change resets that model's message cache.
public struct WorkerModel: Sendable {
    public var client: ChatClient
    public var model: String
    public var historyShape: HistoryShape
    public var reasoningEffort: String?
    public var endpointID: UUID?
    public var sendImages: Bool

    public init(client: ChatClient, model: String, historyShape: HistoryShape = HistoryShape(), reasoningEffort: String? = nil,
                endpointID: UUID? = nil, sendImages: Bool = false) {
        self.client = client
        self.model = model
        self.historyShape = historyShape
        self.reasoningEffort = reasoningEffort
        self.endpointID = endpointID
        self.sendImages = sendImages
    }

    var asAlternate: FallbackModel {
        FallbackModel(client: client, model: model, historyShape: historyShape, endpointID: endpointID, sendImages: sendImages)
    }
}

/// Which steps of a main run go to the worker (I8_ROUTING_PLAN.md, "Policies to compare").
public enum StepRouting: String, Sendable, Codable, CaseIterable {
    /// The main model only.
    case off
    /// Every other step (mini-swe-agent's "roulette"); a reference, not a candidate.
    case alternate
    /// The main model takes a turn's first step and any step after trouble; the worker takes a step whose tool calls
    /// all succeeded (R2).
    case followThrough = "follow-through"
    /// Follow-through, but the main model ends the turn: a worker reply that would end it is set aside (unsent) and the
    /// main model takes that step instead, to check the work and finish or go on (R2v).
    case checked
    /// The main model calls `hand_off` when the next steps are mechanical; the worker goes on until it ends the turn,
    /// calls `hand_back`, or runs into trouble (R3).
    case handOff = "hand-off"
}

/// What came after the last reply, as far as routing cares.
public enum StepOutcome: Equatable, Sendable {
    /// The run's first step, or the user wrote.
    case start
    /// Every tool call succeeded.
    case ok
    /// A tool failed, a command exited non-zero, or the loop nudged the model.
    case trouble(String)

    /// The outcome of the messages after the last reply.
    static func of(_ messages: [ChatMessage]) -> StepOutcome {
        let after = messages.reversed().prefix { $0.role != .assistant }
        guard after.count < messages.count else { return .start }
        if after.contains(where: { $0.role == .user && $0.contextNote != true }) { return .start }
        var trouble: [String] = []
        for m in after.reversed() {
            if m.role == .user, m.contextNote == true { trouble.append("the loop nudged the model") }
            guard m.role == .tool, let r = m.toolResult else { continue }
            if r.denied == true { trouble.append("\(r.toolName) was denied") }
            else if let code = r.exitCode, code != 0 { trouble.append("\(r.toolName) exited \(code)") }
            else if r.isError { trouble.append("\(r.toolName) failed") }
        }
        return trouble.isEmpty ? .ok : .trouble(trouble.joined(separator: ", "))
    }
}

/// Chooses the model for each step of a run, by a policy. One per run: a new run (the user's next message) starts on
/// the main model.
public struct StepRouter: Sendable {
    public enum Choice: Equatable, Sendable {
        case main
        /// To the worker, with why.
        case worker(String)
    }

    public var policy: StepRouting
    /// Worker steps in a row before the main model takes one, so it sees the work every so often.
    public var maxWorkerStreak = 12
    private(set) var handedOff = false
    private(set) var streak = 0
    private var steps = 0
    private var lastOnWorker = false
    /// The worker's last reply would have ended the turn (`checked`): the next step is the main model's.
    private var workerFinished = false

    public init(policy: StepRouting) { self.policy = policy }

    /// The worker may not end the turn: its reply with no tool calls goes back to the main model (`checked`).
    public var mainEndsTurn: Bool { policy == .checked }

    /// The worker's reply would have ended the turn and was set aside: the next step goes to the main model.
    public mutating func workerWouldFinish() { workerFinished = true }

    /// The model for the next step, and the note for the reply when the run comes back to the main model.
    public mutating func choose(after outcome: StepOutcome) -> (Choice, note: String?) {
        defer { steps += 1 }
        if outcome == .start { handedOff = false }
        var choice = Choice.main
        switch policy {
        case .off:
            break
        case .alternate:
            if steps % 2 == 1 { choice = .worker("every other step") }
        case .followThrough, .checked:
            if outcome == .ok, !workerFinished, streak < maxWorkerStreak { choice = .worker("the last step's calls all succeeded") }
        case .handOff:
            if handedOff, case .trouble = outcome { handedOff = false }
            if handedOff, streak >= maxWorkerStreak { handedOff = false }
            if handedOff { choice = .worker("handed off") }
        }
        var note: String?
        if choice == .main, lastOnWorker, workerFinished {
            note = "Back on the main model: the worker's reply would have ended the turn."
        } else if choice == .main, lastOnWorker {
            switch outcome {
            case .trouble(let why): note = "Back on the main model: \(why)."
            case .ok where streak >= maxWorkerStreak: note = "Back on the main model after \(streak) worker steps in a row."
            default: break
            }
        }
        workerFinished = false
        if case .worker = choice { streak += 1; lastOnWorker = true } else { streak = 0; lastOnWorker = false }
        return (choice, note)
    }

    /// A `hand_off` or `hand_back` call's result, which also sets the hand-off; nil for any other tool.
    public mutating func handle(_ call: String, onWorker: Bool, worker: String) -> ToolOutput? {
        switch call {
        case HandOffTool.toolName:
            if onWorker { return .error("you are the worker model: carry on with the instructions, or call hand_back") }
            handedOff = true
            return ToolOutput(text: "Handed off: \(worker) takes the next steps, with the whole conversation and your "
                + "instructions. It hands back when they're done or something goes wrong.")
        case HandBackTool.toolName:
            if !onWorker { return .error("nothing is handed off: hand_back is for the worker model") }
            handedOff = false
            return ToolOutput(text: "Handed back to the main model.")
        default:
            return nil
        }
    }
}

/// The main model gives the next, mechanical steps to the cheaper worker model (`StepRouting.handOff`). Offered to both
/// models from the run's start, as is `hand_back`: a tool list that changed at the first hand-off would rewrite the
/// cached prompt.
public struct HandOffTool: Tool {
    public static let toolName = "hand_off"
    public init() {}
    public let name = Self.toolName
    public let description = """
        Hand the next steps to a cheaper model that sees this whole conversation. Use it when what's left is mechanical: \
        applying edits you have settled on, running the tests and fixing simple failures, reading what you've named. \
        It hands back when it's done or stuck. Say exactly what to do and what done looks like. Not for decisions \
        or design.
        """
    public let parameters: JSONValue = [
        "type": "object",
        "properties": ["instructions": ["type": "string", "description": "What to do, step by step, and what done looks like."]],
        "required": ["instructions"],
    ]
    public let risk = ToolRisk.read
    public func summary(_ args: ToolArguments) -> String { "Hand off: " + String((args.string("instructions") ?? "").prefix(80)) }
    public func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        // The loop answers it (`StepRouter.handle`); this runs only where there is no worker.
        .error("there is no worker model in this run: do the steps yourself")
    }
}

/// The worker model gives the work back to the main model (`StepRouting.handOff`).
public struct HandBackTool: Tool {
    public static let toolName = "hand_back"
    public init() {}
    public let name = Self.toolName
    public let description = """
        For the worker model only: give the work back to the main model, when the handed-off steps are done or \
        something needs a decision (a test fails for a reason you can't see, the instructions don't fit the code).
        """
    public let parameters: JSONValue = [
        "type": "object",
        "properties": ["reason": ["type": "string", "description": "What was done, and why you're handing back."]],
        "required": ["reason"],
    ]
    public let risk = ToolRisk.read
    public func summary(_ args: ToolArguments) -> String { "Hand back: " + String((args.string("reason") ?? "").prefix(80)) }
    public func run(_ args: ToolArguments, context: ToolContext) async throws -> ToolOutput {
        .error("nothing is handed off")
    }
}
