import AgentCore
import Foundation

/// U17: ACP's JSON-RPC 2.0 over stdio, one message a line (agentclientprotocol.com, protocol v1).
public final class ACPWire: @unchecked Sendable {
    private let lock = NSLock()
    private let writeLine: @Sendable (String) -> Void
    private let log: ACPLog?
    private var nextID = 0
    private var pending: [String: CheckedContinuation<JSONValue, Never>] = [:]
    private var closed = false

    /// `write` gets one line, without its newline.
    public init(log: ACPLog? = nil, write: @escaping @Sendable (String) -> Void) {
        self.writeLine = write
        self.log = log
    }

    public func send(_ message: JSONValue) {
        log?.record(.out, message)
        let line = ACPJSON.serialize(message)
        lock.withLock { writeLine(line) }
    }

    public func notify(_ method: String, _ params: JSONValue) {
        send(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    public func respond(_ id: JSONValue, _ result: JSONValue) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    public func fail(_ id: JSONValue, code: Int, _ message: String, data: JSONValue? = nil) {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        send(["jsonrpc": "2.0", "id": id, "error": .object(error)])
    }

    /// A request to the client; the whole response object (`result` or `error`), or an error object when the
    /// connection closed first.
    public func request(_ method: String, _ params: JSONValue) async -> JSONValue {
        let id: String = lock.withLock { nextID += 1; return "kk-\(nextID)" }
        return await withCheckedContinuation { cont in
            let gone = lock.withLock { () -> Bool in
                if closed { return true }
                pending[id] = cont
                return false
            }
            if gone { cont.resume(returning: ["error": ["code": -32800, "message": "The connection closed."]]) }
            else { send(["jsonrpc": "2.0", "id": .string(id), "method": .string(method), "params": params]) }
        }
    }

    /// A response from the client to one of our requests; false when it answers none.
    @discardableResult
    public func deliver(_ response: JSONValue) -> Bool {
        guard case .string(let id)? = response["id"] else { return false }
        guard let cont = lock.withLock({ pending.removeValue(forKey: id) }) else { return false }
        cont.resume(returning: response)
        return true
    }

    /// The client went away: every request waiting for it ends.
    public func close() {
        let waiting = lock.withLock { () -> [CheckedContinuation<JSONValue, Never>] in
            closed = true
            defer { pending = [:] }
            return Array(pending.values)
        }
        for c in waiting { c.resume(returning: ["error": ["code": -32800, "message": "The connection closed."]]) }
    }
}

/// `KURTKODE_ACP_LOG`: every message in and out, a JSON line each, with env and header values blanked (an editor's
/// MCP servers carry credentials there).
public final class ACPLog: @unchecked Sendable {
    public enum Direction: String { case `in`, out }
    private let lock = NSLock()
    private let handle: FileHandle

    public init?(path: String) {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return nil }
        h.seekToEndOfFile()
        handle = h
    }

    public func record(_ direction: Direction, _ message: JSONValue) {
        let line: JSONValue = ["t": .number((Date().timeIntervalSince1970 * 1000).rounded() / 1000), "dir": .string(direction.rawValue),
                               "msg": Self.redacted(message)]
        lock.withLock { handle.write(Data((ACPJSON.serialize(line) + "\n").utf8)) }
    }

    /// `env` and `headers` values replaced: `[{name, value}]` lists and plain objects both.
    static func redacted(_ v: JSONValue, under key: String? = nil) -> JSONValue {
        let secret = key == "env" || key == "headers"
        switch v {
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, x) in o {
                if secret, k == "value" || !(x.isObjectOrArray) { out[k] = k == "name" ? x : "•••" }
                else { out[k] = redacted(x, under: secret ? key : k) }
            }
            return .object(out)
        case .array(let a): return .array(a.map { redacted($0, under: key) })
        default: return secret ? "•••" : v
        }
    }
}

/// JSON for the wire: integers without a fraction (ids, versions, line numbers), no newlines inside a message.
public enum ACPJSON {
    public static func serialize(_ v: JSONValue) -> String {
        var out = ""
        write(v, to: &out)
        return out
    }

    static func write(_ v: JSONValue, to out: inout String) {
        switch v {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 9_007_199_254_740_992 { out += String(Int64(n)) }
            else if n.isFinite { out += String(n) } else { out += "null" }
        case .string(let s): string(s, to: &out)
        case .array(let a):
            out += "["
            for (i, x) in a.enumerated() { if i > 0 { out += "," }; write(x, to: &out) }
            out += "]"
        case .object(let o):
            out += "{"
            for (i, k) in o.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                string(k, to: &out)
                out += ":"
                write(o[k]!, to: &out)
            }
            out += "}"
        }
    }

    static func string(_ s: String, to out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        out += "\""
    }

    public static func parse(_ line: String) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
    }
}

extension JSONValue {
    /// A member of an object.
    public subscript(acp key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    subscript(_ key: String) -> JSONValue? { self[acp: key] }

    var text: String? { if case .string(let s) = self { return s }; return nil }
    var number: Double? { if case .number(let n) = self { return n }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var array: [JSONValue]? { arrayValue }
    var isObjectOrArray: Bool {
        switch self { case .object, .array: true; default: false }
    }
}
