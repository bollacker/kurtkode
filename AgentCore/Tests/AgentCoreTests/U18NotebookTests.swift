import Foundation
import Testing
@testable import AgentCore

/// U18: Jupyter notebooks through read_file and edit_file, shown and edited as cells, written back as Jupyter writes.
@Suite struct U18NotebookTests {
    private func fixture() throws -> String {
        let url = try #require(Bundle.module.url(forResource: "sales", withExtension: "ipynb", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func project(_ notebook: String) throws -> Workspace {
        let ws = try makeProject()
        try notebook.write(to: ws.root.appending(path: "sales.ipynb"), atomically: true, encoding: .utf8)
        return ws
    }

    private func call(_ tool: some Tool, _ args: [String: JSONValue], _ ws: Workspace, reads: FileReads) async throws -> ToolOutput {
        var context = ToolContext(workspace: ws)
        context.reads = reads
        return try await tool.run(ToolArguments(args), context: context)
    }

    @Test func jupytersOwnFormatComesBackByteForByte() throws {
        let text = try fixture()
        let nb = try #require(Notebook.parse(text))
        #expect(nb.cells.count == 4 && nb.indent == 1 && nb.canonical)
        #expect(Notebook.write(nb) == text)
        // The view read back, unedited, is the same notebook.
        #expect(try Notebook.apply(Notebook.view(nb), to: nb) == text)
        // Not notebooks: other JSON, and text.
        #expect(Notebook.parse(#"{"a": 1}"#) == nil && Notebook.parse("not json") == nil)
    }

    @Test func theView() throws {
        let view = Notebook.view(try #require(Notebook.parse(try fixture())))
        #expect(view.hasPrefix("##### cell 1 [markdown] #####\n# Sales report\n\nTotals by région.\n##### cell 2 [code] #####\n"))
        #expect(view.contains("print(f\"loaded {len(rows)} rows\")\n##### output of cell 2 (shown only; edits here are ignored) #####\nloaded 3 rows\n"))
        // Text of rich outputs, images named, errors without their terminal colors.
        #expect(view.contains("<Figure size 640x480 with 1 Axes>\n[image/png output]\nZeroDivisionError: division by zero\n"))
        #expect(!view.contains("\u{1B}["))
        #expect(view.hasSuffix("##### cell 4 [raw] #####\n\n"))
    }

    @Test func readFileShowsCellsAndEditFileEditsThem() async throws {
        let text = try fixture()
        let ws = try project(text)
        let reads = FileReads()
        let read = try await call(ReadFileTool(), ["path": "sales.ipynb"], ws, reads: reads)
        #expect(read.text.contains("1\t##### cell 1 [markdown] #####") && read.text.contains("edit_file works on this text"))
        #expect(!read.text.contains("\"cell_type\""))
        let edited = try await call(EditFileTool(), ["path": "sales.ipynb", "old_string": "total = sum(rows) / 0",
                                                      "new_string": "total = sum(rows) / len(rows)"], ws, reads: reads)
        // The diff and the "Now:" lines are the cells, not the JSON.
        #expect(edited.text.contains("+1 −1") && edited.text.contains("total = sum(rows) / len(rows)") && !edited.text.contains("\"source\""))
        #expect(edited.display?.contains("+total = sum(rows) / len(rows)") == true)
        let after = try String(contentsOf: ws.root.appending(path: "sales.ipynb"), encoding: .utf8)
        // Only that line of the file changed; outputs, ids and metadata stay.
        let changed = zip(text.split(separator: "\n"), after.split(separator: "\n")).filter { $0 != $1 }
        #expect(changed.count == 1 && changed.first?.1 == #"    "total = sum(rows) / len(rows)""#, "\(changed)")
        #expect(after.contains("ZeroDivisionError") && after.contains(#""id": "c9d0e1f2""#))
        _ = try JSONSerialization.jsonObject(with: Data(after.utf8))
    }

    @Test func cellsAddedRemovedMovedAndRetyped() throws {
        let nb = try #require(Notebook.parse(try fixture()))
        var view = Notebook.view(nb)
        // A new code cell after the first, the raw cell removed, cell 1 made code, and cells 2 and 3 swapped.
        view = view.replacingOccurrences(of: "##### cell 4 [raw] #####\n\n", with: "")
        let c2 = view.range(of: "##### cell 2 [code] #####")!.lowerBound, c3 = view.range(of: "##### cell 3 [code] #####")!.lowerBound
        let two = String(view[c2..<c3]), three = String(view[c3...])
        view = String(view[..<c2]) + "##### cell new [code] #####\nx = 1\nx\n" + three + two
        view = view.replacingOccurrences(of: "##### cell 1 [markdown] #####", with: "##### cell 1 [code] #####")
        let json = try Notebook.apply(view, to: nb)
        let out = try #require(Notebook.parse(json))
        #expect(out.cells.count == 4)
        let types = out.cells.map { Notebook.source($0).prefix(10) }
        #expect(types == ["# Sales re", "x = 1\nx", "total = su", "import jso"], "\(types)")
        #expect(out.cells[0]["cell_type"] == .string("code") && out.cells[0]["outputs"] == .array([]) && out.cells[0]["id"] == .string("a1b2c3d4"))
        let fresh = out.cells[1]
        #expect(fresh["execution_count"] == .null && fresh["outputs"] == .array([]))
        if case .string(let id)? = fresh["id"] { #expect(id.count == 8) } else { Issue.record("no id") }
        #expect(fresh["source"] == .array([.string("x = 1\n"), .string("x")]))
        // The moved cells keep their outputs.
        #expect(Notebook.outputs(out.cells[2])?.contains("division by zero") == true && Notebook.outputs(out.cells[3]) == "loaded 3 rows")
        // Sources that end with a newline, and empty ones, come back as they were.
        var t = nb
        t.cells = [["cell_type": .string("code"), "metadata": .object([:]), "outputs": .array([]), "execution_count": .null,
                    "source": .string("a\n\n")], ["cell_type": .string("markdown"), "metadata": .object([:]), "source": .array([])]]
        let round = try #require(Notebook.parse(try Notebook.apply(Notebook.view(t), to: t)))
        #expect(round.cells.map(Notebook.source) == ["a\n\n", ""])
    }

    @Test func mistakesAreRefused() throws {
        let nb = try #require(Notebook.parse(try fixture()))
        #expect(throws: ToolFailure.self) { try Notebook.apply("stray line\n" + Notebook.view(nb), to: nb) }
        #expect(throws: ToolFailure.self) { try Notebook.apply("##### cell 1 [python] #####\nx\n", to: nb) }
        // Text written under an output marker isn't kept.
        let view = Notebook.view(nb).replacingOccurrences(of: "loaded 3 rows\n", with: "loaded 3 rows\nprint('sneaky')\n")
        #expect(!(try Notebook.apply(view, to: nb)).contains("sneaky"))
        // Used twice, a number is a new cell the second time.
        let twice = Notebook.view(nb) + "##### cell 1 [markdown] #####\nagain\n"
        let out = try #require(Notebook.parse(try Notebook.apply(twice, to: nb)))
        #expect(out.cells.count == 5 && out.cells[4]["id"] != out.cells[0]["id"])
    }

    @Test func notWrittenByJupyterStillWorksAndSaysSo() async throws {
        // Two-space indent, keys not sorted: the edit works, and the note says the file was rewritten in Jupyter's form.
        let other = """
            {
              "nbformat": 4,
              "nbformat_minor": 2,
              "metadata": {},
              "cells": [
                {"cell_type": "code", "metadata": {}, "execution_count": null, "outputs": [], "source": ["print(1)"]}
              ]
            }
            """
        let ws = try project(other)
        let reads = FileReads()
        _ = try await call(ReadFileTool(), ["path": "sales.ipynb"], ws, reads: reads)
        let edited = try await call(EditFileTool(), ["path": "sales.ipynb", "old_string": "print(1)", "new_string": "print(2)"], ws, reads: reads)
        #expect(edited.text.contains("written as Jupyter writes it"))
        let after = try String(contentsOf: ws.root.appending(path: "sales.ipynb"), encoding: .utf8)
        #expect(after.contains(#"  "cells": ["#) && after.contains(#""print(2)""#) && !after.contains(#""id""#))
        // An .ipynb that isn't a notebook is plain text to both tools.
        try "not a notebook\n".write(to: ws.root.appending(path: "odd.ipynb"), atomically: true, encoding: .utf8)
        let odd = try await call(ReadFileTool(), ["path": "odd.ipynb"], ws, reads: reads)
        #expect(odd.text.contains("1\tnot a notebook") && !odd.text.contains("Jupyter"))
    }
}
