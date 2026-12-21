import AppKit
import TesseraCore

/// A Swift key binding action. Runs on the main thread; the WM refreshes once afterwards.
public typealias Action = (WindowManager) -> Void

/// What to do with a new window.
public enum ManageDecision: Equatable, Sendable {
    case tile
    case float
    case ignore
    case tileOn(String)
    case floatOn(String)
}

/// A manage rule. `app` matches the bundle id or app name exactly; `title` is a regex.
public struct Rule {
    public var app: String?
    public var title: NSRegularExpression?
    public var decision: ManageDecision

    public init(app: String? = nil, title: String? = nil, _ decision: ManageDecision) {
        self.app = app
        self.title = title.flatMap { try? NSRegularExpression(pattern: $0) }
        self.decision = decision
    }

    func matches(_ w: WindowInfo) -> Bool {
        if let a = app, a != w.bundleID, a != w.appName { return false }
        if let re = title {
            let t = w.title as NSString
            if re.firstMatch(in: w.title, range: NSRange(location: 0, length: t.length)) == nil { return false }
        }
        return app != nil || title != nil
    }
}

public struct Config {
    public var tags: [String]
    /// Called once per workspace so each gets independent layout state.
    public var layouts: () -> LayoutStack
    /// Bindings in the command language (what the config file produces).
    public var bindings: [(chord: KeyChord, command: Invocation)]
    /// Extra bindings as Swift closures, for configs written in code: `"A-g": { wm in ... }`.
    public var keys: [String: Action]
    /// First match wins.
    public var rules: [Rule]
    /// Runs after `rules`; return nil to keep the rules' decision.
    public var manageHook: ((WindowInfo) -> ManageDecision?)?
    /// Runs after every refresh (cheap: refreshes are coalesced).
    public var refreshHook: Action?
    public var startupHook: Action?
    /// Warp the pointer to the centre of a window when focus moves by keyboard or command.
    public var mouseFollowsFocus: Bool
    public var statusBar: Bool
    /// Swap two tiled windows by dragging one onto the other.
    public var dragToSwap: Bool
    /// Scratchpads: summon-and-dismiss windows, toggled with `scratchpad <name>`.
    public var scratchpads: [Scratchpad] = []
    /// Coloured outlines around windows.
    public var borders = BorderSpec()
    /// Focus the window under the pointer.
    public var focusFollowsMouse = false
    /// Share of the screen's width for a workspace's only window (1 = fill), on external
    /// displays; on the laptop screen too if `singleWindowOnLaptop`.
    public var singleWindowWidth = 1.0
    public var singleWindowOnLaptop = false
    /// Problems found while loading the config, shown by `tessera config check` and the menu bar.
    public var warnings: [String] = []
    /// Fingerprint of the layout settings, to tell whether a reload must rebuild layouts.
    var layoutKey: String = ""

    public init(
        tags: [String] = (1...9).map(String.init),
        layouts: @escaping () -> LayoutStack = { Settings().makeLayouts() },
        bindings: [(chord: KeyChord, command: Invocation)] = Settings().keys,
        keys: [String: Action] = [:],
        rules: [Rule] = Config.defaultRules,
        manageHook: ((WindowInfo) -> ManageDecision?)? = nil,
        refreshHook: Action? = nil,
        startupHook: Action? = nil,
        mouseFollowsFocus: Bool = false,
        statusBar: Bool = true,
        dragToSwap: Bool = true
    ) {
        self.tags = tags; self.layouts = layouts; self.bindings = bindings; self.keys = keys; self.rules = rules
        self.manageHook = manageHook; self.refreshHook = refreshHook; self.startupHook = startupHook
        self.mouseFollowsFocus = mouseFollowsFocus; self.statusBar = statusBar; self.dragToSwap = dragToSwap
    }

    /// Build from a parsed config file.
    public init(settings s: Settings) {
        self.init(tags: s.workspaces, layouts: { s.makeLayouts() }, bindings: s.keys, rules: [],
                  mouseFollowsFocus: s.mouseFollowsFocus, statusBar: s.statusBar, dragToSwap: s.dragToSwap)
        warnings = s.warnings
        for r in s.rules {
            if let t = r.title, (try? NSRegularExpression(pattern: t)) == nil {
                warnings.append("rule title '\(t)' is not a valid regular expression")
                continue
            }
            let d: ManageDecision
            if r.ignore { d = .ignore }
            else if let ws = r.workspace { d = r.float == true ? .floatOn(ws) : .tileOn(ws) }
            else { d = r.float == false ? .tile : .float }
            rules.append(Rule(app: r.app, title: r.title, d))
        }
        rules += Config.defaultRules
        for sp in s.scratchpads {
            if let t = sp.title, (try? NSRegularExpression(pattern: t)) == nil {
                warnings.append("scratchpads.\(sp.name).title '\(t)' is not a valid regular expression")
                continue
            }
            scratchpads.append(Scratchpad(sp))
        }
        borders = s.borders
        focusFollowsMouse = s.focusFollowsMouse
        singleWindowWidth = s.singleWidth
        singleWindowOnLaptop = s.singleOnBuiltin
        layoutKey = "\(s.layoutCycle)|\(s.mainRatio)|\(s.mainCount)|\(s.gapsOuter)|\(s.gapsInner)"
    }

    /// Load a config file. A missing file means defaults; a broken one throws.
    public static func load(path: String) throws -> Config {
        guard FileManager.default.fileExists(atPath: path) else { return Config(settings: Settings()) }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return Config(settings: try Settings.parse(text))
    }

    /// Where the config file lives: $TESSERA_CONFIG, else $XDG_CONFIG_HOME/tessera/tessera.toml,
    /// else ~/.config/tessera/tessera.toml.
    public static var defaultPath: String {
        let env = ProcessInfo.processInfo.environment
        if let p = env["TESSERA_CONFIG"], !p.isEmpty { return p }
        let base = env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.config")
        return base + "/tessera/tessera.toml"
    }

    /// Apps that are almost always better left floating. Applied after your own rules.
    public static let defaultRules: [Rule] = [
        Rule(app: "com.apple.systempreferences", .float),
        Rule(app: "com.apple.SystemPreferences", .float),
        Rule(app: "com.apple.calculator", .float),
        Rule(app: "com.apple.ActivityMonitor", .float),
        Rule(app: "com.apple.archiveutility", .float),
        Rule(app: "com.apple.finder", title: "^(Copy|Move|Info)", .float),
        // Screenshot tools: their pinned shots and editors float above your windows.
        Rule(app: "org.flameshot", .float),
        Rule(app: "pl.maketheweb.cleanshotx", .float),
        Rule(app: "cc.ffitch.shottr", .float),
        Rule(app: "com.apple.screenshot.launcher", .float),
    ]
}

/// A scratchpad with its window matcher compiled.
public struct Scratchpad {
    public var spec: ScratchpadSpec
    var matcher: Rule?
    public init(_ spec: ScratchpadSpec) {
        self.spec = spec
        matcher = (spec.app != nil || spec.title != nil) ? Rule(app: spec.app, title: spec.title, .float) : nil
    }
    public var name: String { spec.name }

    /// Should this new window become the scratchpad? `launched`: we just ran its command.
    func claims(_ w: WindowInfo, launched: Bool) -> Bool {
        if launched { return matcher?.matches(w) ?? true }
        return spec.title != nil && (matcher?.matches(w) ?? false)
    }
}

/// Helpers for configs written in Swift.
public enum Actions {
    /// Run a command-language string, e.g. `Actions.command("workspace 3")`.
    public static func command(_ text: String) -> Action {
        let inv = try! Invocation(parsing: text)
        return { wm in _ = try? wm.perform(inv) }
    }

    /// Mutate the model directly.
    public static func modify(_ f: @escaping (inout StackSet<WindowID>) -> Void) -> Action {
        { wm in wm.modify(f) }
    }
}
