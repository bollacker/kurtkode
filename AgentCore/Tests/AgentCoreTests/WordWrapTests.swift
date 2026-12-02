import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

// Phase 0's CLI findings: replies, error lines and the composer wrap at word breaks, and Markdown tables are drawn.

private let plain = TerminalStyle(on: false)
private let esc = "\u{1B}["

@Suite struct WordWrapTests {
    @Test func linesBreakBetweenWords() {
        #expect(TerminalText.wrap("lorem ipsum dolor sit amet", width: 12) == ["lorem ipsum", "dolor sit", "amet"])
        #expect(TerminalText.wrap("short", width: 12) == ["short"])
        #expect(TerminalText.wrap("• one two three four", width: 10, continuation: "  ") == ["• one two", "  three", "  four"])
        // A word longer than a row is cut; a run of spaces at the edge doesn't start a row.
        #expect(TerminalText.wrap("abcdefghijkl xy", width: 5) == ["abcde", "fghij", "kl xy"])
        #expect(TerminalText.wrap("ab    cd", width: 4) == ["ab  ", "cd"])
        // Indentation before the first word isn't a place to break.
        #expect(TerminalText.wrap("    deep words here", width: 10, continuation: "    ") == ["    deep", "    words", "    here"])
    }

    @Test func wideCharactersCountTwo() {
        let rows = TerminalText.wrap("日本語 の テキスト です", width: 10)
        #expect(rows.allSatisfy { TerminalText.width($0) <= 10 })
        #expect(rows == ["日本語 の", "テキスト", "です"])
    }

    @Test func aStyleOpenAtABreakIsClosedAndReopened() {
        let line = "plain \(esc)1mbold words that wrap\(esc)0m end"
        let rows = TerminalText.wrap(line, width: 12, continuation: "  ")
        #expect(rows.map { TerminalText.width($0) }.allSatisfy { $0 <= 12 })
        #expect(rows[0] == "plain \(esc)1mbold\(esc)0m")
        #expect(rows[1] == "  \(esc)1mwords that\(esc)0m")
        #expect(rows.last?.hasSuffix("\(esc)0m end") == true)
        #expect(TerminalText.plain(rows.joined(separator: " ")).split(separator: " ") == ["plain", "bold", "words", "that", "wrap", "end"])
    }

    @Test func theComposerBreaksAtWordsAndKeepsTheCaretRight() {
        let text = Array("hello world foo")
        let (rows, positions) = TerminalText.layout(text, width: 8)
        #expect(rows == ["hello ", "world ", "foo"])
        #expect(positions[6].row == 1 && positions[6].column == 0)          // "w"
        #expect(positions[12].row == 2 && positions[12].column == 0)        // "f"
        #expect(positions.last?.row == 2 && positions.last?.column == 3)
        // Each character's position is where its row has it.
        for (i, p) in positions.dropLast().enumerated() { #expect(Array(rows[p.row])[p.column] == text[i]) }
        let (long, _) = TerminalText.layout(Array("abcdefghij"), width: 4)
        #expect(long == ["abcd", "efgh", "ij"])
        let (spaces, _) = TerminalText.layout(Array("abcd    x"), width: 4)
        #expect(spaces.allSatisfy { TerminalText.width($0) <= 4 })
    }

    @Test func repliesWrapByKind() {
        var m = MarkdownLines(style: plain, width: 20)
        #expect(m.lines("- a bullet that goes on for a while") == ["• a bullet that goes", "  on for a while"])
        #expect(m.lines("12. a numbered item that wraps") == ["12. a numbered item", "    that wraps"])
        #expect(m.lines("> a quoted line that wraps") == ["│ a quoted line that", "│ wraps"])
        #expect(m.lines("## A heading that is long") == ["A heading that is", "long"])
        #expect(m.lines("```") == [""])
        #expect(m.lines("let code = \"a long line of code stays\"") == ["  let code = \"a long line of code stays\""])
        #expect(m.lines("```") == [""])
        var unwrapped = MarkdownLines(style: plain)
        #expect(unwrapped.lines("- a bullet that goes on for a while") == ["• a bullet that goes on for a while"])
    }

    @Test func aTableIsHeldThenDrawn() {
        var m = MarkdownLines(style: plain, width: 60)
        #expect(m.lines("| Name | Size | Notes |").isEmpty)
        #expect(m.lines("|---|--:|:-:|").isEmpty)
        #expect(m.lines("| `a.swift` | 12 | ok |").isEmpty)
        #expect(m.lines("| b | 1024 | a \\| pipe |").isEmpty)
        let drawn = m.lines("After the table.")
        #expect(drawn == [
            "Name    │ Size │  Notes",                                      // centered, as its ":-:" says
            "────────┼──────┼─────────",
            "a.swift │   12 │    ok",
            "b       │ 1024 │ a | pipe",
            "After the table.",
        ])
    }

    @Test func aTableAtTheEndComesOutAtFinish() {
        var m = MarkdownLines(style: plain, width: 60)
        _ = m.lines("| A | B |")
        _ = m.lines("|---|---|")
        _ = m.lines("| 1 | 2 |")
        #expect(m.finish() == ["A │ B", "──┼──", "1 │ 2"])
        #expect(m.finish().isEmpty)
    }

    @Test func aWideTableIsNarrowedAndItsCellsWrap() {
        var m = MarkdownLines(style: plain, width: 30)
        for row in ["| Option | What it does |", "|---|---|",
                    "| --mode | Sets the permission mode for the whole session at start |", "| -m | Picks the model |"] {
            _ = m.lines(row)
        }
        let rows = m.finish()
        #expect(rows.allSatisfy { TerminalText.width($0) <= 30 })
        #expect(rows[0] == "Option │ What it does")
        #expect(rows[2].hasPrefix("--mode │ Sets the permission"))
        #expect(rows[3].hasPrefix("       │ "))                             // the cell's next line, in its column
        #expect(rows.last?.hasPrefix("-m     │ Picks the model") == true)
    }

    @Test func tooNarrowForColumnsTheRowsBecomeLists() {
        var m = MarkdownLines(style: plain, width: 16)
        for row in ["| Name | Kind | Size | Owner |", "|---|---|---|---|", "| a.swift | source | 12 KB | kurtkode |"] { _ = m.lines(row) }
        #expect(m.finish() == ["• Name: a.swift", "  Kind: source", "  Size: 12 KB", "  Owner:", "    kurtkode"])
    }

    @Test func pipesThatArentATableStayAsTyped() {
        var m = MarkdownLines(style: plain, width: 40)
        #expect(m.lines("| not a table |").isEmpty)
        #expect(m.lines("text") == ["| not a table |", "text"])
        var inCode = MarkdownLines(style: plain, width: 40)
        _ = inCode.lines("```")
        #expect(inCode.lines("| a | b |") == ["  | a | b |"])
    }

    @Test func errorLinesWrapToTheTerminal() {
        let r = Renderer(style: .interactive, out: { _ in }, err: { _ in }, columns: { 20 })
        #expect(r.wrapped("Error: the server answered HTTP 500 again") == "Error: the server\n  answered HTTP 500\n  again")
        let pipe = Renderer(style: .interactive, out: { _ in }, err: { _ in }, columns: { nil })
        #expect(pipe.wrapped("Error: the server answered HTTP 500 again") == "Error: the server answered HTTP 500 again")
    }
}
