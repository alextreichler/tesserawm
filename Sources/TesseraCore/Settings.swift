/// A window rule from the config file.
public struct RuleSpec: Equatable, Sendable {
    /// Matches the bundle id or the app name exactly.
    public var app: String?
    /// Regular expression matched against the window title.
    public var title: String?
    public var float: Bool?
    public var workspace: String?
    public var ignore: Bool = false

    public init(app: String? = nil, title: String? = nil, float: Bool? = nil, workspace: String? = nil, ignore: Bool = false) {
        self.app = app; self.title = title; self.float = float; self.workspace = workspace; self.ignore = ignore
    }
}

/// A scratchpad from the config file: a window you summon and dismiss with one key.
public struct ScratchpadSpec: Equatable, Sendable {
    public var name: String
    /// Shell command that launches it the first time it is toggled.
    public var command: String?
    /// Which new window plays the scratchpad: bundle id or app name, and/or a title regex.
    /// A window that appears within 10s of launching `command` is also taken.
    public var app: String?
    public var title: String?
    public var size = ScratchpadSize()

    public init(name: String, command: String? = nil, app: String? = nil, title: String? = nil, size: ScratchpadSize = .init()) {
        self.name = name; self.command = command; self.app = app; self.title = title; self.size = size
    }
}

/// An sRGB colour with alpha, from "#rgb", "#rrggbb" or "#rrggbbaa".
public struct Color: Equatable, Sendable, CustomStringConvertible {
    public var r, g, b, a: Double
    public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }

    public init?(hex text: String) {
        var t = Substring(text)
        if t.hasPrefix("#") { t = t.dropFirst() } else if t.hasPrefix("0x") { t = t.dropFirst(2) }
        if t.count == 3 { t = Substring(t.map { "\($0)\($0)" }.joined()) }
        guard t.count == 6 || t.count == 8, let v = UInt32(t, radix: 16) else { return nil }
        let full = t.count == 6 ? (v << 8) | 0xFF : v
        r = Double((full >> 24) & 0xFF) / 255; g = Double((full >> 16) & 0xFF) / 255
        b = Double((full >> 8) & 0xFF) / 255; a = Double(full & 0xFF) / 255
    }

    public var description: String {
        func h(_ x: Double) -> String {
            let v = Int((x * 255).rounded()); let d = Array("0123456789abcdef")
            return String([d[v / 16], d[v % 16]])
        }
        return "#" + h(r) + h(g) + h(b) + (a < 1 ? h(a) : "")
    }
}

/// Coloured outlines drawn around managed windows, in the gap just outside each one.
public struct BorderSpec: Equatable, Sendable {
    public var enabled = false
    public var width = 3.0
    /// Corner radius of the window the border hugs. macOS windows are about 10; 0 is square.
    public var radius = 10.0
    public var active = Color(hex: "#7aa2f7")!
    /// nil: no border on unfocused windows.
    public var inactive: Color? = Color(hex: "#414868")!
    /// Unfocused floating windows and scratchpads; nil means use `inactive`.
    public var floating: Color?
    public init() {}
}

/// Everything a config file can say, with defaults for what it leaves out.
public struct Settings: Sendable {
    public var mod = "alt"
    public var terminal = "open -na Terminal"
    public var workspaces: [String] = (1...9).map(String.init)
    public var gapsOuter = 8.0
    public var gapsInner = 8.0
    public var layoutCycle = ["main-left", "main-top", "monocle", "grid"]
    public var mainRatio = 0.6
    /// Width of a workspace's only tiled window, as a fraction of the screen. 1 fills it.
    public var singleWidth = 0.7
    /// Also narrow a lone window on the laptop's own screen (default: it fills it).
    public var singleOnBuiltin = false
    public var mainCount = 1
    public var mouseFollowsFocus = false
    /// Focus the window under the pointer as it moves.
    public var focusFollowsMouse = false
    public var dragToSwap = true
    public var statusBar = true
    public var keys: [(chord: KeyChord, command: Invocation)] = []
    public var rules: [RuleSpec] = []
    public var scratchpads: [ScratchpadSpec] = []
    public var borders = BorderSpec()
    /// Non-fatal problems: unknown keys, bad bindings. Reported by `tessera config check`.
    public var warnings: [String] = []

    public init() {
        keys = try! Self.expandKeys(Self.defaultKeys, mod: mod, terminal: terminal, warnings: &warnings)
    }

    public static let layoutNames = ["columns", "rows", "main-left", "main-right", "main-top", "main-bottom", "monocle", "grid", "centered"]

    public static let defaultKeys: [(String, String)] = [
        ("mod-j", "focus down"), ("mod-k", "focus up"),
        ("mod-shift-j", "swap down"), ("mod-shift-k", "swap up"),
        ("mod-return", "promote"), ("mod-shift-return", "exec $terminal"),
        ("mod-shift-q", "close"), ("mod-t", "float toggle"),
        ("mod-space", "layout next"), ("mod-shift-space", "layout prev"),
        ("mod-h", "resize shrink"), ("mod-l", "resize grow"), ("mod-equal", "resize reset"),
        ("mod-comma", "main more"), ("mod-period", "main fewer"),
        ("mod-r", "layout rotate"), ("mod-m", "layout mirror"),
        ("mod-tab", "focus back"), ("mod-shift-tab", "workspace back"),
        ("mod-rightbracket", "workspace next"), ("mod-leftbracket", "workspace prev"),
        ("mod-e", "screen next"), ("mod-w", "screen prev"),
        ("mod-shift-e", "move-to-screen next --follow"), ("mod-shift-w", "move-to-screen prev --follow"),
        ("mod-shift-r", "reload"), ("mod-ctrl-shift-q", "quit"),
        ("ctrl-1..9", "workspace $1"), ("ctrl-shift-1..9", "move-to-workspace $1"),
    ]

    /// Build a fresh layout stack for one workspace.
    public func makeLayouts() -> LayoutStack {
        let ids = layoutCycle.isEmpty ? ["main-left"] : layoutCycle
        return LayoutStack(ids.map { Self.layout(named: $0, self)! }, ids: ids)
    }

    static func layout(named n: String, _ s: Settings) -> (any Layout)? {
        let base: any Layout
        switch n {
        case "main-left": base = MainAndStack(position: .left, mainCount: s.mainCount, ratio: s.mainRatio)
        case "main-right": base = MainAndStack(position: .right, mainCount: s.mainCount, ratio: s.mainRatio)
        case "main-top": base = MainAndStack(position: .top, mainCount: s.mainCount, ratio: s.mainRatio)
        case "main-bottom": base = MainAndStack(position: .bottom, mainCount: s.mainCount, ratio: s.mainRatio)
        case "monocle": return Monocle().gaps(outer: s.gapsOuter, inner: 0)
        case "grid": base = Grid()
        case "columns": base = Columns()
        case "rows": base = Rows()
        case "centered": base = CenteredMain(ratio: s.mainRatio)
        default: return nil
        }
        return base.gaps(outer: s.gapsOuter, inner: s.gapsInner)
    }

    // MARK: Parsing

    public static func parse(_ text: String) throws -> Settings {
        let doc = try TOML.parse(text)
        var s = Settings()
        s.warnings = []
        var w: [String] = []

        func get<T>(_ t: [String: TOMLValue], _ k: String, _ path: String, _ f: (TOMLValue) -> T?) -> T? {
            guard let v = t[k] else { return nil }
            guard let x = f(v) else { w.append("\(path)\(k): expected \(T.self), found \(v.typeName)"); return nil }
            return x
        }
        func unknown(_ t: [String: TOMLValue], _ known: Set<String>, _ path: String) {
            for k in t.keys.sorted() where !known.contains(k) { w.append("unknown setting '\(path)\(k)'") }
        }

        unknown(doc, ["mod", "terminal", "workspaces", "mouse-follows-focus", "focus-follows-mouse", "drag-to-swap", "status-bar",
                      "default-keys", "gaps", "layout", "keys", "rules", "scratchpads", "borders"], "")
        if let v = get(doc, "mod", "", { $0.string }) { s.mod = v }
        if let v = get(doc, "terminal", "", { $0.string }) { s.terminal = v }
        if let v = get(doc, "workspaces", "", { $0.array?.compactMap { $0.string ?? $0.int.map(String.init) } }) {
            if v.isEmpty { w.append("workspaces: need at least one") }
            else if Set(v).count != v.count { w.append("workspaces: names must be unique") }
            else { s.workspaces = v }
        }
        if let v = get(doc, "mouse-follows-focus", "", { $0.bool }) { s.mouseFollowsFocus = v }
        if let v = get(doc, "focus-follows-mouse", "", { $0.bool }) { s.focusFollowsMouse = v }
        if let v = get(doc, "drag-to-swap", "", { $0.bool }) { s.dragToSwap = v }
        if let v = get(doc, "status-bar", "", { $0.bool }) { s.statusBar = v }

        if let g = get(doc, "gaps", "", { $0.table }) {
            unknown(g, ["outer", "inner"], "gaps.")
            if let v = get(g, "outer", "gaps.", { $0.double }) { s.gapsOuter = max(0, v) }
            if let v = get(g, "inner", "gaps.", { $0.double }) { s.gapsInner = max(0, v) }
        }
        if let l = get(doc, "layout", "", { $0.table }) {
            unknown(l, ["cycle", "main-ratio", "main-count", "single-window-width", "single-window-on-laptop"], "layout.")
            if let v = get(l, "cycle", "layout.", { $0.array?.compactMap(\.string) }) {
                let bad = v.filter { !layoutNames.contains($0) }
                if !bad.isEmpty { w.append("layout.cycle: unknown layout(s) \(bad.joined(separator: ", ")); known: \(layoutNames.joined(separator: ", "))") }
                let good = v.filter { layoutNames.contains($0) }
                if !good.isEmpty { s.layoutCycle = good }
            }
            if let v = get(l, "main-ratio", "layout.", { $0.double }) { s.mainRatio = min(0.95, max(0.05, v)) }
            if let v = get(l, "single-window-width", "layout.", { $0.double }) {
                if v <= 0 || v > 1 { w.append("layout.single-window-width: must be above 0 and at most 1 (1 fills the screen)") }
                else { s.singleWidth = max(0.1, v) }
            }
            if let v = get(l, "single-window-on-laptop", "layout.", { $0.bool }) { s.singleOnBuiltin = v }
            if let v = get(l, "main-count", "layout.", { $0.int }) { s.mainCount = max(0, v) }
        }

        // Keys: defaults (unless default-keys = false), then the file's bindings on top.
        var bindings: [(String, String)] = (get(doc, "default-keys", "", { $0.bool }) ?? true) ? defaultKeys : []
        if let k = get(doc, "keys", "", { $0.table }) {
            for key in k.keys.sorted() {
                guard let cmd = k[key]?.string else { w.append("keys.\(key): command must be a string"); continue }
                bindings.append((key, cmd))
            }
        }
        s.keys = try expandKeys(bindings, mod: s.mod, terminal: s.terminal, warnings: &w)

        if let rules = doc["rules"] {
            guard let arr = rules.array else { throw TOMLError(line: 0, message: "rules must be written as [[rules]] tables") }
            for (i, r) in arr.enumerated() {
                guard let t = r.table else { continue }
                let p = "rules[\(i)]."
                unknown(t, ["app", "title", "float", "workspace", "ignore"], p)
                var rule = RuleSpec()
                rule.app = get(t, "app", p, { $0.string })
                rule.title = get(t, "title", p, { $0.string })
                rule.float = get(t, "float", p, { $0.bool })
                rule.workspace = get(t, "workspace", p, { $0.string ?? $0.int.map(String.init) })
                rule.ignore = get(t, "ignore", p, { $0.bool }) ?? false
                if rule.app == nil && rule.title == nil { w.append("\(p): needs app or title to match on"); continue }
                if let ws = rule.workspace, !s.workspaces.contains(ws) { w.append("\(p)workspace: no workspace '\(ws)'") }
                s.rules.append(rule)
            }
        }
        if let pads = get(doc, "scratchpads", "", { $0.table }) {
            for name in pads.keys.sorted() {
                let p = "scratchpads.\(name)."
                guard let t = pads[name]?.table else { w.append("scratchpads.\(name): must be a table, e.g. [scratchpads.\(name)]"); continue }
                unknown(t, ["command", "app", "title", "width", "height"], p)
                var sp = ScratchpadSpec(name: name)
                sp.command = get(t, "command", p, { $0.string })
                sp.app = get(t, "app", p, { $0.string })
                sp.title = get(t, "title", p, { $0.string })
                sp.size = ScratchpadSize(width: get(t, "width", p, { $0.double }) ?? 0.6,
                                         height: get(t, "height", p, { $0.double }) ?? 0.6)
                if sp.command == nil && sp.app == nil && sp.title == nil {
                    w.append("scratchpads.\(name): needs a command, or app/title to find its window")
                }
                if name == "claim" || name == "release" { w.append("scratchpads.\(name): '\(name)' is reserved, pick another name"); continue }
                s.scratchpads.append(sp)
            }
        }

        if let b = get(doc, "borders", "", { $0.table }) {
            let p = "borders."
            unknown(b, ["enabled", "width", "radius", "active-color", "inactive-color", "floating-color"], p)
            s.borders.enabled = get(b, "enabled", p, { $0.bool }) ?? true
            if let v = get(b, "width", p, { $0.double }) { s.borders.width = min(32, max(0.5, v)) }
            if let v = get(b, "radius", p, { $0.double }) { s.borders.radius = min(64, max(0, v)) }
            func color(_ k: String) -> Color?? {
                guard let text = get(b, k, p, { $0.string }) else { return .none }
                if text == "none" || text == "transparent" { return .some(nil) }
                guard let c = Color(hex: text) else { w.append("\(p)\(k): '\(text)' is not a colour; use \"#rrggbb\", \"#rrggbbaa\" or \"none\""); return .none }
                return .some(c)
            }
            if case .some(let c) = color("active-color") { s.borders.active = c ?? Color(r: 0, g: 0, b: 0, a: 0) }
            if case .some(let c) = color("inactive-color") { s.borders.inactive = c }
            if case .some(let c) = color("floating-color") { s.borders.floating = c }
        }

        s.warnings = w
        return s
    }

    /// Expand `mod`, `$terminal` and ranges like `mod-1..9` → `workspace $1`.
    /// Later bindings for the same chord replace earlier ones; `none` removes a binding.
    static func expandKeys(_ bindings: [(String, String)], mod: String, terminal: String,
                           warnings w: inout [String]) throws -> [(chord: KeyChord, command: Invocation)] {
        var order: [String] = []
        var byChord: [String: (KeyChord, Invocation?)] = [:]
        for (spec, command) in bindings {
            var parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.first == "mod" { parts.replaceSubrange(0...0, with: mod.split(separator: "-").map(String.init)) }
            let last = parts.removeLast()
            var keys: [(String, String?)] = [(last, nil)]
            if let r = last.range(of: ".."), let a = Int(last[..<r.lowerBound]), let b = Int(last[r.upperBound...]), a <= b, b <= 9, a >= 0 {
                keys = (a...b).map { (String($0), String($0)) }
            }
            for (key, n) in keys {
                let chordText = (parts + [key]).joined(separator: "-")
                var text = command.replacingAll("$terminal", with: terminal)
                if let n { text = text.replacingAll("$1", with: n) }
                do {
                    let chord = try KeyChord(chordText)
                    let inv = try Invocation(parsing: text)
                    let id = chord.description
                    if byChord[id] == nil { order.append(id) }
                    byChord[id] = (chord, inv.command == .none ? nil : inv)
                } catch {
                    w.append("keys.\(spec): \(error)")
                }
            }
        }
        return order.compactMap { id in
            guard let (c, inv) = byChord[id], let inv else { return nil }
            return (c, inv)
        }
    }

    /// A commented starter file, written by `tessera config init`.
    public static let template = #"""
    # Tessera config. Reloads automatically when saved (or run `tessera reload`).
    # Anything left out uses the default. Check it with `tessera config check`.

    mod = "alt"                       # what "mod" means below: alt, ctrl, cmd, shift, or combos like "ctrl-alt"
    terminal = "open -na Terminal"    # used by "exec $terminal"
    workspaces = ["1", "2", "3", "4", "5", "6", "7", "8", "9"]
    mouse-follows-focus = false       # move the pointer to the window you focus with the keyboard
    focus-follows-mouse = false       # focus the window under the pointer
    drag-to-swap = true               # drag a tiled window onto another to swap them
    status-bar = true
    default-keys = true               # set false to start from an empty keymap

    [gaps]
    outer = 8
    inner = 8

    [layout]
    # Layouts each workspace cycles through with `layout next`.
    # columns, rows, main-left, main-right, main-top, main-bottom, monocle, grid, centered
    cycle = ["main-left", "main-top", "monocle", "grid"]
    main-ratio = 0.6
    # A workspace's only window gets this share of the screen's width, centred
    # (0.7 = 15% empty on each side). 1 fills the screen.
    single-window-width = 0.7         # on external displays; the laptop screen is filled
    single-window-on-laptop = false   # true: narrow it on the built-in screen too
    main-count = 1

    # Keys: "modifiers-key" = "command". These add to / override the defaults.
    # Modifiers: mod, alt, ctrl, shift, cmd. A range like mod-1..9 binds nine keys; $1 is the number.
    # Run `tessera commands` to list every command. Use "none" to unbind a default.
    [keys]
    # "mod-shift-b" = "exec open -a Safari"
    # "mod-f"       = "layout monocle"
    # "mod-m"       = "none"
    # Workspaces default to ctrl-1..9 (view) and ctrl-shift-1..9 (move a window there).
    # If macOS's "Switch to Desktop N" shortcuts are on, turn them off in System Settings →
    # Keyboard → Keyboard Shortcuts → Mission Control, or rebind here, e.g.:
    # "mod-1..9" = "workspace $1"

    # Rules apply to new windows. First match wins. `app` is a bundle id or app name;
    # `title` is a regular expression.
    [[rules]]
    app = "com.apple.systempreferences"
    float = true

    [[rules]]
    title = "(Settings|Preferences)$"
    float = true

    # [[rules]]
    # app = "Slack"
    # workspace = "9"

    # Borders: a coloured outline in the gap around each window, brightest on the focused one.
    # Colours are "#rrggbb" or "#rrggbbaa"; "none" draws nothing. Keep gaps.inner at least
    # twice the width so neighbouring borders do not overlap.
    [borders]
    enabled = false
    width = 3
    radius = 10                       # match the window's corners; 0 for square
    active-color = "#7aa2f7"
    inactive-color = "#414868"        # "none" to outline only the focused window
    # floating-color = "#e0af68"      # unfocused floating windows and scratchpads

    # Scratchpads: a window you summon centred on any workspace and dismiss with one key.
    # `command` launches it the first time; the new window (or one matching app/title)
    # becomes the scratchpad. Bind it in [keys]: "mod-grave" = "scratchpad term".
    # [scratchpads.term]
    # command = "open -na Terminal"
    # app = "com.apple.Terminal"
    # width = 0.6                     # fraction of the screen
    # height = 0.6
    #
    # [scratchpads.notes]
    # command = "open -a Notes"
    # app = "Notes"
    """#
}

extension String {
    func replacingAll(_ a: String, with b: String) -> String {
        guard !a.isEmpty else { return self }
        var out = ""
        var rest = Substring(self)
        while let r = rest.range(of: a) {
            out += rest[..<r.lowerBound]; out += b
            rest = rest[r.upperBound...]
        }
        return out + rest
    }
}

private extension Substring {
    func range(of needle: String) -> Range<Substring.Index>? {
        guard !needle.isEmpty, count >= needle.count else { return nil }
        var i = startIndex
        while i < endIndex {
            if self[i...].hasPrefix(needle) { return i..<index(i, offsetBy: needle.count) }
            i = index(after: i)
        }
        return nil
    }
}

private extension String {
    func range(of needle: String) -> Range<String.Index>? {
        Substring(self).range(of: needle)
    }
}
