import AppKit
import ApplicationServices
import TesseraCore

/// The window manager: owns the model, talks to the Accessibility API, and keeps
/// the screen in sync with the model.
///
/// Everything runs on the main thread except the frame writes inside `apply`, which
/// are fanned out one worker per application.
///
/// Performance design:
/// - Event driven: AXObserver + NSWorkspace notifications, no polling (bar a 60Hz
///   check that only runs while the user is dragging a tiled window).
/// - Coalesced: any number of events in one run-loop turn produce one refresh.
/// - Diffed: a window is only written to when its target frame changed; parking and
///   raising are also diffed, so a no-op refresh makes zero AX calls.
/// - Parallel: AX writes are synchronous IPC into each app, so they run concurrently
///   per app; one slow app cannot delay the others, and every call is time-bounded.
public final class WindowManager {
    public static private(set) weak var current: WindowManager?

    public internal(set) var config: Config
    public internal(set) var state: StackSet<WindowID>
    /// The TOML file this config came from, if any (enables reload and live watching).
    public let configPath: String?

    var apps: [pid_t: App] = [:]
    var windows: [WindowID: Window] = [:]
    /// Windows we track but that are out of the model: minimized, or their app is hidden.
    var dormant: [WindowID: String] = [:]   // id -> tag to return to
    let hotkeys = HotKeys()
    var refreshScheduled = false
    var lastFocused: WindowID?
    var lastRaised: [WindowID] = []
    var drag: (id: WindowID, resized: Bool, timer: Timer)?
    var statusItem: NSStatusItem?
    var lastStatus = ""
    var signalSources: [DispatchSourceSignal] = []
    var observers: [NSObjectProtocol] = []
    let debug = ProcessInfo.processInfo.environment["TESSERA_DEBUG"] != nil
    // CLI / automation
    var server: IPCServer?
    var subscribers: [(conn: Connection, events: Set<String>)] = []
    var lastEventState: EventState?
    var windowWaiters: [Connection] = []
    var configProblem: String?
    var configWatchers: [DispatchSourceFileSystemObject] = []
    var configStamp: String?
    // Scratchpads waiting for the window their command launches, with a deadline.
    var pendingScratchpads: [String: DispatchTime] = [:]
    var borders: Borders?
    var lastBorderFocus: WindowID?
    var started = false
    var menuDelegate: StatusMenu?
    var settingsWindow: SettingsController?
    var mouseMonitor: Any?
    var lastHoverCheck: UInt64 = 0
    var hoverRetryPending = false
    var stats = RefreshStats()
    var pendingBorderChecks: [WindowID: Window] = [:]
    var borderCheckScheduled = false
    /// Until then, focus moving to a hidden window is macOS's doing, not the user's.
    var quietUntil = DispatchTime.now()
    var lastWorkspace: Int?
    /// The last plan applied, for hit-testing the pointer without recomputing layouts.
    var lastPlan = Plan<WindowID>()

    public init(_ config: Config, configPath: String? = nil) {
        self.config = config
        self.configPath = configPath
        let displays = Array(Self.displays().prefix(config.tags.count))
        self.state = StackSet(tags: config.tags, layouts: config.layouts, screens: displays.map(\.area))
        state.setScreens(displays.map(\.area), builtin: displays.map(\.builtin))
        applyModelSettings()
        self.configProblem = configProblem(of: config)
    }

    // MARK: - Public API for actions and hooks

    /// Mutate the model, then refresh (coalesced).
    public func modify(_ f: (inout StackSet<WindowID>) -> Void) {
        f(&state)
        setNeedsRefresh()
    }

    public func info(_ id: WindowID) -> WindowInfo? { windows[id]?.info }
    public var focusedWindow: WindowInfo? { state.focusedClient.flatMap(info) }

    /// Run one command: update the model, perform its side effect, refresh (coalesced).
    /// Throws, leaving everything unchanged, if the command does not apply.
    @discardableResult
    public func perform(_ inv: Invocation) throws -> Effect? {
        var s = state
        let effect = try s.apply(inv)
        state = s
        if let effect { try run(effect) }
        setNeedsRefresh()
        return effect
    }

    func run(_ e: Effect) throws {
        switch e {
        case .close(let id): close(id)
        case .launchScratchpad(let name): try launchScratchpad(name)
        case .exec(let cmd, _): spawn(cmd)
        case .reload: try reload()
        case .retile: rescan()
        case .quit: quit()
        }
    }

    public func close(_ id: WindowID) {
        guard let w = windows[id], let button: AXUIElement = AX.get(w.element, kAXCloseButtonAttribute) else { return }
        AX.press(button)
    }

    /// Push config values the pure model needs.
    func applyModelSettings() {
        state.defineScratchpads(Self.scratchpadSizes(config))
        state.singleWindowWidth = config.singleWindowWidth
        state.singleWindowOnBuiltin = config.singleWindowOnLaptop
    }

    func launchScratchpad(_ name: String) throws {
        guard let sp = config.scratchpads.first(where: { $0.name == name }) else { return }
        guard let cmd = sp.spec.command else {
            throw CommandError("scratchpad '\(name)' has no window yet and no command to launch one; focus a window and run `scratchpad claim \(name)`")
        }
        pendingScratchpads[name] = .now() + 10
        spawn(cmd)
    }

    static func scratchpadSizes(_ c: Config) -> [String: ScratchpadSize] {
        Dictionary(c.scratchpads.map { ($0.name, $0.spec.size) }, uniquingKeysWith: { a, _ in a })
    }

    /// Does this new window play a scratchpad? Returns its name.
    func scratchpadClaiming(_ info: WindowInfo) -> String? {
        let now = DispatchTime.now()
        for sp in config.scratchpads where state.scratchpads[sp.name] == nil {
            let launched = pendingScratchpads[sp.name].map { $0 > now } ?? false
            if sp.claims(info, launched: launched) { return sp.name }
        }
        return nil
    }

    public func closeFocused() { if let id = state.focusedClient { close(id) } }

    /// Run a shell command, detached, with the user's environment.
    public func spawn(_ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { log("exec failed: \(error)") }
    }

    /// Re-read the config file and apply it without restarting. On error the current
    /// config stays active and the error is shown in the menu bar.
    public func reload() throws {
        guard let path = configPath else { throw CommandError("no config file: this Tessera was configured in Swift") }
        var new: Config
        do {
            new = try Config.load(path: path)
        } catch {
            configProblem = "\(error)"
            updateStatus(force: true)
            log("config error, keeping the previous config: \(error)")
            throw CommandError("config error in \(path): \(error)")
        }
        if new.tags != config.tags {
            new.warnings.append("workspaces changed: restart Tessera to apply them")
            new.tags = config.tags
        }
        let layoutsChanged = new.layoutKey != config.layoutKey
        config = new
        applyModelSettings()
        setupBorders()
        setupFocusFollowsMouse()
        registerKeys()
        if layoutsChanged {
            state.setLayouts(config.layouts)
            for w in windows.values { w.frame = nil }
        }
        if config.statusBar && statusItem == nil { setupStatusBar() }
        if !config.statusBar, let item = statusItem { NSStatusBar.system.removeStatusItem(item); statusItem = nil }
        configProblem = configProblem(of: config)
        for w in config.warnings { log("config: \(w)") }
        log("config reloaded from \(path)")
        updateStatus(force: true)
        setNeedsRefresh()
    }

    func configProblem(of c: Config) -> String? {
        c.warnings.isEmpty ? nil : "\(c.warnings.count) config warning(s); run `tessera config check`"
    }

    /// Re-scan every app for windows and re-apply every frame.
    public func rescan() {
        for app in apps.values {
            for e in AX.windows(app.element) { track(e, app) }
        }
        for w in windows.values { w.frame = nil }
        lastRaised = []
        setNeedsRefresh()
    }

    /// Bring every parked window back on screen and exit.
    public func quit() -> Never {
        server?.stop()
        let home = state.screens[0].area
        for (i, w) in windows.values.filter({ $0.parked }).enumerated() {
            let off = Double(i % 10) * 30
            AX.setPosition(w.element, x: home.x + 40 + off, y: home.y + 40 + off)
        }
        exit(0)
    }

    // MARK: - Lifecycle

    /// Start the window manager. Never returns.
    public func run() -> Never {
        Self.current = self
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Two tiling window managers fight over every window, so wait until any other one
        // quits (e.g. during a switch-over, or when both start at login).
        var waitingFor: String?
        var askedForAccess = false
        func ready() -> Bool {
            let other = Self.otherWindowManager()
            if other != waitingFor {
                waitingFor = other
                if let other { log("\(other) is running: waiting for it to quit before managing windows") }
                showWaiting(other.map { "\($0) is running; Tessera starts when it quits" })
            }
            if other != nil { return false }
            if AX.isTrusted(prompt: !askedForAccess) { return true }
            if !askedForAccess {
                askedForAccess = true
                log("waiting for Accessibility permission: System Settings → Privacy & Security → Accessibility")
                showWaiting("waiting for Accessibility permission")
            }
            return false
        }
        if ready() {
            start()
        } else {
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [unowned self] t in
                if ready() { t.invalidate(); showWaiting(nil); start() }
            }
        }
        app.run()
        exit(0)
    }

    /// Another tiling window manager that is running, if any.
    static func otherWindowManager() -> String? {
        let apps: [String: String] = [
            "bobko.aerospace": "AeroSpace", "com.amethyst.Amethyst": "Amethyst",
            "dev.glazewm": "GlazeWM", "com.github.karinushka.paneru": "paneru", "com.barut.OmniWM": "OmniWM",
        ]
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, let name = apps[id] else { continue }
            return name
        }
        // Daemons without an app bundle.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", "yabai|paneru"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0, let pid = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .split(separator: "\n").first.flatMap({ pid_t($0) }) else { return nil }
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, 256) > 0 ? String(cString: buf) : "another window manager"
    }

    /// While not yet managing windows, show why in the menu bar.
    func showWaiting(_ reason: String?) {
        guard config.statusBar else { return }
        if reason != nil, statusItem == nil { setupStatusBar() }
        guard let item = statusItem else { return }
        if let reason {
            item.button?.title = "⏸ tessera"
            item.button?.toolTip = reason
        } else {
            item.button?.toolTip = nil
            lastStatus = ""
        }
    }

    func start() {
        guard !started else { return }
        started = true
        startServer()
        watchConfig()
        registerKeys()
        installSignalHandlers()
        subscribeWorkspace()
        if config.statusBar && statusItem == nil { setupStatusBar() }
        setupBorders()
        setupFocusFollowsMouse()

        // Adopt existing windows onto the workspace of the screen they are on.
        for running in NSWorkspace.shared.runningApplications { observe(running, adopting: true) }
        if let front = NSWorkspace.shared.frontmostApplication, let app = apps[front.processIdentifier],
           let e: AXUIElement = AX.get(app.element, kAXFocusedWindowAttribute), let id = AX.windowID(e) {
            state.noteFocused(id)
            lastFocused = id
        }
        config.startupHook?(self)
        refresh()
        log("managing \(state.allClients.count) windows on \(state.screens.count) screen(s)")
    }

    /// (Re)register every binding. Safe to call any number of times: registering a chord
    /// twice in one process fails, so always start from a clean slate.
    func registerKeys() {
        hotkeys.unregisterAll()
        guard started else { return } // keys go live with the window manager, not before
        var actions: [(KeyChord, Action)] = config.bindings.map { b in
            (b.chord, { wm in
                do { try wm.perform(b.command) } catch { wm.log("\(b.chord): \(error)") }
            })
        }
        for (spec, action) in config.keys.sorted(by: { $0.key < $1.key }) {
            do { actions.append((try KeyChord(spec), action)) } catch { log("config error: \(error)") }
        }
        var taken: [String] = []
        for (chord, action) in actions {
            let ok = hotkeys.register(chord) { [unowned self] in
                let t0 = debug ? DispatchTime.now() : nil
                action(self)
                if refreshScheduled { refreshScheduled = false; refresh() } // act now, not next turn
                if let t0 { log("\(chord) handled in \(Self.ms(since: t0))") }
            }
            if !ok { taken.append(chord.description) }
        }
        if !taken.isEmpty {
            let msg = "key(s) could not be registered: \(taken.joined(separator: ", "))"
            log("warning: " + msg)
            config.warnings.append(msg)
            configProblem = configProblem(of: config)
        }
    }

    func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [unowned self] in quit() }
            src.resume()
            signalSources.append(src)
        }
    }

    func subscribeWorkspace() {
        let nc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ f: @escaping (NSRunningApplication) -> Void) {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in
                if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { f(a) }
            })
        }
        on(NSWorkspace.didLaunchApplicationNotification) { [unowned self] in observe($0) }
        on(NSWorkspace.didTerminateApplicationNotification) { [unowned self] in forget($0.processIdentifier) }
        on(NSWorkspace.didHideApplicationNotification) { [unowned self] in setAppHidden($0.processIdentifier, true) }
        on(NSWorkspace.didUnhideApplicationNotification) { [unowned self] in setAppHidden($0.processIdentifier, false) }
        on(NSWorkspace.didActivateApplicationNotification) { [unowned self] running in
            guard let app = apps[running.processIdentifier],
                  let e: AXUIElement = AX.get(app.element, kAXFocusedWindowAttribute),
                  let id = AX.windowID(e) else { return }
            userFocused(id)
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [unowned self] _ in
            let displays = Array(Self.displays().prefix(config.tags.count))
            state.setScreens(displays.map(\.area), builtin: displays.map(\.builtin))
            for w in windows.values { w.frame = nil }
            setNeedsRefresh()
        })
    }

    // MARK: - Applications

    func observe(_ running: NSRunningApplication, adopting: Bool = false, attempt: Int = 0) {
        let pid = running.processIdentifier
        guard running.activationPolicy == .regular, pid != getpid(), apps[pid] == nil, !running.isTerminated else { return }
        let app = App(running)
        var obs: AXObserver?
        guard AXObserverCreate(pid, axCallback, &obs) == .success, let obs else { return }
        let refcon = Refcon.forApp(pid)
        let err = AXObserverAddNotification(obs, app.element, kAXWindowCreatedNotification as CFString, refcon)
        guard err == .success || err == .notificationAlreadyRegistered else {
            // Freshly launched apps often are not AX-ready yet: back off and retry.
            if attempt < 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(1 << attempt)) { [weak self] in
                    self?.observe(running, adopting: adopting, attempt: attempt + 1)
                }
            }
            return
        }
        AXObserverAddNotification(obs, app.element, kAXFocusedWindowChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        app.observer = obs
        apps[pid] = app
        for e in AX.windows(app.element) { track(e, app, adopting: adopting) }
        setNeedsRefresh()
    }

    func forget(_ pid: pid_t) {
        guard let app = apps.removeValue(forKey: pid) else { return }
        if let obs = app.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        for id in app.windows { untrack(id) }
        setNeedsRefresh()
    }

    func setAppHidden(_ pid: pid_t, _ hidden: Bool) {
        guard let app = apps[pid] else { return }
        for id in app.windows where !state.stashed.contains(id) {
            if hidden, let tag = state.remove(id) {
                dormant[id] = tag
            } else if !hidden, let tag = dormant.removeValue(forKey: id) {
                windows[id]?.frame = nil
                state.insert(id, tag: tag, floating: windows[id].map(defaultFloating) ?? false)
            }
        }
        setNeedsRefresh()
    }

    // MARK: - Windows

    func track(_ e: AXUIElement, _ app: App, adopting: Bool = false, attempt: Int = 0) {
        guard let id = AX.windowID(e), windows[id] == nil else { return }
        let role: String = AX.get(e, kAXRoleAttribute) ?? ""
        let subrole: String = AX.get(e, kAXSubroleAttribute) ?? ""
        guard role == kAXWindowRole else { return }
        if subrole.isEmpty || subrole == kAXUnknownSubrole {
            // Some apps fill in the subrole a beat after creating the window.
            if attempt < 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.track(e, app, adopting: adopting, attempt: attempt + 1)
                }
            }
            return
        }
        guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { return }
        if AX.bool(e, "AXFullScreen") { return } // native fullscreen lives on its own Space
        // A window over a whole display, menu bar included, is an overlay: a screenshot
        // tool's selection (Flameshot, CleanShot), a screen ruler or a presenter's curtain.
        // Tiling it would shrink it into a tile and break what it is for.
        if let f = AX.frame(e), Self.coversDisplay(f) {
            if debug { log("ignore overlay \(id) \(app.name) \(f)") }
            return
        }

        let info = WindowInfo(
            id: id, pid: app.pid, appName: app.name, bundleID: app.running.bundleIdentifier,
            title: AX.get(e, kAXTitleAttribute) ?? "", role: role, subrole: subrole,
            resizable: AX.isSettable(e, kAXSizeAttribute)
        )
        let scratchpad = config.scratchpads.isEmpty ? nil : scratchpadClaiming(info)
        var decision: ManageDecision = (subrole == kAXDialogSubrole || !info.resizable) ? .float : .tile
        if let r = config.rules.first(where: { $0.matches(info) }) { decision = r.decision }
        if let d = config.manageHook?(info) { decision = d }
        if scratchpad != nil { decision = .float }

        let tag: String?, floating: Bool
        switch decision {
        case .ignore: return
        case .tile: (tag, floating) = (nil, false)
        case .float: (tag, floating) = (nil, true)
        case .tileOn(let t): (tag, floating) = (t, false)
        case .floatOn(let t): (tag, floating) = (t, true)
        }

        let w = Window(id: id, pid: app.pid, element: e, info: info)
        let refcon = Refcon.forWindow(id)
        if let obs = app.observer {
            for n in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                      kAXWindowDeminiaturizedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
                AXObserverAddNotification(obs, e, n as CFString, refcon)
            }
        }
        windows[id] = w
        app.windows.insert(id)
        if floating { w.frame = AX.frame(e) }

        // Nothing to show yet; it joins its workspace when it's unminimized or its app is unhidden.
        if app.running.isHidden || AX.bool(e, kAXMinimizedAttribute) {
            dormant[id] = tag ?? state.currentTag
            return
        }
        // When adopting windows at startup, keep them on the screen they are already on.
        var target = tag
        if target == nil, adopting, scratchpad == nil, let f = AX.frame(e), let s = state.screen(containing: f.midX, f.midY) {
            target = state.workspaces[state.screens[s].workspace].tag
        }
        state.insert(id, tag: target, floating: floating)
        if let scratchpad {
            pendingScratchpads[scratchpad] = nil
            state.claimScratchpad(scratchpad, id)
            if adopting { _ = state.toggleScratchpad(scratchpad) } // start hidden
        }
        windowAppeared(w)
        if debug { log("manage \(id) \(info.appName) “\(info.title)” \(decision) on \(state.tag(of: id) ?? "?")") }
        setNeedsRefresh()
    }

    func untrack(_ id: WindowID) {
        guard let w = windows.removeValue(forKey: id) else { return }
        apps[w.pid]?.windows.remove(id)
        dormant.removeValue(forKey: id)
        state.remove(id)
        quietUntil = .now() + 0.5
        borders?.forget(id)
        if lastFocused == id { lastFocused = nil }
        if !subscribers.isEmpty { broadcast(["event": "window-removed", "id": id]) }
        setNeedsRefresh()
    }

    func defaultFloating(_ w: Window) -> Bool {
        w.info.subrole == kAXDialogSubrole || !w.info.resizable
    }

    /// The user focused a window (click, Cmd-Tab, app activation).
    func userFocused(_ id: WindowID) {
        guard state.contains(id), lastFocused != id else { return }
        lastFocused = id
        state.recordFocus(id)
        if state.isVisible(id) {
            state.noteFocused(id)
        } else if DispatchTime.now() < quietUntil {
            // macOS picking a new front app after a window closed or a workspace changed:
            // not the user. The refresh below puts focus back on this workspace.
            setNeedsRefresh()
            return
        } else {
            // Cmd-Tab, the Dock or a notification picked a window on a hidden workspace:
            // go there, or the app comes forward with its window still parked off screen.
            state.focusClient(id)
        }
        // Cmd-Tab, Dock clicks, notifications: bring the pointer along too. A click needs
        // nothing, since the pointer is already inside the window it clicked.
        if config.mouseFollowsFocus, let w = windows[id] { warpPointer(to: w) }
        setNeedsRefresh()
    }

    /// Put the pointer in the middle of a window unless it is already over it
    /// (AeroSpace's "lazy" behaviour: no jumps when you are already there).
    func warpPointer(to w: Window) {
        guard let f = w.actual ?? w.frame ?? AX.frame(w.element) else { return }
        let m = NSEvent.mouseLocation
        if f.contains(x: m.x, y: Self.primaryHeight - m.y) { return }
        let p = CGPoint(x: f.midX, y: f.midY)
        CGWarpMouseCursorPosition(p)
        // A warp sends no event, so apps never see the pointer leave: hover states and
        // tooltips (a menu bar icon's, say) stay up, frozen. Tell them it moved.
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    // MARK: - AX events

    fileprivate func handle(_ element: AXUIElement, _ notification: String, _ refcon: UnsafeMutableRawPointer?) {
        switch Refcon.decode(refcon) {
        case .app(let pid):
            guard let app = apps[pid] else { return }
            switch notification {
            case kAXWindowCreatedNotification:
                track(element, app)
            case kAXFocusedWindowChangedNotification:
                if let id = AX.windowID(element) { userFocused(id) }
            default: break
            }
        case .window(let id):
            guard let w = windows[id] else { return }
            switch notification {
            case kAXUIElementDestroyedNotification:
                untrack(id)
            case kAXWindowMiniaturizedNotification:
                if let tag = state.remove(id) { dormant[id] = tag; setNeedsRefresh() }
            case kAXWindowDeminiaturizedNotification:
                if let tag = dormant.removeValue(forKey: id) {
                    w.frame = nil
                    state.insert(id, tag: tag, floating: defaultFloating(w))
                    state.focusClient(id)
                    setNeedsRefresh()
                }
            case kAXWindowMovedNotification, kAXWindowResizedNotification:
                userMoved(w, resized: notification == kAXWindowResizedNotification)
                if let borders, !w.parked {
                    if drag?.id == id { borders.hide(id) }
                    else if DispatchTime.now().uptimeNanoseconds - w.wroteAt < 300_000_000,
                            NSEvent.pressedMouseButtons == 0 {
                        // Most likely the echo of our own write. Apps may still settle on a
                        // slightly different size, so check once, later, off the main thread.
                        checkBorderSoon(w)
                    } else if let f = AX.frame(w.element) { w.actual = f; borders.move(id, to: f) }
                }
            default: break
            }
        case nil: break
        }
    }

    // MARK: - Mouse drags of tiled windows

    func userMoved(_ w: Window, resized: Bool) {
        // Our own writes also fire these notifications; only a held mouse button means the user.
        guard NSEvent.pressedMouseButtons & 1 != 0, state.contains(w.id), !state.isFloating(w.id) else { return }
        if let d = drag {
            if resized && !d.resized { drag = (d.id, true, d.timer) }
            return
        }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [unowned self] _ in
            if NSEvent.pressedMouseButtons & 1 == 0 { finishDrag() }
        }
        RunLoop.main.add(timer, forMode: .common)
        drag = (w.id, resized, timer)
    }

    func finishDrag() {
        guard let d = drag else { return }
        d.timer.invalidate()
        drag = nil
        windows[d.id]?.frame = nil // snap back unless it moves
        if d.resized, let w = windows[d.id], let f = AX.frame(w.element),
           let s = state.screen(containing: f.midX, f.midY) {
            // Keep the new size: refit the other windows around it.
            state.resized(d.id, to: f.w, f.h, in: state.screens[s].area)
        } else if config.dragToSwap, !d.resized, state.contains(d.id) {
            let m = NSEvent.mouseLocation
            let x = m.x, y = Self.primaryHeight - m.y
            let plan = state.plan()
            if let target = plan.place.first(where: { $0.0 != d.id && $0.1.contains(x: x, y: y) })?.0 {
                windows[target]?.frame = nil
                state.swap(d.id, target)
            } else if let s = state.screen(containing: x, y),
                      state.tag(of: d.id) != state.workspaces[state.screens[s].workspace].tag {
                state.move(d.id, toTag: state.workspaces[state.screens[s].workspace].tag)
                state.focusClient(d.id)
            }
        }
        refresh()
    }

    // MARK: - Refresh

    public func setNeedsRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, refreshScheduled else { return }
            refreshScheduled = false
            refresh()
        }
    }

    /// Bring the screen in line with the model now.
    public func refresh() {
        let t0 = DispatchTime.now()
        let plan = state.plan()
        let t1 = DispatchTime.now()
        // Focus runs inside apply, in the focused app's own worker, alongside the other
        // apps' frame writes instead of after all of them.
        var focusTarget: Window?
        if let id = plan.focus, id != lastFocused { focusTarget = windows[id] }
        let writes = apply(plan, focusing: focusTarget)
        let t2 = DispatchTime.now()
        lastPlan = plan
        if state.currentWorkspaceIndex != lastWorkspace {
            lastWorkspace = state.currentWorkspaceIndex
            quietUntil = .now() + 0.5
        }

        var restacked = false
        if plan.raise != lastRaised {
            for id in plan.raise { if let w = windows[id] { AX.raise(w.element) } }
            lastRaised = plan.raise
            restacked = true
        }
        let t3 = DispatchTime.now()
        if let w = focusTarget {
            lastFocused = w.id
            state.recordFocus(w.id)
            if config.mouseFollowsFocus { warpPointer(to: w) }
            restacked = true
        }
        let t4 = DispatchTime.now()
        if let borders { updateBorders(borders, plan, restacked: restacked || writes > 0) }
        let t5 = DispatchTime.now()
        updateStatus()
        if !subscribers.isEmpty { emitStateEvents() }
        config.refreshHook?(self)
        let t6 = DispatchTime.now()
        stats.record(writes: writes, [t0, t1, t2, t3, t4, t5, t6])
        if debug, writes > 0 { log("refresh: \(writes) window(s) in \(Self.ms(since: t0))") }
    }

    enum Op {
        case frame(Rect)
        case park(x: Double, y: Double, saveFrame: Bool)
        case restore(Rect?)
        case focus(frontmost: Bool)
    }

    /// Apply a plan, writing only what changed. Returns the number of windows touched.
    func apply(_ plan: Plan<WindowID>, focusing target: Window? = nil) -> Int {
        var work: [pid_t: [(Window, Op)]] = [:]
        for (id, r) in plan.place {
            guard let w = windows[id] else { continue }
            if w.parked || !(w.frame?.approximatelyEquals(r) ?? false) {
                work[w.pid, default: []].append((w, .frame(r)))
            }
        }
        if !plan.hide.isEmpty {
            let corner = Self.parkingCorner(state.screens)
            for id in plan.hide {
                guard let w = windows[id], !w.parked else { continue }
                work[w.pid, default: []].append((w, .park(x: corner.x, y: corner.y, saveFrame: state.isFloating(id))))
            }
        }
        for id in plan.showFloating {
            guard let w = windows[id], w.parked else { continue }
            work[w.pid, default: []].append((w, .restore(w.floatingFrame)))
        }
        // Last in its app's queue: after the window has moved into place.
        if let t = target {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier != t.pid
            work[t.pid, default: []].append((t, .focus(frontmost: front)))
        }
        guard !work.isEmpty else { return 0 }
        let corner = Self.parkingCorner(state.screens)

        // Resolve everything workers need up front: they touch no shared mutable state.
        let jobs: [(app: AXUIElement, ops: [(Window, Op)])] = work.compactMap { pid, ops in
            apps[pid].map { ($0.element, ops) }
        }
        // Results go to a preallocated buffer, one slot per op.
        let total = jobs.reduce(0) { $0 + $1.ops.count }
        var saved = [Rect?](repeating: nil, count: total)
        var offsets = [Int](); offsets.reserveCapacity(jobs.count)
        var acc = 0
        for j in jobs { offsets.append(acc); acc += j.ops.count }

        let screens = state.screens
        let readBack = borders != nil
        saved.withUnsafeMutableBufferPointer { buf in
            let out = buf
            let run = { (i: Int) in
                let (appElement, ops) = jobs[i]
                AX.withoutEnhancedUI(appElement) {
                    for (k, (w, op)) in ops.enumerated() {
                        switch op {
                        case .frame(let r):
                            // A parked window kept its size: it sits in the corner at its old size,
                            // so coming back is usually a single position write.
                            let from = w.parked ? w.frame.map { Rect(x: corner.x, y: corner.y, w: $0.w, h: $0.h) } : w.frame
                            let sized = Self.setFrame(w, r, from: from, screens: screens)
                            if readBack {
                                // Only a size write can be rounded by the app; a move cannot.
                                if !sized, let a = w.actual { out[offsets[i] + k] = Rect(x: r.x, y: r.y, w: a.w, h: a.h) }
                                else { out[offsets[i] + k] = AX.frame(w.element) }
                            }
                        case .focus(let frontmost):
                            AX.set(w.element, kAXMainAttribute, kCFBooleanTrue)
                            AX.raise(w.element)
                            if frontmost { AX.set(appElement, kAXFrontmostAttribute, kCFBooleanTrue) }
                        case .park(let x, let y, let saveFrame):
                            if saveFrame { out[offsets[i] + k] = AX.frame(w.element) }
                            AX.setPosition(w.element, x: x, y: y)
                        case .restore(let r):
                            if let r { AX.setPosition(w.element, x: r.x, y: r.y) }
                        }
                    }
                }
            }
            if jobs.count == 1 { run(0) } else { DispatchQueue.concurrentPerform(iterations: jobs.count, execute: run) }
        }

        let now = DispatchTime.now().uptimeNanoseconds
        for (i, (_, ops)) in jobs.enumerated() {
            for (k, (w, op)) in ops.enumerated() {
                switch op {
                case .frame(let r): w.frame = r; w.parked = false; w.actual = saved[offsets[i] + k]; w.wroteAt = now
                case .park: w.parked = true; if let f = saved[offsets[i] + k] { w.floatingFrame = f }
                case .restore: w.parked = false
                case .focus: break
                }
            }
        }
        return target == nil ? total : total - 1
    }

    /// Write a frame with the fewest AX calls: position-only or size-only when possible.
    /// Returns whether the size was written.
    @discardableResult
    static func setFrame(_ w: Window, _ r: Rect, from old: Rect?, screens: [Screen]) -> Bool {
        let e = w.element
        guard let old else {
            // Unknown: size first so the move is not clamped, then size again in case the
            // destination display constrained it.
            AX.setSize(e, w: r.w, h: r.h); AX.setPosition(e, x: r.x, y: r.y); AX.setSize(e, w: r.w, h: r.h)
            return true
        }
        let moved = abs(old.x - r.x) > 1 || abs(old.y - r.y) > 1
        let resized = abs(old.w - r.w) > 1 || abs(old.h - r.h) > 1
        if moved && resized {
            let crossing = screens.firstIndex { $0.area.contains(x: old.midX, y: old.midY) }
                != screens.firstIndex { $0.area.contains(x: r.midX, y: r.midY) }
            if crossing { AX.setSize(e, w: r.w, h: r.h) }
            AX.setPosition(e, x: r.x, y: r.y)
            AX.setSize(e, w: r.w, h: r.h)
        } else if moved {
            AX.setPosition(e, x: r.x, y: r.y)
        } else if resized {
            AX.setSize(e, w: r.w, h: r.h)
        }
        return resized
    }

    func focus(_ w: Window) {
        AX.set(w.element, kAXMainAttribute, kCFBooleanTrue)
        AX.raise(w.element)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != w.pid, let app = apps[w.pid] {
            AX.set(app.element, kAXFrontmostAttribute, kCFBooleanTrue)
        }
        if config.mouseFollowsFocus { warpPointer(to: w) }
    }

    /// Re-read these windows' frames in one batch, off the main thread, and fix any border
    /// that is off. Coalesces the burst of notifications a relayout produces.
    func checkBorderSoon(_ w: Window) {
        pendingBorderChecks[w.id] = w
        guard !borderCheckScheduled else { return }
        borderCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            borderCheckScheduled = false
            let batch = Array(pendingBorderChecks.values)
            pendingBorderChecks.removeAll()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let frames = batch.map { AX.frame($0.element) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let borders else { return }
                    for (w, f) in zip(batch, frames) {
                        guard let f, windows[w.id] === w, !w.parked, drag?.id != w.id else { continue }
                        if !(w.actual?.approximatelyEquals(f) ?? false) { w.actual = f; borders.move(w.id, to: f) }
                    }
                }
            }
        }
    }

    // MARK: - Focus follows mouse

    func setupFocusFollowsMouse() {
        if config.focusFollowsMouse, mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [unowned self] _ in pointerMoved() }
        } else if !config.focusFollowsMouse, let m = mouseMonitor {
            NSEvent.removeMonitor(m)
            mouseMonitor = nil
        }
    }

    /// Runs on every pointer move, so the common case (still over the focused window, or
    /// over no managed window) is a few rect checks with no system calls.
    func pointerMoved() {
        guard drag == nil, NSEvent.pressedMouseButtons == 0 else { return }
        let m = NSEvent.mouseLocation
        let x = m.x, y = Self.primaryHeight - m.y
        guard let id = managedWindow(atX: x, y), id != lastFocused, id != state.focusedClient else { return }
        // Only if that window really is what is under the pointer: not a menu, popup,
        // Alfred, a notification, or another app's window on top of it.
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastHoverCheck > 100_000_000 else { // at most 10 checks a second
            if !hoverRetryPending { // the pointer may stop here: check again shortly
                hoverRetryPending = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.hoverRetryPending = false
                    self?.pointerMoved()
                }
            }
            return
        }
        lastHoverCheck = now
        guard hoverMayFocus(id, atX: x, y) else { return }
        state.noteFocused(id)
        // Focusing raises the window; keep floating windows above the tiled ones.
        if !state.isFloating(id), !lastPlan.showFloating.isEmpty { lastRaised = [] }
        refresh()
    }

    /// The managed, visible window whose frame contains the point: floating ones first,
    /// since they sit on top.
    func managedWindow(atX x: Double, _ y: Double) -> WindowID? {
        for id in lastPlan.showFloating.reversed() {
            if let f = windows[id]?.actual ?? windows[id]?.frame, f.contains(x: x, y: y) { return id }
        }
        for (id, r) in lastPlan.place {
            if (windows[id]?.actual ?? r).contains(x: x, y: y) { return id }
        }
        return nil
    }

    /// Is this window really what is under the pointer, and can it take focus without
    /// burying a dialog, System Settings or another floating window?
    ///
    /// Focusing a window activates its app, which brings the app's windows forward, and
    /// macOS ignores AXRaise for apps in the background: whatever gets covered cannot be
    /// lifted back. So hovering leaves such windows alone; a click or a key still goes there.
    func hoverMayFocus(_ id: WindowID, atX x: Double, _ y: Double) -> Bool {
        guard let target = windows[id],
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let me = getpid()
        let floating = state.isFloating(id)
        let tiles = Set(lastPlan.place.map(\.0).filter { !state.isFloating($0) })
        let appInFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
        let corner = Self.parkingCorner(state.screens)
        // Parked on a hidden workspace. A dialog drawn in a window with another ID (see
        // below) is recognised by its app having a parked window and by where it sits.
        func parked(_ wid: WindowID, _ pid: pid_t, _ r: Rect) -> Bool {
            if let w = windows[wid] { return w.parked }
            return r.contains(x: corner.x, y: corner.y)
                && (apps[pid]?.windows.contains { windows[$0]?.parked ?? false } ?? false)
        }
        var stack: [HoverStack.Entry] = []
        var foundTop = false
        for w in list { // front to back
            guard let b = w[kCGWindowBounds as String] as? [String: Double],
                  let bx = b["X"], let by = b["Y"], let bw = b["Width"], let bh = b["Height"],
                  let n = w[kCGWindowNumber as String] as? Int,
                  let pid = (w[kCGWindowOwnerPID as String] as? Int).map({ pid_t($0) }), pid != me else { continue }
            if let a = w[kCGWindowAlpha as String] as? Double, a <= 0 { continue }
            let wid = WindowID(n), r = Rect(x: bx, y: by, w: bw, h: bh)
            let normal = (w[kCGWindowLayer as String] as? Int) == 0
            if !foundTop, r.contains(x: x, y: y) {
                // A menu, panel or overlay is in the way, or another window is. macOS draws
                // some dialogs in a window with another ID than the one Accessibility
                // reports (Finder's "Empty Trash?"), so for those the app has to do.
                guard normal, wid == id || (floating && pid == target.pid && !tiles.contains(wid)) else { return false }
                foundTop = true
                if floating { return true }
            }
            guard normal else { continue }
            if wid == id || (pid == target.pid && !appInFront && tiles.contains(wid)) {
                stack.append(.init(r, .comesForward))
            } else if pid != target.pid, !tiles.contains(wid), bw >= 100, bh >= 60, !parked(wid, pid, r) {
                // Floating, or not managed at all, like a password prompt.
                stack.append(.init(r, .keepOnTop))
            }
        }
        return foundTop && !HoverStack.wouldBury(stack)
    }

    // MARK: - Borders

    func setupBorders() {
        if config.borders.enabled {
            if let b = borders { b.restyle(config.borders) } else { borders = Borders(config.borders) }
            lastBorderFocus = nil
        } else if let b = borders {
            b.removeAll()
            borders = nil
        }
    }

    func updateBorders(_ b: Borders, _ plan: Plan<WindowID>, restacked: Bool) {
        let focused = lastFocused
        var items: [(id: WindowID, rect: Rect, kind: Borders.Kind)] = []
        items.reserveCapacity(plan.place.count + plan.showFloating.count)
        for (id, r) in plan.place {
            guard let w = windows[id], drag?.id != id else { continue }
            let floating = state.isFloating(id)
            // Where the window really is: apps round sizes, and scratchpads can be dragged.
            let rect = w.actual ?? r
            items.append((id, rect, id == focused ? .active : (floating ? .floating : .inactive)))
        }
        for id in plan.showFloating {
            guard let w = windows[id] else { continue }
            if w.actual == nil || w.parked { w.actual = AX.frame(w.element) }
            guard let f = w.actual else { continue }
            items.append((id, f, id == focused ? .active : .floating))
        }
        let shown = b.update(items)
        if shown || restacked || focused != lastBorderFocus {
            // The focused window was raised last; keep every border directly above its window.
            var ids = items.map(\.id)
            if let focused, let i = ids.firstIndex(of: focused) { ids.remove(at: i); ids.append(focused) }
            b.reorder(ids)
            lastBorderFocus = focused
        }
    }

    // MARK: - Status bar

    func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let cell = item.button?.cell as? NSButtonCell {
            cell.wraps = false; cell.lineBreakMode = .byClipping; cell.usesSingleLineMode = true
        }
        let menu = NSMenu()
        menuDelegate = StatusMenu(self)
        menu.delegate = menuDelegate
        item.menu = menu
        statusItem = item
    }

    /// The menu is rebuilt each time it opens: every workspace with its apps (click one to
    /// go there), the current workspace's layouts, then the usual actions.
    func buildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let cur = state.currentWorkspaceIndex
        for (i, ws) in state.workspaces.enumerated() where !ws.isEmpty || i == cur {
            var seen = Set<String>()
            let apps = ws.clients.compactMap { windows[$0]?.info.appName }.filter { seen.insert($0).inserted }
            let title = apps.isEmpty ? ws.tag : "\(ws.tag)   \(apps.joined(separator: ", "))"
            let tag = ws.tag
            let mi = MenuAction(title, "") { [unowned self] in _ = try? perform(Invocation(.workspace(tag))) }
            mi.state = i == cur ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let layouts = state.currentWorkspace.layouts
        let header = NSMenuItem(title: "Layout (alt-space cycles)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for id in layouts.ids {
            let mi = MenuAction("  " + id, "") { [unowned self] in _ = try? perform(Invocation(.layoutSet(id))) }
            mi.state = id == layouts.currentID ? .on : .off
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        if let problem = configProblem {
            let mi = NSMenuItem(title: "⚠ " + problem, action: nil, keyEquivalent: "")
            mi.isEnabled = false
            menu.addItem(mi)
        }
        if let path = configPath {
            menu.addItem(MenuAction("Settings…", ",") { [unowned self] in
                if settingsWindow == nil { settingsWindow = SettingsController(path: path) }
                settingsWindow?.show()
            })
        }
        menu.addItem(MenuAction("Retile", "r") { [unowned self] in rescan() })
        menu.addItem(MenuAction("Reload Config", "l") { [unowned self] in try? reload() })
        menu.addItem(.separator())
        menu.addItem(MenuAction("Quit TesseraWM", "q") { [unowned self] in quit() })
    }

    /// One short line: the workspaces that have windows (plus the current one), with the
    /// current one highlighted, e.g. `1 2 [5]`. Details are in the menu.
    func updateStatus(force: Bool = false) {
        guard let button = statusItem?.button else { return }
        if force { lastStatus = "" }
        let cur = state.currentWorkspaceIndex
        let visible = Set(state.screens.map(\.workspace))
        var key = configProblem != nil ? "!" : ""
        var parts: [(String, Int)] = []   // tag, 0 = occupied, 1 = visible elsewhere, 2 = current
        for (i, ws) in state.workspaces.enumerated() where i == cur || !ws.isEmpty {
            let kind = i == cur ? 2 : (visible.contains(i) ? 1 : 0)
            parts.append((ws.tag, kind))
            key += "\(ws.tag):\(kind),"
        }
        guard key != lastStatus else { return }
        lastStatus = key

        let size = NSFont.systemFontSize(for: .small) + 1
        let normal = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let bold = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .heavy)
        let out = NSMutableAttributedString()
        if configProblem != nil {
            out.append(NSAttributedString(string: "⚠ ", attributes: [.font: normal, .foregroundColor: NSColor.systemYellow]))
        }
        for (n, (tag, kind)) in parts.enumerated() {
            if n > 0 { out.append(NSAttributedString(string: " ", attributes: [.font: normal])) }
            var attrs: [NSAttributedString.Key: Any] = [.font: kind == 2 ? bold : normal]
            switch kind {
            case 2: attrs[.underlineStyle] = NSUnderlineStyle.thick.rawValue
            case 1: attrs[.foregroundColor] = NSColor.labelColor
            default: attrs[.foregroundColor] = NSColor.secondaryLabelColor
            }
            out.append(NSAttributedString(string: tag, attributes: attrs))
        }
        button.attributedTitle = out
        button.toolTip = configProblem ?? "TesseraWM: workspace \(state.currentTag), layout \(state.currentWorkspace.layouts.currentID)"
    }

    // MARK: - Geometry

    static var primaryHeight: Double { Double(NSScreen.screens.first?.frame.height ?? 0) }

    /// Usable area of each display (minus menu bar and Dock) in AX coordinates, left to right.
    /// Every display's usable area, left to right, and whether it is the laptop's own.
    static func displays() -> [(area: Rect, builtin: Bool)] {
        let h = primaryHeight
        let all = NSScreen.screens.map { s -> (area: Rect, builtin: Bool) in
            let f = s.visibleFrame
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            return (Rect(x: f.minX, y: h - f.maxY, w: f.width, h: f.height), id.map { CGDisplayIsBuiltin($0) != 0 } ?? false)
        }
        return all.isEmpty ? [(Rect(x: 0, y: 0, w: 1440, h: 900), false)]
            : all.sorted { ($0.area.x, $0.area.y) < ($1.area.x, $1.area.y) }
    }

    /// Does this frame cover some display entirely, menu bar included? Ordinary windows
    /// cannot reach over the menu bar, so only overlays do.
    static func coversDisplay(_ f: Rect) -> Bool {
        let h = primaryHeight
        return NSScreen.screens.contains { s in
            let d = s.frame, top = h - d.maxY
            return f.x <= d.minX + 1 && f.y <= top + 1 && f.maxX >= d.maxX - 1 && f.maxY >= top + d.height - 1
        }
    }

    static func screenAreas() -> [Rect] {
        let h = primaryHeight
        let areas = NSScreen.screens.map { s -> Rect in
            let f = s.visibleFrame
            return Rect(x: f.minX, y: h - f.maxY, w: f.width, h: f.height)
        }
        return areas.isEmpty ? [Rect(x: 0, y: 0, w: 1440, h: 900)]
            : areas.sorted { ($0.x, $0.y) < ($1.x, $1.y) }
    }

    /// Where hidden windows go: the bottom-right corner of the right-most display, leaving
    /// one pixel on screen so macOS does not pull the window back. This is how workspaces
    /// work without disabling SIP or touching private Spaces APIs.
    static func parkingCorner(_ screens: [Screen]) -> (x: Double, y: Double) {
        let r = screens.max { $0.area.maxX < $1.area.maxX }!.area
        return (r.maxX - 1, r.maxY - 1)
    }

    static func ms(since t0: DispatchTime) -> String {
        String(format: "%.2fms", Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
    }

    func log(_ s: String) {
        FileHandle.standardError.write(Data("tessera: \(s)\n".utf8))
    }
}

// MARK: - AXObserver plumbing

/// We pass a tagged integer, not an object pointer, as the observer refcon so a late
/// notification can never touch freed memory: it is looked up and dropped if unknown.
private enum Refcon {
    case app(pid_t)
    case window(WindowID)
    static let windowFlag: UInt = 1 << 40

    static func forApp(_ pid: pid_t) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: UInt(pid))! }
    static func forWindow(_ id: WindowID) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(bitPattern: UInt(id) | windowFlag)!
    }
    static func decode(_ p: UnsafeMutableRawPointer?) -> Refcon? {
        guard let p else { return nil }
        let v = UInt(bitPattern: p)
        return v & windowFlag != 0 ? .window(WindowID(v & ~windowFlag)) : .app(pid_t(v))
    }
}

private let axCallback: AXObserverCallback = { _, element, notification, refcon in
    WindowManager.current?.handle(element, notification as String, refcon)
}

/// Timings of recent refreshes, per phase, for `tessera stats`. Costs a few clock reads.
struct RefreshStats {
    static let phases = ["plan", "apply+focus", "raise", "pointer", "borders", "rest", "total"]
    private var samples: [[Double]] = []   // ms per phase, last 256 refreshes that did work
    private(set) var refreshes = 0
    private(set) var idle = 0               // refreshes that wrote nothing and changed no focus

    mutating func record(writes: Int, _ t: [DispatchTime]) {
        refreshes += 1
        var ms = (1..<t.count).map { Double(t[$0].uptimeNanoseconds - t[$0 - 1].uptimeNanoseconds) / 1e6 }
        ms.append(Double(t.last!.uptimeNanoseconds - t[0].uptimeNanoseconds) / 1e6)
        if writes == 0 && ms[2] + ms[3] < 0.05 { idle += 1; return }
        var row = ms; row.append(Double(writes))
        samples.append(row)
        if samples.count > 256 { samples.removeFirst() }
    }

    mutating func reset() { samples = []; refreshes = 0; idle = 0 }

    var json: [String: Any] {
        func pct(_ xs: [Double], _ p: Double) -> Double {
            guard !xs.isEmpty else { return 0 }
            let s = xs.sorted(); return (s[min(s.count - 1, Int(Double(s.count - 1) * p))] * 1000).rounded() / 1000
        }
        var phases: [String: Any] = [:]
        for (i, name) in Self.phases.enumerated() {
            let xs = samples.map { $0[i] }
            phases[name] = ["p50_ms": pct(xs, 0.5), "p95_ms": pct(xs, 0.95), "max_ms": pct(xs, 1)]
        }
        return ["refreshes": refreshes, "idle": idle, "measured": samples.count,
                "windows_written": samples.reduce(0) { $0 + Int($1.last!) }, "phases": phases]
    }
}

/// Rebuilds the status menu each time it opens, so it is always current and costs
/// nothing while closed.
final class StatusMenu: NSObject, NSMenuDelegate {
    unowned let wm: WindowManager
    init(_ wm: WindowManager) { self.wm = wm }
    func menuNeedsUpdate(_ menu: NSMenu) { wm.buildMenu(menu) }
}

/// NSMenuItem with a closure.
private final class MenuAction: NSMenuItem {
    let action_: () -> Void
    init(_ title: String, _ key: String, _ f: @escaping () -> Void) {
        action_ = f
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { action_() }
}
