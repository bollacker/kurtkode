import Foundation

/// Jupyter notebooks for `read_file` and `edit_file` (U18), without a tool of its own (the tool list stays the same):
/// `read_file` shows a notebook as its cells, each under a marker line, with outputs under a marker of their own;
/// `edit_file` applies edits to that same text and writes the cells back as the notebook's JSON. A cell keeps its id,
/// metadata and outputs while its marker keeps its number; a marker with another word (`##### cell new [code] #####`)
/// starts a new cell, a removed marker removes the cell, and the order of markers is the order of cells. Output
/// sections are shown, never written: what's under an output marker is ignored when the text is read back.
///
/// The file is written as Jupyter writes it (keys sorted, the indent the file had, a newline at the end), so the
/// cells nobody touched come out byte for byte the same when Jupyter wrote the file.
enum Notebook {
    struct Parsed {
        var root: [String: JSONValue]
        var cells: [[String: JSONValue]]
        /// Spaces per level in the file (Jupyter writes 1).
        var indent: Int
        var endsWithNewline: Bool
        /// The text as this writes it is the text the file had: a rewrite changes only what was edited.
        var canonical: Bool
    }

    static let kinds: Set<String> = ["code", "markdown", "raw"]
    static let outputLimit = 2_000

    /// A notebook's JSON, or nil for anything else (an `.ipynb` that isn't one is read and edited as text).
    static func parse(_ text: String) -> Parsed? {
        guard let data = text.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let root) = value, case .array(let list)? = root["cells"], root["nbformat"] != nil else { return nil }
        var cells: [[String: JSONValue]] = []
        for case .object(let c) in list { cells.append(c) }
        guard cells.count == list.count else { return nil }
        // The indent of the first key: Jupyter's 1, or whatever wrote it.
        let second = text.split(separator: "\n", maxSplits: 2).dropFirst().first ?? ""
        let indent = max(1, second.prefix { $0 == " " }.count)
        var p = Parsed(root: root, cells: cells, indent: indent, endsWithNewline: text.hasSuffix("\n"), canonical: false)
        p.canonical = write(p) == text
        return p
    }

    // MARK: The view

    static func marker(_ id: String, _ kind: String) -> String { "##### cell \(id) [\(kind)] #####" }
    static func outputMarker(_ n: Int) -> String { "##### output of cell \(n) (shown only; edits here are ignored) #####" }

    /// The cells as text: each cell's marker line, its source, and its outputs under their own marker.
    static func view(_ nb: Parsed) -> String {
        var out = ""
        for (i, cell) in nb.cells.enumerated() {
            let kind = cell["cell_type"].flatMap { if case .string(let s) = $0 { s } else { nil } } ?? "code"
            out += marker("\(i + 1)", kind) + "\n" + source(cell) + "\n"
            if let shown = outputs(cell) { out += outputMarker(i + 1) + "\n" + shown + "\n" }
        }
        return out
    }

    /// A cell's source, joined (it may be one string or a list of lines).
    static func source(_ cell: [String: JSONValue]) -> String {
        switch cell["source"] {
        case .string(let s)?: return s
        case .array(let parts)?: return parts.map { if case .string(let s) = $0 { s } else { "" } }.joined()
        default: return ""
        }
    }

    /// A code cell's outputs as text (images named, not shown), cut to `outputLimit`; nil when there are none.
    static func outputs(_ cell: [String: JSONValue]) -> String? {
        guard case .array(let list)? = cell["outputs"], !list.isEmpty else { return nil }
        var parts: [String] = []
        for case .object(let o) in list {
            func text(_ v: JSONValue?) -> String {
                switch v {
                case .string(let s)?: return s
                case .array(let a)?: return a.map { if case .string(let s) = $0 { s } else { "" } }.joined()
                default: return ""
                }
            }
            switch o["output_type"] {
            case .string("stream")?: parts.append(text(o["text"]))
            case .string("error")?:
                let name = text(o["ename"]), value = text(o["evalue"])
                let trace: [String] = { if case .array(let t)? = o["traceback"] { t.map { text($0) } } else { [] } }()
                parts.append(trace.isEmpty ? "\(name): \(value)" : trace.joined(separator: "\n"))
            default:
                guard case .object(let data)? = o["data"] else { continue }
                if let plain = data["text/plain"] { parts.append(text(plain)) }
                for kind in data.keys.sorted() where kind != "text/plain" { parts.append("[\(kind) output]") }
            }
        }
        var joined = stripANSI(parts.map { $0.hasSuffix("\n") ? String($0.dropLast()) : $0 }.joined(separator: "\n"))
        if joined.count > outputLimit { joined = String(joined.prefix(outputLimit)) + "\n[… output cut at \(outputLimit) characters]" }
        return joined
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    }

    /// What `read_file` adds after a notebook's view.
    static func readNote(_ nb: Parsed) -> String {
        "[A Jupyter notebook, shown as its \(nb.cells.count) cell\(nb.cells.count == 1 ? "" : "s"). edit_file works on this text: "
            + "change a cell's source under its marker; add a cell with a marker line like \(marker("new", "code")) "
            + "(or markdown, raw); delete one by removing its marker and source. Output sections are shown only.]"
    }

    // MARK: Back to JSON

    /// The notebook with the cells `view` says, as the file's text.
    static func apply(_ view: String, to nb: Parsed) throws -> String {
        let cellPattern = #/^##### cell (\S+) \[(\w+)\] #####$/#
        let outputPattern = #/^##### output of cell .* #####$/#
        var blocks: [(id: String, kind: String, source: String)] = []
        var current: (id: String, kind: String, lines: [Substring], inOutput: Bool)?
        // Each source is followed by one newline in the view; without the view's last one, a cell's lines join back to
        // exactly its source (one that ended with a newline has an empty last line).
        let lines = (view.hasSuffix("\n") ? String(view.dropLast()) : view).split(separator: "\n", omittingEmptySubsequences: false)
        func close() {
            guard let c = current else { return }
            blocks.append((c.id, c.kind, c.lines.joined(separator: "\n")))
        }
        for (i, line) in lines.enumerated() {
            if let m = line.wholeMatch(of: cellPattern) {
                close()
                let kind = String(m.2)
                guard kinds.contains(kind) else {
                    throw ToolFailure("line \(i + 1): a cell is code, markdown or raw, not \(kind): \(line)")
                }
                current = (String(m.1), kind, [], false)
            } else if line.wholeMatch(of: outputPattern) != nil {
                current?.inOutput = true
            } else if current == nil {
                guard line.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw ToolFailure("line \(i + 1) comes before the first cell marker; every cell starts with a line like \(marker("1", "code")).")
                }
            } else if current?.inOutput == false {
                current?.lines.append(line)
            }
        }
        close()
        var used = Set<Int>()
        var cells: [[String: JSONValue]] = []
        let numbered = (nb.root["nbformat"].flatMap { if case .number(let n) = $0 { n } else { nil } } ?? 4) >= 4
            && (nb.root["nbformat_minor"].flatMap { if case .number(let n) = $0 { n } else { nil } } ?? 0) >= 5
        for block in blocks {
            let src = block.source
            var cell: [String: JSONValue]
            if let i = Int(block.id), i >= 1, i <= nb.cells.count, !used.contains(i) {
                used.insert(i)
                cell = nb.cells[i - 1]
                if case .string(let old)? = cell["cell_type"], old != block.kind { cell = convert(cell, to: block.kind) }
            } else {
                cell = fresh(block.kind, numbered: numbered)
            }
            let wasArray: Bool = { if case .string? = cell["source"] { false } else { true } }()
            cell["source"] = wasArray ? .array(Notebook.lines(of: src).map { JSONValue.string($0) }) : .string(src)
            cells.append(cell)
        }
        var out = nb
        out.cells = cells
        return write(out)
    }

    /// Lines with their newlines kept, as Jupyter stores a source.
    static func lines(of s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        var out: [String] = [], cur = ""
        for c in s {
            cur.append(c)
            if c == "\n" { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func fresh(_ kind: String, numbered: Bool) -> [String: JSONValue] {
        var c: [String: JSONValue] = ["cell_type": .string(kind), "metadata": .object([:]), "source": .array([])]
        if kind == "code" { c["execution_count"] = .null; c["outputs"] = .array([]) }
        if numbered { c["id"] = .string(String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))) }
        return c
    }

    /// A cell made another kind: its id and metadata kept, outputs only for code.
    static func convert(_ cell: [String: JSONValue], to kind: String) -> [String: JSONValue] {
        var c = cell
        c["cell_type"] = .string(kind)
        if kind == "code" {
            if c["outputs"] == nil { c["outputs"] = .array([]) }
            if c["execution_count"] == nil { c["execution_count"] = .null }
        } else {
            c["outputs"] = nil
            c["execution_count"] = nil
        }
        return c
    }

    // MARK: Writing JSON as Jupyter does (Python's json.dumps with sort_keys, indent and ensure_ascii off)

    static func write(_ nb: Parsed) -> String {
        var root = nb.root
        root["cells"] = .array(nb.cells.map { .object($0) })
        var out = ""
        emit(.object(root), indent: nb.indent, level: 0, into: &out)
        return out + (nb.endsWithNewline ? "\n" : "")
    }

    static func emit(_ v: JSONValue, indent: Int, level: Int, into out: inout String) {
        let pad = String(repeating: " ", count: indent * (level + 1)), end = String(repeating: " ", count: indent * level)
        switch v {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += number(n)
        case .string(let s): out += quoted(s)
        case .array(let a):
            guard !a.isEmpty else { out += "[]"; return }
            out += "[\n"
            for (i, x) in a.enumerated() {
                out += pad
                emit(x, indent: indent, level: level + 1, into: &out)
                out += i == a.count - 1 ? "\n" : ",\n"
            }
            out += end + "]"
        case .object(let o):
            guard !o.isEmpty else { out += "{}"; return }
            out += "{\n"
            let keys = o.keys.sorted()
            for (i, k) in keys.enumerated() {
                out += pad + quoted(k) + ": "
                emit(o[k]!, indent: indent, level: level + 1, into: &out)
                out += i == keys.count - 1 ? "\n" : ",\n"
            }
            out += end + "}"
        }
    }

    static func number(_ n: Double) -> String {
        if n.isFinite, n == n.rounded(), abs(n) < 1e15 { return String(Int64(n)) }
        return "\(n)"
    }

    static func quoted(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}
