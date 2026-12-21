/// Modifier keys, independent of Carbon/AppKit so parsing is testable.
public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let option  = Modifiers(rawValue: 1 << 0)
    public static let control = Modifiers(rawValue: 1 << 1)
    public static let shift   = Modifiers(rawValue: 1 << 2)
    public static let command = Modifiers(rawValue: 1 << 3)
}

/// A key plus modifiers, parsed from penrose-style strings like `"A-S-j"` or `"alt-shift-return"`.
///
/// Modifier prefixes (case-sensitive single letters or case-insensitive names):
/// - `A`, `M`, `alt`, `opt`, `option` — Option
/// - `C`, `ctrl`, `control` — Control
/// - `S`, `shift` — Shift
/// - `D`, `cmd`, `command` — Command
///
/// The final component is the key, e.g. `j`, `1`, `return`, `space`, `tab`, `left`, `f5`, `comma`.
public struct KeyChord: Hashable, Sendable, CustomStringConvertible {
    public var modifiers: Modifiers
    public var key: String
    public var keyCode: UInt32

    public init(modifiers: Modifiers, key: String) throws {
        let k = key.lowercased()
        guard let code = KeyCodes.table[k] else { throw KeyChordError.unknownKey(key) }
        self.modifiers = modifiers; self.key = k; self.keyCode = code
    }

    public init(_ s: String) throws {
        // Allow "-" itself as the key: "A--" means alt + minus.
        var parts = s.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if s.hasSuffix("--") { parts.removeLast(2); parts.append("minus") }
        guard let key = parts.popLast(), !key.isEmpty else { throw KeyChordError.empty(s) }
        var mods: Modifiers = []
        for p in parts {
            switch p {
            case "A", "M": mods.insert(.option)
            case "C": mods.insert(.control)
            case "S": mods.insert(.shift)
            case "D": mods.insert(.command)
            default:
                switch p.lowercased() {
                case "alt", "opt", "option", "meta": mods.insert(.option)
                case "ctrl", "control": mods.insert(.control)
                case "shift": mods.insert(.shift)
                case "cmd", "command", "super": mods.insert(.command)
                default: throw KeyChordError.unknownModifier(p, in: s)
                }
            }
        }
        try self.init(modifiers: mods, key: key)
    }

    public var description: String {
        var s = ""
        if modifiers.contains(.control) { s += "C-" }
        if modifiers.contains(.option) { s += "A-" }
        if modifiers.contains(.command) { s += "D-" }
        if modifiers.contains(.shift) { s += "S-" }
        return s + key
    }
}

public enum KeyChordError: Error, CustomStringConvertible, Equatable {
    case empty(String)
    case unknownKey(String)
    case unknownModifier(String, in: String)

    public var description: String {
        switch self {
        case .empty(let s): return "empty key binding '\(s)'"
        case .unknownKey(let k): return "unknown key '\(k)'"
        case .unknownModifier(let m, let s): return "unknown modifier '\(m)' in '\(s)'"
        }
    }
}

/// macOS virtual key codes (kVK_* from Carbon's Events.h), ANSI layout.
public enum KeyCodes {
    public static let table: [String: UInt32] = {
        var t: [String: UInt32] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
            "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
            "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "equal": 0x18,
            "9": 0x19, "7": 0x1A, "minus": 0x1B, "8": 0x1C, "0": 0x1D, "rightbracket": 0x1E, "o": 0x1F,
            "u": 0x20, "leftbracket": 0x21, "i": 0x22, "p": 0x23, "return": 0x24, "l": 0x25, "j": 0x26,
            "quote": 0x27, "k": 0x28, "semicolon": 0x29, "backslash": 0x2A, "comma": 0x2B, "slash": 0x2C,
            "n": 0x2D, "m": 0x2E, "period": 0x2F, "tab": 0x30, "space": 0x31, "grave": 0x32,
            "backspace": 0x33, "escape": 0x35,
            "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
            "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
            "home": 0x73, "pageup": 0x74, "delete": 0x75, "end": 0x77, "pagedown": 0x79,
            "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        ]
        // aliases
        t["enter"] = t["return"]; t["esc"] = t["escape"]; t["="] = t["equal"]
        t[","] = t["comma"]; t["."] = t["period"]; t["/"] = t["slash"]; t[";"] = t["semicolon"]
        t["'"] = t["quote"]; t["["] = t["leftbracket"]; t["]"] = t["rightbracket"]
        t["\\"] = t["backslash"]; t["`"] = t["grave"]
        return t
    }()
}
