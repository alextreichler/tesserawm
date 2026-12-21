/// A small, dependency-free TOML parser covering what a config file needs:
/// tables, arrays of tables, dotted and quoted keys, strings (basic, literal, multi-line
/// basic), integers, floats, booleans, arrays and inline tables. Dates are not supported.
public indirect enum TOMLValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var double: Double? {
        switch self { case .double(let d): return d; case .int(let i): return Double(i); default: return nil }
    }
    public var int: Int? { if case .int(let i) = self { return i }; return nil }
    public var array: [TOMLValue]? { if case .array(let a) = self { return a }; return nil }
    public var table: [String: TOMLValue]? { if case .table(let t) = self { return t }; return nil }

    var typeName: String {
        switch self {
        case .string: return "string"; case .int: return "integer"; case .double: return "float"
        case .bool: return "boolean"; case .array: return "array"; case .table: return "table"
        }
    }
}

public struct TOMLError: Error, Equatable, CustomStringConvertible {
    public let line: Int
    public let message: String
    public var description: String { "line \(line): \(message)" }
}

public enum TOML {
    public static func parse(_ text: String) throws -> [String: TOMLValue] {
        var p = Parser(Array(text.unicodeScalars))
        return try p.document()
    }
}

private struct Parser {
    let s: [Unicode.Scalar]
    var i = 0
    var line = 1
    var root: [String: TOMLValue] = [:]
    var current: [String] = []
    /// Tables created by a header, to reject `[a]` appearing twice.
    var defined: Set<[String]> = []

    init(_ s: [Unicode.Scalar]) { self.s = s }

    func fail(_ m: String) -> TOMLError { TOMLError(line: line, message: m) }
    var atEnd: Bool { i >= s.count }
    var peek: Unicode.Scalar? { i < s.count ? s[i] : nil }
    func peek(_ k: Int) -> Unicode.Scalar? { i + k < s.count ? s[i + k] : nil }

    mutating func advance() { if s[i] == "\n" { line += 1 }; i += 1 }

    mutating func skipSpaces() { while let c = peek, c == " " || c == "\t" { advance() } }

    /// Spaces, newlines and comments.
    mutating func skipBlank() {
        while let c = peek {
            if c == " " || c == "\t" || c == "\n" || c == "\r" { advance() }
            else if c == "#" { skipComment() }
            else { break }
        }
    }

    mutating func skipComment() { while let c = peek, c != "\n" { advance() } }

    /// After a statement only a comment may follow on the same line.
    mutating func endOfLine() throws {
        skipSpaces()
        if peek == "#" { skipComment() }
        if peek == "\r" { advance() }
        guard atEnd || peek == "\n" else { throw fail("expected end of line, found '\(peek!)'") }
    }

    mutating func document() throws -> [String: TOMLValue] {
        while true {
            skipBlank()
            guard let c = peek else { break }
            if c == "[" {
                advance()
                let isArray = peek == "["
                if isArray { advance() }
                skipSpaces()
                let path = try keyPath()
                skipSpaces()
                guard peek == "]" else { throw fail("expected ']'") }
                advance()
                if isArray { guard peek == "]" else { throw fail("expected ']]'") }; advance() }
                try endOfLine()
                if isArray {
                    try Self.appendTable(&root, path[...], line: line)
                } else {
                    guard !defined.contains(path) else { throw fail("table [\(path.joined(separator: "."))] defined twice") }
                    defined.insert(path)
                    try Self.ensureTable(&root, path[...], line: line)
                }
                current = path
            } else {
                let path = try keyPath()
                skipSpaces()
                guard peek == "=" else { throw fail("expected '=' after key '\(path.joined(separator: "."))'") }
                advance()
                skipSpaces()
                let v = try value()
                try Self.set(&root, (current + path)[...], v, line: line)
                try endOfLine()
            }
        }
        return root
    }

    // MARK: Keys

    mutating func keyPath() throws -> [String] {
        var parts = [try key()]
        while true {
            skipSpaces()
            guard peek == "." else { break }
            advance(); skipSpaces()
            parts.append(try key())
        }
        return parts
    }

    mutating func key() throws -> String {
        guard let c = peek else { throw fail("expected a key") }
        if c == "\"" { return try basicString() }
        if c == "'" { return try literalString() }
        var out = String.UnicodeScalarView()
        while let c = peek, isBare(c) { out.append(c); advance() }
        guard !out.isEmpty else { throw fail("invalid character '\(c)' in key") }
        return String(out)
    }

    func isBare(_ c: Unicode.Scalar) -> Bool {
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "_" || c == "-"
    }

    // MARK: Values

    mutating func value() throws -> TOMLValue {
        guard let c = peek else { throw fail("expected a value") }
        switch c {
        case "\"":
            if peek(1) == "\"" && peek(2) == "\"" { return .string(try multilineBasicString()) }
            return .string(try basicString())
        case "'": return .string(try literalString())
        case "[": return try arrayValue()
        case "{": return try inlineTable()
        case "t", "f": return try boolValue()
        default: return try number()
        }
    }

    mutating func boolValue() throws -> TOMLValue {
        if match("true") { return .bool(true) }
        if match("false") { return .bool(false) }
        throw fail("invalid value")
    }

    mutating func match(_ word: String) -> Bool {
        let w = Array(word.unicodeScalars)
        guard i + w.count <= s.count, Array(s[i..<(i + w.count)]) == w else { return false }
        if let n = peek(w.count), isBare(n) { return false }
        i += w.count
        return true
    }

    mutating func number() throws -> TOMLValue {
        var raw = String.UnicodeScalarView()
        while let c = peek, isBare(c) || c == "." || c == "+" { raw.append(c); advance() }
        let text = String(raw).replacingUnderscores()
        if text == "inf" || text == "+inf" { return .double(.infinity) }
        if text == "-inf" { return .double(-.infinity) }
        if text.hasPrefix("0x"), let v = Int(text.dropFirst(2), radix: 16) { return .int(v) }
        if let v = Int(text) { return .int(v) }
        if let v = Double(text), text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) { return .double(v) }
        throw fail(text.isEmpty ? "expected a value" : "invalid value '\(text)' (strings need quotes)")
    }

    mutating func arrayValue() throws -> TOMLValue {
        advance() // [
        var items: [TOMLValue] = []
        while true {
            skipBlank()
            if peek == "]" { advance(); return .array(items) }
            items.append(try value())
            skipBlank()
            if peek == "," { advance(); continue }
            if peek == "]" { advance(); return .array(items) }
            throw fail("expected ',' or ']' in array")
        }
    }

    mutating func inlineTable() throws -> TOMLValue {
        advance() // {
        var t: [String: TOMLValue] = [:]
        skipSpaces()
        if peek == "}" { advance(); return .table(t) }
        while true {
            skipSpaces()
            let path = try keyPath()
            skipSpaces()
            guard peek == "=" else { throw fail("expected '=' in inline table") }
            advance(); skipSpaces()
            try Self.set(&t, path[...], try value(), line: line)
            skipSpaces()
            if peek == "," { advance(); continue }
            if peek == "}" { advance(); return .table(t) }
            throw fail("expected ',' or '}' in inline table")
        }
    }

    // MARK: Strings

    mutating func basicString() throws -> String {
        advance() // "
        var out = String.UnicodeScalarView()
        while true {
            guard let c = peek, c != "\n" else { throw fail("unterminated string") }
            advance()
            if c == "\"" { return String(out) }
            if c == "\\" { out.append(try escape()) } else { out.append(c) }
        }
    }

    mutating func multilineBasicString() throws -> String {
        i += 3
        if peek == "\n" { advance() } // a newline right after the opening quotes is trimmed
        var out = String.UnicodeScalarView()
        while true {
            guard let c = peek else { throw fail("unterminated string") }
            if c == "\"" && peek(1) == "\"" && peek(2) == "\"" { i += 3; return String(out) }
            advance()
            if c == "\\" {
                if peek == "\n" { skipBlank(); continue } // line-ending backslash
                out.append(try escape())
            } else { out.append(c) }
        }
    }

    mutating func escape() throws -> Unicode.Scalar {
        guard let e = peek else { throw fail("unterminated escape") }
        advance()
        switch e {
        case "n": return "\n"; case "t": return "\t"; case "r": return "\r"
        case "\\": return "\\"; case "\"": return "\""; case "b": return "\u{08}"; case "f": return "\u{0C}"
        case "u", "U":
            let n = e == "u" ? 4 : 8
            guard i + n <= s.count else { throw fail("bad unicode escape") }
            let hex = String(String.UnicodeScalarView(s[i..<(i + n)]))
            guard let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) else { throw fail("bad unicode escape") }
            i += n
            return sc
        default: throw fail("unknown escape '\\\(e)'")
        }
    }

    mutating func literalString() throws -> String {
        advance() // '
        var out = String.UnicodeScalarView()
        while true {
            guard let c = peek, c != "\n" else { throw fail("unterminated string") }
            advance()
            if c == "'" { return String(out) }
            out.append(c)
        }
    }

    // MARK: Tree building

    static func set(_ t: inout [String: TOMLValue], _ path: ArraySlice<String>, _ v: TOMLValue, line: Int) throws {
        let k = path.first!
        if path.count == 1 {
            guard t[k] == nil else { throw TOMLError(line: line, message: "duplicate key '\(k)'") }
            t[k] = v
            return
        }
        try descend(&t, k, line: line) { try set(&$0, path.dropFirst(), v, line: line) }
    }

    static func ensureTable(_ t: inout [String: TOMLValue], _ path: ArraySlice<String>, line: Int) throws {
        guard let k = path.first else { return }
        try descend(&t, k, line: line) { try ensureTable(&$0, path.dropFirst(), line: line) }
    }

    static func appendTable(_ t: inout [String: TOMLValue], _ path: ArraySlice<String>, line: Int) throws {
        let k = path.first!
        if path.count == 1 {
            switch t[k] {
            case nil: t[k] = .array([.table([:])])
            case .array(var a)?: a.append(.table([:])); t[k] = .array(a)
            default: throw TOMLError(line: line, message: "'\(k)' is not an array of tables")
            }
            return
        }
        try descend(&t, k, line: line) { try appendTable(&$0, path.dropFirst(), line: line) }
    }

    /// Step into table `k` (creating it), or into the last table of array `k`.
    static func descend(_ t: inout [String: TOMLValue], _ k: String, line: Int,
                        _ f: (inout [String: TOMLValue]) throws -> Void) throws {
        switch t[k] {
        case nil:
            var c: [String: TOMLValue] = [:]; try f(&c); t[k] = .table(c)
        case .table(var c)?:
            try f(&c); t[k] = .table(c)
        case .array(var a)? where a.last?.table != nil:
            var c = a[a.count - 1].table!; try f(&c); a[a.count - 1] = .table(c); t[k] = .array(a)
        default:
            throw TOMLError(line: line, message: "'\(k)' is already a value, not a table")
        }
    }
}

private extension String {
    func replacingUnderscores() -> String { String(unicodeScalars.filter { $0 != "_" }) }
}
