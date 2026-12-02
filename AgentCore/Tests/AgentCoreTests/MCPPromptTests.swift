import Foundation
import Testing
@testable import AgentCore

private final class Injected: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [ChatMessage] = []
    func add(_ m: ChatMessage) { lock.withLock { messages.append(m) } }
    var all: [ChatMessage] { lock.withLock { messages } }
}

/// U7: MCP prompts as slash commands, and images in MCP results.
@Suite struct MCPPromptTests {
    typealias Argument = MCPClient.PromptInfo.Argument
    static let review = [Argument(name: "code", description: "The code to review", required: true),
                         Argument(name: "focus", description: "What to look at", required: false)]

    @Test func argumentsGoInOrderAndTheLastTakesTheRest() throws {
        #expect(try MCPPrompts.values(Self.review, typed: "a.swift", command: "c") == ["code": "a.swift"])
        #expect(try MCPPrompts.values(Self.review, typed: "a.swift the error handling", command: "c")
                == ["code": "a.swift", "focus": "the error handling"])
        #expect(try MCPPrompts.values(Self.review, typed: #""let x = 1" naming"#, command: "c") == ["code": "let x = 1", "focus": "naming"])
        #expect(try MCPPrompts.values(Self.review, typed: #"a.swift "naming""#, command: "c") == ["code": "a.swift", "focus": "naming"])
        #expect(try MCPPrompts.values(Self.review, typed: #"a "b" c "d""#, command: "c") == ["code": "a", "focus": #""b" c "d""#])
        let one = [Argument(name: "topic", description: "", required: true)]
        #expect(try MCPPrompts.values(one, typed: "  rate limits in the API  ", command: "c") == ["topic": "rate limits in the API"])
        #expect(try MCPPrompts.values([], typed: "ignored", command: "c").isEmpty)
        do {
            _ = try MCPPrompts.values(Self.review, typed: "", command: "mcp__mock__review")
            Issue.record("should need code")
        } catch let f as ToolFailure {
            #expect(f.message == "/mcp__mock__review needs code (The code to review). Use: /mcp__mock__review <code> [focus] "
                    + "(quote a value with spaces, except the last).")
        }
    }

    @Test func promptsAreNamedAsClaudeCodeNamesThem() {
        let c = MCPPrompts.command(server: "My.Server", .init(name: "Review-PR", description: "Review a pull request", arguments: Self.review))
        #expect(c.name == "mcp__my_server__review-pr")
        #expect(SlashCommands.parse("/mcp__My_Server__Review-PR 12")?.name == c.name)
        #expect(c.argumentHint == "<code> [focus]" && c.description == "[My.Server MCP prompt] Review a pull request")
        #expect(!c.isBuiltIn && !c.runsWithoutArguments && c.origin == "MCP")
    }

    @Test func theClientListsAndFillsPrompts() async throws {
        let mock = try #require(Bundle.module.url(forResource: "mock_mcp_server", withExtension: "py", subdirectory: "Fixtures")).path
        let client = MCPClient(transport: StdioTransport(command: "/usr/bin/python3", arguments: [mock]))
        let info = try await client.connect(timeout: 20)
        defer { Task { await client.close() } }
        #expect(info.hasPrompts)
        let prompts = try await client.listPrompts()
        #expect(prompts.map(\.name) == ["review", "chart"])
        #expect(prompts[0].arguments == Self.review)
        let review = try await client.getPrompt("review", arguments: ["code": "x = 1", "focus": "naming"])
        #expect(review.text == "Please review this code: x = 1\nFocus on: naming" && review.images.isEmpty)
        // A prompt with an image and a reply of the assistant's: who says what is written out, and the image comes apart.
        let chart = try await client.getPrompt("chart", arguments: [:])
        #expect(chart.text == "User: What does this chart show?\n\nAssistant: It shows sales by month.\n\nUser: Now say what's odd about it.")
        #expect(chart.images.count == 1 && ImageStore.isImage(chart.images[0].data))
        await #expect(throws: MCPError.self) { try await client.getPrompt("review", arguments: [:]) }
    }

    @Test func theHubOffersPromptsWhileTheServerRuns() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "kk-mcpp-\(UUID().uuidString.prefix(8))")
        let mock = try #require(Bundle.module.url(forResource: "mock_mcp_server", withExtension: "py", subdirectory: "Fixtures")).path
        let file = MCPConfigFile.userFile(home: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(MCPConfigFile.File(mcpServers: ["mock": MCPServerConfig(command: "/usr/bin/python3", args: [mock])])).write(to: file)
        let hub = MCPHub(workspace: try makeProject().root, approvals: MCPApprovals(fileURL: home.appending(path: "a.json")), home: home, token: { _ in nil })
        await hub.reload()
        await hub.waitForStartup()
        #expect(hub.promptCommands.map(\.name) == ["mcp__mock__review", "mcp__mock__chart"])
        let filled = try await hub.prompt(server: "mock", name: "review", arguments: ["code": "y"])
        #expect(filled.text == "Please review this code: y")
        await hub.restart("mock")
        #expect(hub.promptCommands.count == 2)
        await hub.shutdown()
        #expect(hub.promptCommands.isEmpty)
        await #expect(throws: ToolFailure.self) { try await hub.prompt(server: "mock", name: "review", arguments: ["code": "y"]) }
    }

    @Test func resultImagesGoToAModelThatSeesThem() throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP4zwAE/xkgFAAb8gP91pbyKwAAAABJRU5ErkJggg==")!
        let images = [MCPClient.Image(data: png, mimeType: "image/png"), MCPClient.Image(data: Data("nope".utf8), mimeType: "image/png")]
        var context = ToolContext(workspace: try makeProject())
        let (none, blind) = MCPTool.images(images, context: context)
        #expect(none.isEmpty && blind.first == "[The server returned an image (image/png), and this model can't see images.]")
        context.acceptsImages = true
        context.imagesDirectory = FileManager.default.temporaryDirectory.appending(path: "kk-img-\(UUID().uuidString.prefix(8))")
        let (saved, notes) = MCPTool.images(images, context: context)
        #expect(saved.count == 1 && saved[0].width == 2)
        #expect(notes == ["[An image, 2×2: it's in the next message.]", "[The server returned an image (image/png) that couldn't be decoded.]"])
        let many = Array(repeating: images[0], count: MCPTool.maxImages + 2)
        let (capped, capNotes) = MCPTool.images(many, context: context)
        #expect(capped.count == MCPTool.maxImages && capNotes.last == "[2 more images not shown: at most 4 a call.]")
        // An embedded resource that's an image counts as one; other blobs are named.
        var parts: [String] = [], found: [MCPClient.Image] = []
        MCPClient.read(["type": "resource", "resource": ["uri": "x://a.png", "mimeType": "image/png", "blob": .string(png.base64EncodedString())]],
                       into: &parts, images: &found)
        MCPClient.read(["type": "resource", "resource": ["uri": "x://a.zip", "mimeType": "application/zip", "blob": "AAAA"]], into: &parts, images: &found)
        #expect(found.count == 1 && parts == ["[resource x://a.zip (application/zip)]"])
    }

    @Test func aToolsImageReachesTheModelInTheNextMessage() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "kk-mcpi-\(UUID().uuidString.prefix(8))")
        let mock = try #require(Bundle.module.url(forResource: "mock_mcp_server", withExtension: "py", subdirectory: "Fixtures")).path
        let file = MCPConfigFile.userFile(home: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(MCPConfigFile.File(mcpServers: ["mock": MCPServerConfig(command: "/usr/bin/python3", args: [mock])])).write(to: file)
        let ws = try makeProject()
        let hub = MCPHub(workspace: ws.root, approvals: MCPApprovals(fileURL: home.appending(path: "a.json")), home: home, token: { _ in nil })
        await hub.reload()
        await hub.waitForStartup()
        defer { Task { await hub.shutdown() } }
        let (client, host) = MockServer.client(.init(turns: [SSE.toolCall("p1", "mcp__mock__picture", "{}"), SSE.content("Red and blue.")]))
        var config = AgentConfig(tools: ReadTools.all + (await hub.allTools), approve: { _ in .allow })
        config.imagesDirectory = home.appending(path: "images")
        config.sendImages = true
        let injected = Injected()
        await AgentLoop.run(client: client, model: "m", systemPrompt: nil, history: [.user("go")], config: config, workspace: ws) { e in
            if case .toolFinished(let m) = e { injected.add(m) }
            if case .injected(let m) = e { injected.add(m) }
        }
        let result = try #require(injected.all.first { $0.toolCallID == "p1" })
        #expect(result.content == "a chart:\n[An image, 2×2: it's in the next message.]")
        #expect(injected.all.contains { ($0.images ?? []).count == 1 })
        let second = String(decoding: try #require(MockServer.requestBodies(host).last), as: UTF8.self)
        #expect(second.contains("data:image/png;base64,"))
    }
}
