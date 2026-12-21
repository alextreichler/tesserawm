/// Window identity in the model. Matches CGWindowID on macOS.
public typealias WindowID = UInt32

/// One command language shared by key bindings, the config file, the CLI and batches.
/// Parsing and model mutation are pure; only `Effect`s touch the outside world.
public enum Command: Equatable, Sendable {
    public enum Direction: String, Sendable { case up, down }
    /// On-screen direction: the nearest window that way, else the next screen that way.
    public enum Side: String, Sendable { case left, right }
    public enum Target: Equatable, Sendable { case next, prev, index(Int) }  // index is 0-based

    case none
    case focus(Direction)
    case focusMain
    case focusWindow(WindowID)
    case focusSide(Side)
    case focusBack
    case swapSide(Side)
    case swap(Direction)
    case swapWith(WindowID)
    case promote
    case rotate(Direction)
    case workspace(String)
    case workspaceCycle(forward: Bool)
    case workspaceBack
    case moveToWorkspace(String, follow: Bool)
    case screen(Target)
    case moveToScreen(Target, follow: Bool)
    case layoutNext
    case layoutPrev
    case layoutSet(String)
    case layoutMessage(LayoutMessage)
    case resize(grow: Bool)
    case float(Bool?)            // nil toggles
    case order([WindowID])
    case scratchpad(String)           // toggle
    case scratchpadClaim(String)
    case scratchpadRelease
    case close
    case exec(String, wait: Bool)
    case reload
    case retile
    case quit
}

/// A command plus an optional explicit window (`--window <id>`) instead of the focused one.
public struct Invocation: Equatable, Sendable {
    public var command: Command
    public var window: WindowID?
    public init(_ command: Command, window: WindowID? = nil) { self.command = command; self.window = window }
}

/// Side effects the backend performs after the model has been updated.
public enum Effect: Equatable, Sendable {
    case close(WindowID)
    /// A scratchpad was toggled but no window plays it yet: launch its command.
    case launchScratchpad(String)
    case exec(String, wait: Bool)
    case reload
    case retile
    case quit
}

public struct CommandError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ m: String) { message = m }
    public var description: String { message }
}

// MARK: - Documentation (single source for `help`, `commands --json` and the AI guide)

public struct CommandSpec: Sendable {
    public let name: String
    public let usage: String
    public let summary: String
    public let acceptsWindow: Bool
}

public extension Command {
    static let specs: [CommandSpec] = [
        .init(name: "focus", usage: "focus up|down|left|right|back|main|<window-id>", summary: "Move focus: back to the window you were in before (any workspace), up/down through the workspace's window order, left/right to the nearest window on screen (or the next screen), or to any window by id (switching workspace if needed).", acceptsWindow: false),
        .init(name: "swap", usage: "swap up|down|left|right|<window-id>", summary: "Swap the focused (or --window) window with its neighbour in order (up/down), on screen (left/right; moves it to the next screen at the edge), or with another window, even across workspaces.", acceptsWindow: true),
        .init(name: "promote", usage: "promote", summary: "Swap the focused window into the main position.", acceptsWindow: false),
        .init(name: "rotate", usage: "rotate up|down", summary: "Rotate every window in the workspace one position, keeping focus.", acceptsWindow: false),
        .init(name: "workspace", usage: "workspace <tag>|next|prev|back", summary: "Show a workspace on the focused screen (focuses the other screen if it is already visible there).", acceptsWindow: false),
        .init(name: "move-to-workspace", usage: "move-to-workspace <tag> [--follow]", summary: "Move the focused (or --window) window to a workspace; --follow switches there too.", acceptsWindow: true),
        .init(name: "screen", usage: "screen next|prev|<n>", summary: "Focus a screen (n starts at 1, ordered left to right).", acceptsWindow: false),
        .init(name: "move-to-screen", usage: "move-to-screen next|prev|<n> [--follow]", summary: "Move the focused (or --window) window to the workspace shown on another screen.", acceptsWindow: true),
        .init(name: "layout", usage: "layout next|prev|<name>|rotate|mirror", summary: "Change the current workspace's layout. Names: columns, rows, main-left, main-right, main-top, main-bottom, monocle, grid, centered.", acceptsWindow: false),
        .init(name: "resize", usage: "resize grow|shrink|reset", summary: "Make the focused window wider/taller or smaller, in any tiled layout. `reset` goes back to even sizes.", acceptsWindow: false),
        .init(name: "main", usage: "main grow|shrink|more|fewer", summary: "Resize the main area, or change how many windows it holds.", acceptsWindow: false),
        .init(name: "float", usage: "float toggle|on|off", summary: "Float or tile the focused (or --window) window.", acceptsWindow: true),
        .init(name: "order", usage: "order <window-id>...", summary: "Reorder the current workspace: the listed windows first, in that order (first = main).", acceptsWindow: false),
        .init(name: "scratchpad", usage: "scratchpad <name>|claim <name>|release", summary: "Toggle a scratchpad from [scratchpads.<name>]: show it centred on the current workspace, or hide it if it is focused. Launches its command the first time. `claim` makes the focused (or --window) window play it; `release` turns it back into a normal window.", acceptsWindow: true),
        .init(name: "close", usage: "close", summary: "Close the focused (or --window) window, as if its close button was clicked.", acceptsWindow: true),
        .init(name: "exec", usage: "exec [--wait] <shell command...>", summary: "Run a shell command. With --wait (CLI only) reply with the next new window, within 10s.", acceptsWindow: false),
        .init(name: "reload", usage: "reload", summary: "Reload the config file.", acceptsWindow: false),
        .init(name: "retile", usage: "retile", summary: "Rescan all apps for windows and re-apply every frame.", acceptsWindow: false),
        .init(name: "quit", usage: "quit", summary: "Quit Tessera, bringing every hidden window back on screen.", acceptsWindow: false),
        .init(name: "none", usage: "none", summary: "Do nothing (use in [keys] to unbind a default).", acceptsWindow: false),
    ]
}

// MARK: - Parsing

public extension Invocation {
    /// Parse a command line such as `move-to-workspace 3 --follow`.
    init(parsing text: String) throws {
        let t = text.trimmingSpaces()
        // `exec` keeps the rest of the line verbatim, so shell quoting survives.
        if t == "exec" || t.hasPrefix("exec ") {
            var rest = String(t.dropFirst(4)).trimmingSpaces()
            var wait = false
            if rest.hasPrefix("--wait ") { wait = true; rest = String(rest.dropFirst(7)).trimmingSpaces() }
            guard !rest.isEmpty else { throw CommandError("exec needs a shell command") }
            self.init(.exec(rest, wait: wait))
            return
        }
        try self.init(arguments: t.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init))
    }

    /// Parse already-split arguments (from the CLI).
    init(arguments raw: [String]) throws {
        var args: [String] = []
        var window: WindowID?
        var follow = false
        var wait = false
        var it = raw.makeIterator()
        var execMode = false
        while let a = it.next() {
            if execMode {
                if args.count == 1 && a == "--wait" { wait = true } else { args.append(a) }
                continue
            }
            switch a {
            case "--window", "-w":
                guard let v = it.next(), let id = WindowID(v) else { throw CommandError("--window needs a numeric window id") }
                window = id
            case "--follow": follow = true
            case "--wait": wait = true
            default:
                if args.isEmpty && a == "exec" { execMode = true }
                args.append(a)
            }
        }
        guard let name = args.first else { throw CommandError("empty command") }
        let rest = Array(args.dropFirst())

        func one(_ choices: String) throws -> String {
            guard rest.count == 1 else { throw CommandError("usage: \(name) \(choices)") }
            return rest[0]
        }
        func noArgs() throws { if !rest.isEmpty { throw CommandError("\(name) takes no arguments") } }
        func target(_ s: String) throws -> Command.Target {
            switch s {
            case "next": return .next
            case "prev", "previous": return .prev
            default:
                guard let n = Int(s), n >= 1 else { throw CommandError("screen must be next, prev or a number from 1") }
                return .index(n - 1)
            }
        }

        let cmd: Command
        switch name {
        case "none", "nop": try noArgs(); cmd = .none
        case "focus":
            let a = try one("up|down|left|right|back|main|<window-id>")
            switch a {
            case "back", "last", "previous": cmd = .focusBack
            case "left", "right": cmd = .focusSide(Command.Side(rawValue: a)!)
            case "up": cmd = .focus(.up)
            case "down": cmd = .focus(.down)
            case "main": cmd = .focusMain
            default:
                guard let id = WindowID(a) else { throw CommandError("usage: focus up|down|left|right|back|main|<window-id>") }
                cmd = .focusWindow(id)
            }
        case "swap":
            let a = try one("up|down|left|right|<window-id>")
            if let d = Command.Direction(rawValue: a) { cmd = .swap(d) }
            else if let side = Command.Side(rawValue: a) { cmd = .swapSide(side) }
            else if let id = WindowID(a) { cmd = .swapWith(id) }
            else { throw CommandError("usage: swap up|down|left|right|<window-id>") }
        case "promote": try noArgs(); cmd = .promote
        case "rotate":
            guard let d = Command.Direction(rawValue: try one("up|down")) else { throw CommandError("usage: rotate up|down") }
            cmd = .rotate(d)
        case "workspace":
            switch try one("<tag>|next|prev|back") {
            case "next": cmd = .workspaceCycle(forward: true)
            case "prev", "previous": cmd = .workspaceCycle(forward: false)
            case "back": cmd = .workspaceBack
            case let tag: cmd = .workspace(tag)
            }
        case "move-to-workspace":
            cmd = .moveToWorkspace(try one("<tag> [--follow]"), follow: follow)
        case "screen": cmd = .screen(try target(try one("next|prev|<n>")))
        case "move-to-screen": cmd = .moveToScreen(try target(try one("next|prev|<n> [--follow]")), follow: follow)
        case "layout":
            switch try one("next|prev|<name>|rotate|mirror") {
            case "next": cmd = .layoutNext
            case "prev", "previous": cmd = .layoutPrev
            case "rotate": cmd = .layoutMessage(.rotate)
            case "mirror": cmd = .layoutMessage(.mirror)
            case let n: cmd = .layoutSet(n)
            }
        case "resize":
            switch try one("grow|shrink|reset") {
            case "grow", "wider", "bigger": cmd = .resize(grow: true)
            case "shrink", "narrower", "smaller": cmd = .resize(grow: false)
            case "reset": cmd = .layoutMessage(.resetSizes)
            default: throw CommandError("usage: resize grow|shrink|reset")
            }
        case "main":
            switch try one("grow|shrink|more|fewer") {
            case "grow": cmd = .layoutMessage(.expandMain)
            case "shrink": cmd = .layoutMessage(.shrinkMain)
            case "more": cmd = .layoutMessage(.incMain)
            case "fewer": cmd = .layoutMessage(.decMain)
            default: throw CommandError("usage: main grow|shrink|more|fewer")
            }
        case "float":
            switch rest.first ?? "toggle" {
            case "toggle": cmd = .float(nil)
            case "on": cmd = .float(true)
            case "off": cmd = .float(false)
            default: throw CommandError("usage: float toggle|on|off")
            }
        case "order":
            let ids = rest.compactMap { WindowID($0) }
            guard !ids.isEmpty, ids.count == rest.count else { throw CommandError("usage: order <window-id>...") }
            cmd = .order(ids)
        case "scratchpad":
            switch rest.count {
            case 1 where rest[0] == "release": cmd = .scratchpadRelease
            case 1 where window == nil: cmd = .scratchpad(rest[0])
            case 2 where rest[0] == "claim": cmd = .scratchpadClaim(rest[1])
            default: throw CommandError("usage: scratchpad <name> | scratchpad claim <name> | scratchpad release")
            }
        case "close": try noArgs(); cmd = .close
        case "exec":
            guard !rest.isEmpty else { throw CommandError("exec needs a shell command") }
            cmd = .exec(rest.joined(separator: " "), wait: wait)
        case "reload": try noArgs(); cmd = .reload
        case "retile": try noArgs(); cmd = .retile
        case "quit": try noArgs(); cmd = .quit
        default:
            throw CommandError("unknown command '\(name)'. Commands: \(Command.specs.map(\.name).joined(separator: ", "))")
        }
        if window != nil, !(Command.specs.first { $0.name == name }?.acceptsWindow ?? false) {
            throw CommandError("\(name) does not take --window")
        }
        self.init(cmd, window: window)
    }
}

// MARK: - Applying to the model

public extension StackSet where C == WindowID {
    /// Apply an invocation to the model. Throws for unknown windows, tags or layouts,
    /// leaving the model unchanged. Returns any side effect for the backend to perform.
    @discardableResult
    mutating func apply(_ inv: Invocation) throws -> Effect? {
        func target() throws -> WindowID {
            if let w = inv.window {
                guard contains(w) else { throw CommandError("no window with id \(w)") }
                return w
            }
            guard let f = focusedClient else { throw CommandError("no focused window") }
            return f
        }
        func tag(_ t: String) throws -> String {
            guard workspaceIndex(tag: t) != nil else {
                throw CommandError("no workspace '\(t)'. Workspaces: \(workspaces.map(\.tag).joined(separator: ", "))")
            }
            return t
        }
        func screenIndex(_ t: Command.Target) throws -> Int {
            switch t {
            case .next: return (focusedScreen + 1) % screens.count
            case .prev: return (focusedScreen - 1 + screens.count) % screens.count
            case .index(let i):
                guard screens.indices.contains(i) else { throw CommandError("no screen \(i + 1); there are \(screens.count)") }
                return i
            }
        }

        switch inv.command {
        case .none: break
        case .focus(.up): focusUp()
        case .focus(.down): focusDown()
        case .focusMain:
            if let h = currentWorkspace.stack?.head { focusClient(h) }
        case .focusWindow(let id):
            guard contains(id) else { throw CommandError("no window with id \(id)") }
            focusClient(id)
        case .swap(let d):
            if let w = inv.window {
                guard contains(w) else { throw CommandError("no window with id \(w)") }
                focusClient(w)
            }
            d == .up ? swapUp() : swapDown()
        case .focusBack:
            if let p = previouslyFocused { focusClient(p) }
        case .focusSide(let side):
            if let n = neighbor(of: focusedClient, side) { focusClient(n) }
            else if let s = adjacentScreen(side) { focusScreen(s) }
        case .swapSide(let side):
            let w = try target()
            if let n = neighbor(of: w, side) { swap(w, n) }
            else if let s = adjacentScreen(side) {
                move(w, toTag: workspaces[screens[s].workspace].tag)
                focusClient(w)
            }
        case .swapWith(let other):
            guard contains(other) else { throw CommandError("no window with id \(other)") }
            swap(try target(), other)
        case .promote: promote()
        case .rotate(let d): d == .up ? rotateUp() : rotateDown()
        case .workspace(let t): focusTag(try tag(t))
        case .workspaceCycle(let fwd): cycleTag(forward: fwd)
        case .workspaceBack: toggleTag()
        case .moveToWorkspace(let t, let follow):
            let w = try target(), t = try tag(t)
            move(w, toTag: t)
            if follow { focusClient(w) }
        case .screen(let t): focusScreen(try screenIndex(t))
        case .moveToScreen(let t, let follow):
            let w = try target(), s = try screenIndex(t)
            move(w, toTag: workspaces[screens[s].workspace].tag)
            if follow { focusClient(w) }
        case .layoutNext: nextLayout()
        case .layoutPrev: previousLayout()
        case .layoutSet(let name):
            guard selectLayout(name) else {
                throw CommandError("no layout '\(name)' on this workspace. Layouts: \(currentWorkspace.layouts.ids.joined(separator: ", "))")
            }
        case .layoutMessage(let m): sendLayoutMessage(m)
        case .resize(let grow):
            guard resizeFocused(grow: grow) else { throw CommandError("the focused window is floating: drag its edges to resize it") }
        case .float(let on):
            let w = try target()
            setFloating(w, on ?? !isFloating(w))
        case .order(let ids):
            for id in ids where !currentWorkspace.clients.contains(id) {
                throw CommandError("window \(id) is not on the current workspace '\(currentTag)'")
            }
            reorderCurrent(ids)
        case .scratchpad(let name):
            guard scratchpadSizes[name] != nil else { throw unknownScratchpad(name) }
            if !toggleScratchpad(name) { return .launchScratchpad(name) }
        case .scratchpadClaim(let name):
            guard scratchpadSizes[name] != nil else { throw unknownScratchpad(name) }
            claimScratchpad(name, try target())
        case .scratchpadRelease:
            let w = try target()
            guard scratchpadName(of: w) != nil else { throw CommandError("window \(w) is not a scratchpad") }
            releaseScratchpad(w)
        case .close: return .close(try target())
        case .exec(let c, let wait): return .exec(c, wait: wait)
        case .reload: return .reload
        case .retile: return .retile
        case .quit: return .quit
        }
        return nil
    }
}

extension StackSet {
    /// The nearest tiled window on the same screen in that direction: it must lie wholly
    /// to that side, and among those the closest horizontally, then vertically, wins.
    func neighbor(of c: C?, _ side: Command.Side) -> C? {
        guard let c, let w = workspaceIndex(tag: tag(of: c) ?? ""), screenShowing(workspace: w) != nil else { return nil }
        let mine = Set(workspaces[w].clients)
        let rects = plan().place.filter { mine.contains($0.0) && !isFloating($0.0) }
        guard let from = rects.first(where: { $0.0 == c })?.1 else { return nil }
        var best: (C, Double, Double)?
        for (o, r) in rects where o != c {
            let dx = side == .left ? from.x - r.maxX : r.x - from.maxX
            guard dx > -2 else { continue }
            let dy = abs(r.midY - from.midY)
            if best == nil || (dx, dy) < (best!.1, best!.2) { best = (o, dx, dy) }
        }
        return best?.0
    }

    /// Screens are ordered left to right, so the next one that way is one index over.
    func adjacentScreen(_ side: Command.Side) -> Int? {
        let i = focusedScreen + (side == .left ? -1 : 1)
        return screens.indices.contains(i) ? i : nil
    }
}

extension StackSet where C == WindowID {
    func unknownScratchpad(_ name: String) -> CommandError {
        let known = scratchpadSizes.keys.sorted()
        return CommandError("no scratchpad '\(name)'. " + (known.isEmpty
            ? "Define one in the config file under [scratchpads.\(name)]"
            : "Scratchpads: \(known.joined(separator: ", "))"))
    }
}

extension String {
    func trimmingSpaces() -> String {
        var s = Substring(self)
        while let f = s.first, f == " " || f == "\t" || f == "\n" { s.removeFirst() }
        while let l = s.last, l == " " || l == "\t" || l == "\n" { s.removeLast() }
        return String(s)
    }
}
