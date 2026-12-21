/// Edits a TOML document in place, for the settings window: change one value, or replace
/// the bindings of a table, while keeping every comment and every line it does not touch.
public enum TOMLEditor {
    /// A TOML literal for a value.
    public static func literal(_ v: TOMLValue) -> String {
        switch v {
        case .string(let s): return quote(s)
        case .int(let i): return String(i)
        case .double(let d):
            if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
            return String((d * 1000).rounded() / 1000)
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(literal).joined(separator: ", ") + "]"
        case .table(let t): return "{ " + t.keys.sorted().map { "\(bareOrQuoted($0)) = \(literal(t[$0]!))" }.joined(separator: ", ") + " }"
        }
    }

    /// Set `key` in `[table]` (nil: the top level). Replaces the existing line, keeping its
    /// trailing comment; otherwise adds the key at the end of the table, creating the table
    /// if needed.
    public static func set(_ key: String, _ value: TOMLValue, table: String?, in text: String) -> String {
        var lines = split(text)
        let range = tableRange(table, lines)
        let newLine = "\(bareOrQuoted(key)) = \(literal(value))"
        if let range {
            for i in range where keyOf(lines[i]) == key {
                lines[i] = newLine + (trailingComment(lines[i]).map { "  " + $0 } ?? "")
                return join(lines)
            }
            // After the table's last key line (so trailing comments of the table stay below).
            var at = range.lowerBound
            for i in range where keyOf(lines[i]) != nil { at = i + 1 }
            if table == nil, at == range.lowerBound {
                // A fresh top-level key: after the leading comment block.
                while at < range.upperBound, lines[at].trimmingSpaces().hasPrefix("#") { at += 1 }
            }
            lines.insert(newLine, at: at)
            return join(lines)
        }
        // No such table yet: append it.
        while let l = lines.last, l.trimmingSpaces().isEmpty { lines.removeLast() }
        lines += ["", "[\(table!)]", newLine]
        return join(lines) + "\n"
    }

    /// Remove `key` from `[table]` (so the default applies). No-op if absent.
    public static func remove(_ key: String, table: String?, in text: String) -> String {
        var lines = split(text)
        guard let range = tableRange(table, lines) else { return text }
        for i in range where keyOf(lines[i]) == key {
            lines.remove(at: i)
            return join(lines)
        }
        return text
    }

    /// Replace every key of `[table]` with `entries`, in order. Comment lines stay.
    public static func replaceTable(_ table: String, with entries: [(String, TOMLValue)], in text: String) -> String {
        var lines = split(text)
        let new = entries.map { "\(bareOrQuoted($0.0)) = \(literal($0.1))" }
        guard let range = tableRange(table, lines) else {
            guard !new.isEmpty else { return text }
            while let l = lines.last, l.trimmingSpaces().isEmpty { lines.removeLast() }
            lines += ["", "[\(table)]"] + new
            return join(lines) + "\n"
        }
        var kept: [String] = []
        var firstKey: Int?
        for i in range {
            if keyOf(lines[i]) != nil { if firstKey == nil { firstKey = kept.count }; continue }
            kept.append(lines[i])
        }
        // Put the keys where the first one was, else right after the header.
        var at = firstKey ?? 0
        if firstKey == nil { while at < kept.count, kept[at].trimmingSpaces().hasPrefix("#") { at += 1 } }
        kept.insert(contentsOf: new, at: at)
        lines.replaceSubrange(range, with: kept)
        return join(lines)
    }

    // MARK: - Helpers

    static func split(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
    static func join(_ lines: [String]) -> String { lines.joined(separator: "\n") }

    /// Lines belonging to a table, after its header (nil table: before the first header).
    static func tableRange(_ table: String?, _ lines: [String]) -> Range<Int>? {
        var start: Int?
        if table == nil { start = 0 }
        for (i, raw) in lines.enumerated() {
            let l = raw.trimmingSpaces()
            guard l.hasPrefix("[") else { continue }
            if let s = start { return s..<i }
            let name = l.hasPrefix("[[") ? nil : headerName(l)
            if name == table { start = i + 1 }
        }
        return start.map { $0..<lines.count }
    }

    static func headerName(_ l: String) -> String? {
        guard let close = l.firstIndex(of: "]") else { return nil }
        return String(l[l.index(after: l.startIndex)..<close]).trimmingSpaces()
    }

    /// The key a `key = value` line sets (bare or quoted), or nil for anything else.
    static func keyOf(_ raw: String) -> String? {
        let l = raw.trimmingSpaces()
        guard let first = l.first, first != "#", first != "[" else { return nil }
        if first == "\"" || first == "'" {
            var k = ""
            var i = l.index(after: l.startIndex)
            while i < l.endIndex, l[i] != first {
                if l[i] == "\\", first == "\"", l.index(after: i) < l.endIndex { i = l.index(after: i) }
                k.append(l[i]); i = l.index(after: i)
            }
            guard i < l.endIndex else { return nil }
            let rest = l[l.index(after: i)...].drop { $0 == " " || $0 == "\t" }
            return rest.first == "=" ? k : nil
        }
        guard let eq = l.firstIndex(of: "=") else { return nil }
        let k = String(l[..<eq]).trimmingSpaces()
        return k.isEmpty || k.contains(" ") ? nil : k
    }

    /// `# ...` after a value, outside any string.
    static func trailingComment(_ l: String) -> String? {
        var quote: Character?
        var prev: Character = " "
        for (n, c) in l.enumerated() {
            if let q = quote {
                if c == q && !(q == "\"" && prev == "\\") { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "#" {
                return String(l.dropFirst(n))
            }
            prev = c
        }
        return nil
    }

    static func bareOrQuoted(_ k: String) -> String {
        let ok = !k.isEmpty && k.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } && k.allSatisfy(\.isASCII)
        return ok ? k : quote(k)
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for c in s {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default: out.append(c)
            }
        }
        return out + "\""
    }
}
