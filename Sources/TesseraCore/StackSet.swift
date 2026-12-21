/// A named workspace holding an optional stack of clients and its own layouts.
public struct Workspace<C: Hashable> {
    public let tag: String
    public var stack: Stack<C>?
    public var layouts: LayoutStack

    public init(tag: String, layouts: LayoutStack) {
        self.tag = tag; self.layouts = layouts
    }

    public var clients: [C] { stack?.items ?? [] }
    public var isEmpty: Bool { stack == nil }
}

/// A physical display showing exactly one workspace.
public struct Screen: Equatable {
    public var area: Rect
    public var workspace: Int
    /// The laptop's own display. A lone window fills it (see `singleWindowWidth`).
    public var builtin = false
}

/// Everything the backend has to do to bring the screen in line with the model.
public struct Plan<C: Hashable> {
    /// Tiled windows on visible workspaces and where they go.
    public var place: [(C, Rect)] = []
    /// Floating windows on visible workspaces (backend restores them if parked).
    public var showFloating: [C] = []
    /// Windows on hidden workspaces: park them off screen.
    public var hide: [C] = []
    /// The window that should have keyboard focus, if any.
    public var focus: C?
    /// Windows to raise in order (last ends up on top). Used by Monocle so the focused window is on top.
    public var raise: [C] = []
    public init() {}
}

/// The pure model of the window manager (penrose's `StackSet`).
///
/// Screens show workspaces, workspaces hold stacks of clients. There is no I/O
/// here: the backend mutates the model, asks for a `Plan`, and applies it.
public struct StackSet<C: Hashable> {
    public private(set) var workspaces: [Workspace<C>]
    public private(set) var screens: [Screen]
    public private(set) var focusedScreen: Int = 0
    public private(set) var floating: Set<C> = []
    /// client -> workspace index, for O(1) lookup.
    private var owner: [C: Int] = [:]
    /// Last focused visible workspace, for `toggleTag`.
    public private(set) var previousWorkspace: Int?
    /// Scratchpads the config defines: name -> size as a fraction of the screen.
    public private(set) var scratchpadSizes: [String: ScratchpadSize] = [:]
    /// Scratchpad name -> the window that plays it.
    public private(set) var scratchpads: [String: C] = [:]
    /// Hidden scratchpad windows: tracked, but on no workspace.
    public private(set) var stashed: Set<C> = []
    /// A workspace's only tiled window gets this share of the screen's width, centred,
    /// on external displays (1 = fill). `singleWindowOnBuiltin` applies it to laptop screens too.
    public var singleWindowWidth = 1.0
    public var singleWindowOnBuiltin = false
    /// Windows in the order they last had focus, most recent first (for `focus back`).
    public private(set) var focusHistory: [C] = []

    public init(tags: [String], layouts: () -> LayoutStack, screens areas: [Rect]) {
        precondition(!tags.isEmpty, "need at least one workspace tag")
        precondition(Set(tags).count == tags.count, "workspace tags must be unique")
        workspaces = tags.map { Workspace(tag: $0, layouts: layouts()) }
        screens = []
        setScreens(areas)
    }

    // MARK: Queries

    public var currentScreen: Screen { screens[focusedScreen] }
    public var currentWorkspaceIndex: Int { screens[focusedScreen].workspace }
    public var currentWorkspace: Workspace<C> { workspaces[currentWorkspaceIndex] }
    public var currentTag: String { currentWorkspace.tag }
    public var focusedClient: C? { currentWorkspace.stack?.focus }
    public var allClients: [C] { Array(owner.keys) }

    public func contains(_ c: C) -> Bool { owner[c] != nil || stashed.contains(c) }
    public func tag(of c: C) -> String? { owner[c].map { workspaces[$0].tag } }
    public func isFloating(_ c: C) -> Bool { floating.contains(c) }
    public func workspaceIndex(tag: String) -> Int? { workspaces.firstIndex { $0.tag == tag } }
    public func screenShowing(workspace w: Int) -> Int? { screens.firstIndex { $0.workspace == w } }
    public func isVisible(_ c: C) -> Bool {
        guard let w = owner[c] else { return false }
        return screenShowing(workspace: w) != nil
    }

    // MARK: Screens

    /// Reconcile with the current displays. Existing screens keep their workspaces;
    /// new screens take the first workspaces not already shown.
    /// Like `setScreens(_:)`, also saying which displays are built in (laptop screens).
    public mutating func setScreens(_ areas: [Rect], builtin: [Bool]) {
        setScreens(areas)
        for i in screens.indices { screens[i].builtin = i < builtin.count && builtin[i] }
    }

    public mutating func setScreens(_ areas: [Rect]) {
        precondition(!areas.isEmpty, "need at least one screen")
        precondition(areas.count <= workspaces.count, "more screens than workspaces")
        var next: [Screen] = []
        for (i, a) in areas.enumerated() {
            if i < screens.count {
                next.append(Screen(area: a, workspace: screens[i].workspace, builtin: screens[i].builtin))
            } else {
                let used = Set(next.map(\.workspace) + screens.prefix(areas.count).map(\.workspace))
                let w = workspaces.indices.first { !used.contains($0) }!
                next.append(Screen(area: a, workspace: w))
            }
        }
        screens = next
        focusedScreen = min(focusedScreen, screens.count - 1)
    }

    public mutating func focusScreen(_ i: Int) {
        guard screens.indices.contains(i), i != focusedScreen else { return }
        previousWorkspace = currentWorkspaceIndex
        focusedScreen = i
    }

    public mutating func nextScreen() { focusScreen((focusedScreen + 1) % screens.count) }
    public mutating func previousScreen() { focusScreen((focusedScreen - 1 + screens.count) % screens.count) }

    /// Index of the screen containing a point, if any.
    public func screen(containing x: Double, _ y: Double) -> Int? {
        screens.firstIndex { $0.area.contains(x: x, y: y) }
    }

    // MARK: Workspaces

    /// Show `tag` on the focused screen. If it is already visible on another screen,
    /// focus that screen instead (or, with `greedy`, swap the two screens' workspaces).
    public mutating func focusTag(_ tag: String, greedy: Bool = false) {
        guard let w = workspaceIndex(tag: tag) else { return }
        view(w, greedy: greedy)
    }

    /// Switch back to the previously focused workspace.
    public mutating func toggleTag() {
        guard let p = previousWorkspace else { return }
        view(p, greedy: false)
    }

    private mutating func view(_ w: Int, greedy: Bool) {
        let cur = currentWorkspaceIndex
        guard w != cur else { return }
        previousWorkspace = cur
        if let s = screenShowing(workspace: w) {
            if greedy {
                screens[s].workspace = cur
                screens[focusedScreen].workspace = w
            } else {
                focusedScreen = s
            }
        } else {
            screens[focusedScreen].workspace = w
        }
    }

    /// Cycle through workspaces on the focused screen, skipping those visible elsewhere.
    public mutating func cycleTag(forward: Bool = true, skipEmpty: Bool = false) {
        let n = workspaces.count
        var w = currentWorkspaceIndex
        for _ in 0..<n {
            w = (w + (forward ? 1 : n - 1)) % n
            if screenShowing(workspace: w) != nil { continue }
            if skipEmpty && workspaces[w].isEmpty { continue }
            view(w, greedy: false)
            return
        }
    }

    // MARK: Clients

    /// Add a client, focused, to `tag` (default: the current workspace).
    public mutating func insert(_ c: C, tag: String? = nil, floating isFloating: Bool = false) {
        guard owner[c] == nil else { return }
        let w = tag.flatMap(workspaceIndex(tag:)) ?? currentWorkspaceIndex
        if workspaces[w].stack == nil {
            workspaces[w].stack = Stack(focus: c)
        } else {
            workspaces[w].stack!.insert(c)
        }
        owner[c] = w
        if isFloating { floating.insert(c) }
    }

    /// Remove a client. Returns the tag it was on.
    @discardableResult
    public mutating func remove(_ c: C) -> String? {
        focusHistory.removeAll { $0 == c }
        if let name = scratchpadName(of: c) { scratchpads[name] = nil }
        stashed.remove(c)
        guard let w = owner.removeValue(forKey: c) else { return nil }
        workspaces[w].stack = workspaces[w].stack?.removing(c)
        floating.remove(c)
        return workspaces[w].tag
    }

    /// Focus a client wherever it is, bringing its workspace into view if needed.
    public mutating func focusClient(_ c: C) {
        if stashed.contains(c) { unstash(c); return }
        guard let w = owner[c] else { return }
        if let s = screenShowing(workspace: w) {
            if s != focusedScreen { previousWorkspace = currentWorkspaceIndex; focusedScreen = s }
        } else {
            view(w, greedy: false)
        }
        workspaces[w].stack?.focusOn(c)
    }

    /// Update focus to a client only if it is already visible (used for focus changes the
    /// user made with the mouse: never switch workspaces behind their back).
    public mutating func noteFocused(_ c: C) {
        guard let w = owner[c], let s = screenShowing(workspace: w) else { return }
        if s != focusedScreen { previousWorkspace = currentWorkspaceIndex; focusedScreen = s }
        workspaces[w].stack?.focusOn(c)
    }

    private mutating func modifyCurrentStack(_ f: (inout Stack<C>) -> Void) {
        let w = currentWorkspaceIndex
        guard var s = workspaces[w].stack else { return }
        f(&s)
        workspaces[w].stack = s
    }

    public mutating func focusDown() { modifyCurrentStack { $0.focusDown() } }
    public mutating func focusUp() { modifyCurrentStack { $0.focusUp() } }
    public mutating func swapDown() { modifyCurrentStack { $0.swapDown() } }
    public mutating func swapUp() { modifyCurrentStack { $0.swapUp() } }
    public mutating func rotateDown() { modifyCurrentStack { $0.rotateDown() } }
    public mutating func rotateUp() { modifyCurrentStack { $0.rotateUp() } }
    public mutating func promote() { modifyCurrentStack { $0.swapFocusAndHead() } }

    /// Move a client to another workspace. Focus on the source workspace moves on.
    public mutating func move(_ c: C, toTag tag: String) {
        guard let from = owner[c], let to = workspaceIndex(tag: tag), from != to else { return }
        let wasFloating = floating.contains(c)
        remove(c)
        insert(c, tag: tag, floating: wasFloating)
    }

    public mutating func moveFocused(toTag tag: String) {
        if let c = focusedClient { move(c, toTag: tag) }
    }

    /// Move the focused client to the workspace on the next/previous screen.
    public mutating func moveFocusedToScreen(_ i: Int) {
        guard screens.indices.contains(i), let c = focusedClient else { return }
        move(c, toTag: workspaces[screens[i].workspace].tag)
    }

    /// Swap the positions of two clients, even across workspaces. `a` keeps focus.
    public mutating func swap(_ a: C, _ b: C) {
        guard a != b, let wa = owner[a], let wb = owner[b] else { return }
        func replaced(_ w: Int) -> Stack<C>? {
            guard let s = workspaces[w].stack else { return nil }
            let items = s.items.map { $0 == a ? b : ($0 == b ? a : $0) }
            let focus = s.focus == a ? b : (s.focus == b ? a : s.focus)
            return Stack(items, focusIndex: items.firstIndex(of: focus)!)
        }
        workspaces[wa].stack = replaced(wa)
        if wb != wa { workspaces[wb].stack = replaced(wb) }
        owner[a] = wb; owner[b] = wa
        workspaces[wb].stack?.focusOn(a)
        if let s = screenShowing(workspace: wb) { focusedScreen = s }
    }

    public mutating func setFloating(_ c: C, _ on: Bool) {
        guard owner[c] != nil else { return }
        if on { floating.insert(c) } else { floating.remove(c) }
    }

    public mutating func toggleFloating(_ c: C) { setFloating(c, !floating.contains(c)) }

    // MARK: Layouts

    public mutating func nextLayout() { workspaces[currentWorkspaceIndex].layouts.next() }
    public mutating func previousLayout() { workspaces[currentWorkspaceIndex].layouts.previous() }
    public mutating func sendLayoutMessage(_ m: LayoutMessage) { workspaces[currentWorkspaceIndex].layouts.handle(m) }

    /// The user resized a tiled window with the mouse to `size`: refit its workspace's
    /// layout around it. `area` is the screen it is on.
    public mutating func resized(_ c: C, to w: Double, _ h: Double, in area: Rect) {
        guard let wi = owner[c], !floating.contains(c), area.w > 0, area.h > 0 else { return }
        let tiled = workspaces[wi].clients.filter { !floating.contains($0) }
        guard tiled.count > 1, let i = tiled.firstIndex(of: c) else { return }
        workspaces[wi].layouts.handle(.resizeTo(index: i, count: tiled.count, width: w / area.w, height: h / area.h))
    }

    /// The backend saw this window get focus (by any means): remember it for `focus back`.
    public mutating func recordFocus(_ c: C) {
        guard focusHistory.first != c else { return }
        focusHistory.removeAll { $0 == c }
        focusHistory.insert(c, at: 0)
        if focusHistory.count > 32 { focusHistory.removeLast() }
    }

    /// The most recently focused window other than the focused one, wherever it is.
    public var previouslyFocused: C? {
        focusHistory.first { $0 != focusedClient && contains($0) }
    }

    /// Make the focused tiled window bigger or smaller, in whatever way the layout allows.
    /// Returns false if the focused window is floating (resize it by dragging instead).
    @discardableResult
    public mutating func resizeFocused(grow: Bool) -> Bool {
        guard let f = focusedClient else { return true }
        guard !floating.contains(f) else { return false }
        let tiled = currentWorkspace.clients.filter { !floating.contains($0) }
        guard tiled.count > 1, let i = tiled.firstIndex(of: f) else { return true }
        sendLayoutMessage(.resize(index: i, count: tiled.count, grow: grow))
        return true
    }

    /// Select a layout by id on the current workspace. Returns false if there is no such layout.
    public mutating func selectLayout(_ id: String) -> Bool { workspaces[currentWorkspaceIndex].layouts.select(id) }

    /// Replace every workspace's layouts (config reload), keeping each workspace on the
    /// layout with the same id where one exists.
    public mutating func setLayouts(_ make: () -> LayoutStack) {
        for i in workspaces.indices {
            let was = workspaces[i].layouts.currentID
            var ls = make()
            ls.select(was)
            workspaces[i].layouts = ls
        }
    }

    /// Put `ids` first, in order, on the current workspace; the rest keep their relative order.
    public mutating func reorderCurrent(_ ids: [C]) {
        let w = currentWorkspaceIndex
        guard let s = workspaces[w].stack else { return }
        let listed = Set(ids)
        let items = ids.filter { s.contains($0) } + s.items.filter { !listed.contains($0) }
        workspaces[w].stack = Stack(items, focusIndex: items.firstIndex(of: s.focus)!)
    }

    // MARK: Planning

    /// Compute where everything should be. Pure: call as often as you like.
    ///
    /// This runs on every refresh, so it avoids per-call hashing of workspaces and
    /// copies of `Workspace` values, and sizes its buffers once.
    public func plan() -> Plan<C> {
        var p = Plan<C>()
        p.place.reserveCapacity(owner.count)
        let anyFloating = !floating.isEmpty
        var tiled: [C] = []
        for screen in screens {
            let wi = screen.workspace
            guard let stack = workspaces[wi].stack else { continue }
            let all = stack.items
            var focusedTiled = 0
            if anyFloating {
                tiled.removeAll(keepingCapacity: true)
                var floats: [C] = []
                for c in all {
                    if floating.contains(c) {
                        floats.append(c)
                        if !scratchpads.isEmpty, let name = scratchpadName(of: c), let size = scratchpadSizes[name] {
                            p.place.append((c, size.rect(in: screen.area)))
                            continue
                        }
                    } else {
                        if c == stack.focus { focusedTiled = tiled.count }
                        tiled.append(c)
                    }
                }
                p.showFloating.append(contentsOf: floats.filter { scratchpads.isEmpty || scratchpadName(of: $0) == nil })
                placeTiled(&p, tiled, focusedTiled, wi, screen, stack.focus)
                p.raise.append(contentsOf: floats) // floating windows sit above tiled ones
            } else {
                placeTiled(&p, all, stack.focusIndex, wi, screen, stack.focus)
            }
        }
        for wi in workspaces.indices where workspaces[wi].stack != nil {
            if screens.contains(where: { $0.workspace == wi }) { continue }
            let s = workspaces[wi].stack!
            p.hide.append(contentsOf: s.up)
            p.hide.append(s.focus)
            p.hide.append(contentsOf: s.down)
        }
        p.hide.append(contentsOf: stashed)
        p.focus = workspaces[screens[focusedScreen].workspace].stack?.focus
        return p
    }

    @inline(__always)
    private func placeTiled(_ p: inout Plan<C>, _ tiled: [C], _ focused: Int, _ wi: Int, _ screen: Screen, _ focus: C) {
        guard !tiled.isEmpty else { return }
        let layouts = workspaces[wi].layouts
        var rects = layouts.layout(count: tiled.count, focused: focused, in: screen.area)
        if tiled.count == 1, singleWindowWidth < 1, rects.count == 1, !screen.builtin || singleWindowOnBuiltin {
            rects[0] = SingleWindow.narrow(rects[0], in: screen.area, width: singleWindowWidth)
        }
        for i in 0..<min(tiled.count, rects.count) { p.place.append((tiled[i], rects[i])) }
        if layouts.current.stacksWindows, !floating.contains(focus) { p.raise.append(focus) }
    }

    // MARK: Scratchpads

    /// Set which scratchpads exist. Windows of scratchpads that went away become
    /// ordinary floating windows on the current workspace.
    public mutating func defineScratchpads(_ sizes: [String: ScratchpadSize]) {
        scratchpadSizes = sizes
        for (name, c) in scratchpads where sizes[name] == nil { releaseScratchpad(c) }
    }

    public func scratchpadName(of c: C) -> String? {
        scratchpads.first { $0.value == c }?.key
    }

    /// Make `c` the window for scratchpad `name` (it floats from now on). A window that
    /// had the part before is released.
    public mutating func claimScratchpad(_ name: String, _ c: C) {
        guard contains(c), scratchpadSizes[name] != nil else { return }
        if let old = scratchpadName(of: c) { scratchpads[old] = nil }
        if let prev = scratchpads[name], prev != c { releaseScratchpad(prev) }
        scratchpads[name] = c
        if owner[c] != nil { floating.insert(c) }
    }

    /// Turn a scratchpad window back into an ordinary floating window.
    public mutating func releaseScratchpad(_ c: C) {
        guard let name = scratchpadName(of: c) else { return }
        scratchpads[name] = nil
        if stashed.contains(c) { unstash(c) }
    }

    /// Show the scratchpad on the current workspace, focused; or hide it if it is the
    /// focused window already. Returns false when no window plays it yet (the backend
    /// should launch it).
    public mutating func toggleScratchpad(_ name: String) -> Bool {
        guard let c = scratchpads[name] else { return false }
        if stashed.contains(c) {
            unstash(c)
        } else if let w = owner[c] {
            if w == currentWorkspaceIndex {
                if focusedClient == c { stash(c) } else { workspaces[w].stack?.focusOn(c) }
            } else {
                move(c, toTag: currentTag)
                focusClient(c)
            }
        }
        return true
    }

    private mutating func stash(_ c: C) {
        guard let w = owner.removeValue(forKey: c) else { return }
        workspaces[w].stack = workspaces[w].stack?.removing(c)
        floating.remove(c)
        stashed.insert(c)
    }

    private mutating func unstash(_ c: C) {
        stashed.remove(c)
        insert(c, floating: true)
    }
}

/// How big a scratchpad is, as fractions of the screen it appears on. It is centred.
public struct ScratchpadSize: Equatable, Sendable {
    public var width: Double
    public var height: Double
    public init(width: Double = 0.6, height: Double = 0.6) {
        self.width = min(1, max(0.1, width)); self.height = min(1, max(0.1, height))
    }
    public func rect(in a: Rect) -> Rect {
        let w = (a.w * width).rounded(), h = (a.h * height).rounded()
        return Rect(x: (a.x + (a.w - w) / 2).rounded(), y: (a.y + (a.h - h) / 2).rounded(), w: w, h: h)
    }
}
