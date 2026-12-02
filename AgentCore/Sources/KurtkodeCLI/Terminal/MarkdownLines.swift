import Foundation

/// Markdown for a terminal, a line at a time: a streaming reply is shown as its lines finish, and what's printed can't
/// be taken back. So only what one line (and whether it's inside a code block) decides is styled, except a table:
/// its rows are held until it ends, so its columns can be measured.
public struct MarkdownLines: Sendable {
    public let style: TerminalStyle
    /// Cells per row to wrap to; nil: lines aren't wrapped (the terminal does it, splitting words).
    public var width: Int?
    private var fence: String?
    /// The open code block's colors, when its language is one `CodeHighlight` knows (U18).
    private var code: CodeHighlight?
    private var table: [String] = []

    public init(style: TerminalStyle, width: Int? = nil) {
        self.style = style
        self.width = width
    }

    /// The rows to print for one finished line of the reply: none while a table is coming in, several when a long line
    /// wraps or a table ends.
    public mutating func lines(_ line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if fence == nil, trimmed.hasPrefix("|"), trimmed.dropFirst().contains("|") {
            table.append(trimmed)
            return []
        }
        return endTable() + styled(line, trimmed)
    }

    /// The end of a reply: a table it ended with.
    public mutating func finish() -> [String] { endTable() }

    /// One line as one string (its wrapped rows joined); a table row gives "" until the table ends.
    public mutating func render(_ line: String) -> String { lines(line).joined(separator: "\n") }

    private mutating func endTable() -> [String] {
        defer { table = [] }
        return table.isEmpty ? [] : MarkdownTable(table, style: style, width: width, inline: inline).lines
    }

    private mutating func styled(_ line: String, _ trimmed: String) -> [String] {
        func wrapped(_ s: String, _ continuation: String = "") -> [String] {
            width.map { TerminalText.wrap(s, width: $0, continuation: continuation) } ?? [s]
        }
        if let open = fence {
            if trimmed.hasPrefix(open), trimmed.allSatisfy({ open.first == $0 }) {
                fence = nil
                code = nil
                return [""]
            }
            // Code isn't wrapped: copied, it must stay as written.
            if var h = code {
                defer { code = h }
                return ["  " + h.line(line, style: style)]
            }
            return [style.cyan("  " + line)]
        }
        if let marker = Self.fenceMarker(trimmed) {
            fence = marker
            let language = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            code = style.on ? CodeHighlight(language: language) : nil
            return [language.isEmpty ? "" : style.dim("  " + language)]
        }
        if trimmed.isEmpty { return [""] }
        if let (level, text) = Self.heading(trimmed) {
            let body = inline(text)
            return wrapped(level == 1 ? style.bold(style.blue(body)) : style.bold(body))
        }
        if Self.isRule(trimmed) { return [style.dim(String(repeating: "─", count: min(40, width ?? 40)))] }
        if trimmed.hasPrefix("> ") { return wrapped(style.dim("│ ") + style.italic(inline(String(trimmed.dropFirst(2)))), style.dim("│ ")) }
        let indent = String(line.prefix { $0 == " " })
        if let rest = Self.bullet(trimmed) { return wrapped(indent + style.cyan("• ") + inline(rest), indent + "  ") }
        let body = String(line.dropFirst(indent.count))
        let number = body.prefix { $0.isNumber }
        if (1...3).contains(number.count), body.dropFirst(number.count).hasPrefix(". ") || body.dropFirst(number.count).hasPrefix(") ") {
            return wrapped(indent + inline(body), indent + String(repeating: " ", count: number.count + 2))
        }
        return wrapped(indent + inline(body), indent)
    }

    /// A reply that ended inside a code block: the next one starts clean.
    public mutating func reset() {
        fence = nil
        code = nil
        table = []
    }

    private static func fenceMarker(_ s: String) -> String? {
        for mark in ["```", "~~~"] where s.hasPrefix(mark) { return String(s.prefix { $0 == mark.first }) }
        return nil
    }

    private static func heading(_ s: String) -> (Int, String)? {
        let level = s.prefix { $0 == "#" }.count
        guard (1...6).contains(level), s.dropFirst(level).first == " " else { return nil }
        return (level, s.dropFirst(level + 1).trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
    }

    private static func isRule(_ s: String) -> Bool {
        s.count >= 3 && ["-", "*", "_"].contains { mark in s.allSatisfy { String($0) == mark } }
    }

    private static func bullet(_ s: String) -> String? {
        for mark in ["- ", "* ", "+ "] where s.hasPrefix(mark) { return String(s.dropFirst(2)) }
        return nil
    }

    /// `**bold**`, `*italic*`, `` `code` ``, and `[text](url)`. A marker that doesn't close stays as typed, so a stray
    /// `*` in a sentence or a formula is left alone.
    public func inline(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        func closing(_ mark: String, from start: String.Index) -> Range<String.Index>? {
            guard start < s.endIndex, !s[start].isWhitespace, let r = s.range(of: mark, range: start..<s.endIndex), r.lowerBound > start else { return nil }
            return r
        }
        while i < s.endIndex {
            let rest = s[i...]
            if rest.hasPrefix("`"), let r = s.range(of: "`", range: s.index(after: i)..<s.endIndex) {
                out += style.cyan(String(s[s.index(after: i)..<r.lowerBound]))
                i = r.upperBound
            } else if rest.hasPrefix("**"), let r = closing("**", from: s.index(i, offsetBy: 2)) {
                out += style.bold(String(s[s.index(i, offsetBy: 2)..<r.lowerBound]))
                i = r.upperBound
            } else if rest.hasPrefix("*"), !rest.hasPrefix("**"), let r = closing("*", from: s.index(after: i)) {
                out += style.italic(String(s[s.index(after: i)..<r.lowerBound]))
                i = r.upperBound
            } else if rest.hasPrefix("["), let close = s.range(of: "](", range: i..<s.endIndex),
                      let end = s.range(of: ")", range: close.upperBound..<s.endIndex),
                      !s[s.index(after: i)..<close.lowerBound].contains("[") {
                let text = String(s[s.index(after: i)..<close.lowerBound])
                out += style.blue(text) + style.dim(" (" + s[close.upperBound..<end.lowerBound] + ")")
                i = end.upperBound
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }
}

/// A Markdown table drawn for a terminal: columns padded to their widest cell and divided by "│", the header bold over a
/// rule. Too wide for the terminal, the widest columns are narrowed and their cells wrap; too narrow for that, each row
/// becomes a list of "header: value" lines. Rows that turn out not to be a table (no "|---|" line under the first)
/// are shown as typed.
struct MarkdownTable {
    let lines: [String]

    enum Align { case left, center, right }

    init(_ rows: [String], style: TerminalStyle, width: Int?, inline: (String) -> String) {
        let parsed = rows.map(Self.cells)
        guard parsed.count >= 2, let aligns = Self.alignments(parsed[1]) else {
            lines = rows.flatMap { r in width.map { TerminalText.wrap(inline(r), width: $0) } ?? [inline(r)] }
            return
        }
        let count = max(parsed[0].count, aligns.count)
        let grid = ([parsed[0]] + parsed.dropFirst(2)).map { r in (0..<count).map { $0 < r.count ? inline(r[$0]) : "" } }
        let natural = (0..<count).map { c in max(1, grid.map { TerminalText.width($0[c]) }.max() ?? 1) }
        let gaps = 3 * (count - 1)                                       // " │ " between columns
        let room = (width ?? Int.max) - gaps
        guard natural.reduce(0, +) <= room || room >= count * 6 else {
            lines = Self.list(grid, style: style, width: width)
            return
        }
        let widths = Self.fit(natural, into: room)
        var out: [String] = []
        for (r, row) in grid.enumerated() {
            let cells = (0..<count).map { c -> [String] in
                let text = r == 0 ? style.bold(row[c]) : row[c]
                return TerminalText.width(row[c]) <= widths[c] ? [text] : TerminalText.wrap(text, width: widths[c])
            }
            let height = cells.map(\.count).max() ?? 1
            for k in 0..<height {
                out.append((0..<count).map { c in
                    Self.pad(k < cells[c].count ? cells[c][k] : "", to: widths[c], align: c < aligns.count ? aligns[c] : .left)
                }.joined(separator: style.dim(" │ ")).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
            }
            if r == 0 { out.append(style.dim(widths.map { String(repeating: "─", count: $0) }.joined(separator: "─┼─"))) }
        }
        lines = out
    }

    /// A row's cells: split at "|" (not "\\|"), without the outer pipes.
    static func cells(_ row: String) -> [String] {
        var t = row.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t.removeLast() }
        var out: [String] = [], cell = ""
        var escaped = false
        for c in t {
            if escaped { cell.append(c); escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "|" { out.append(cell.trimmingCharacters(in: .whitespaces)); cell = ""; continue }
            cell.append(c)
        }
        if escaped { cell.append("\\") }
        out.append(cell.trimmingCharacters(in: .whitespaces))
        return out
    }

    /// The "|---|:--:|" line's alignments; nil when the line isn't one.
    static func alignments(_ cells: [String]) -> [Align]? {
        var out: [Align] = []
        for c in cells {
            guard c.count >= 1, c.allSatisfy({ $0 == "-" || $0 == ":" }), c.contains("-") else { return nil }
            out.append(c.hasPrefix(":") && c.hasSuffix(":") && c.count > 1 ? .center : c.hasSuffix(":") ? .right : .left)
        }
        return out
    }

    /// Column widths that fit `room`: the widest are narrowed to a common cap, the narrow ones keep theirs.
    static func fit(_ natural: [Int], into room: Int) -> [Int] {
        guard natural.reduce(0, +) > room else { return natural }
        var cap = natural.max() ?? 1
        while cap > 1, natural.map({ min($0, cap) }).reduce(0, +) > room { cap -= 1 }
        return natural.map { min($0, cap) }
    }

    static func pad(_ s: String, to width: Int, align: Align) -> String {
        let extra = max(0, width - TerminalText.width(s))
        switch align {
        case .left: return s + String(repeating: " ", count: extra)
        case .right: return String(repeating: " ", count: extra) + s
        case .center: return String(repeating: " ", count: extra / 2) + s + String(repeating: " ", count: extra - extra / 2)
        }
    }

    /// Each row as a list: its first cell after a bullet, the others as "header: value" under it.
    static func list(_ grid: [[String]], style: TerminalStyle, width: Int?) -> [String] {
        let header = grid[0]
        var out: [String] = []
        for row in grid.dropFirst() {
            for (c, cell) in row.enumerated() where !cell.isEmpty || c == 0 {
                let line = c == 0 ? style.cyan("• ") + style.bold(header[c]) + ": " + cell : "  " + style.dim(header[c] + ":") + " " + cell
                out += width.map { TerminalText.wrap(line, width: $0, continuation: "    ") } ?? [line]
            }
        }
        return out
    }
}
