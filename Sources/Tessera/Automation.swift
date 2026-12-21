import AppKit
import ApplicationServices
import TesseraCore

public enum TesseraVersion {
    public static let current = "0.3.0"
}

/// What subscribers get diffed on every refresh.
struct EventState: Equatable {
    var focused: WindowID?
    var workspace: String
    var visible: [String]
    var layout: String
}

/// The automation surface: CLI requests, JSON snapshots, dry runs, events, config watching.
extension WindowManager {

    // MARK: - Server

    func startServer() {
        let srv = IPCServer { [unowned self] args, input, conn in handleRequest(args, input, conn) }
        do {
            try srv.start()
            server = srv
        } catch let e as IPCServer.StartError {
            if case .alreadyRunning = e { log("\(e); exiting"); exit(1) }
            log("CLI disabled: \(e)")
        } catch {
            log("CLI disabled: \(error)")
        }
    }

    func handleRequest(_ raw: [String], _ input: String?, _ conn: Connection) {
        var args = raw
        let dryRun = args.contains("--dry-run")
        args.removeAll { $0 == "--dry-run" }
        func ok(_ r: Any) { conn.reply(["ok": true, "result": r]) }
        func fail(_ m: String) { conn.reply(["ok": false, "error": m]) }
        guard let name = args.first else { return fail("empty request") }

        switch name {
        case "ping":
            ok(["version": TesseraVersion.current, "pid": Int(getpid()), "config": configPath.map { $0 as Any } ?? NSNull()])
        case "stats":
            if args.contains("--reset") { stats.reset() }
            ok(stats.json)
        case "settings":
            guard let path = configPath else { conn.reply(["ok": false, "error": "no config file: this Tessera was configured in Swift"]); return }
            if settingsWindow == nil { settingsWindow = SettingsController(path: path) }
            settingsWindow?.show()
            ok(["opened": "settings"])
        case "query", "state":
            ok(snapshot(of: state, live: true))
        case "windows":
            do { ok(try filteredWindows(Array(args.dropFirst()))) } catch { fail("\(error)") }
        case "workspaces":
            ok(snapshot(of: state, live: false)["workspaces"]!)
        case "focused":
            ok(state.focusedClient.flatMap { windowJSON($0, in: state, live: true) } ?? NSNull())
        case "subscribe":
            let wanted = Set(args.dropFirst())
            let known: Set<String> = ["focus", "workspace", "layout", "window-added", "window-removed"]
            if let bad = wanted.subtracting(known).first {
                return fail("unknown event '\(bad)'. Events: \(known.sorted().joined(separator: ", "))")
            }
            if subscribers.isEmpty { lastEventState = eventState() }
            subscribers.append((conn, wanted))
            conn.send(["event": "subscribed", "events": wanted.isEmpty ? known.sorted() : wanted.sorted()])
        case "batch":
            runBatch(input ?? "", dryRun: dryRun, conn)
        default:
            do {
                let inv = try Invocation(arguments: args)
                if dryRun {
                    var s = state
                    let effect = try s.apply(inv)
                    return ok(["dry_run": true, "effects": effect.map { [describe($0)] } ?? [], "state": snapshot(of: s, live: false)])
                }
                if inv.command == .quit {
                    ok(["quitting": true])
                    quit()
                }
                if case .exec(let cmd, true) = inv.command {
                    spawn(cmd)
                    waitForWindow(conn)
                    return
                }
                try perform(inv)
                refreshNow()
                ok(actionResult())
            } catch {
                fail("\(error)")
            }
        }
    }

    func refreshNow() {
        refreshScheduled = false
        refresh()
    }

    /// Small result for actions: where focus ended up, so agents need not re-query.
    func actionResult() -> [String: Any] {
        [
            "workspace": state.currentTag,
            "layout": state.currentWorkspace.layouts.currentID,
            "focused": state.focusedClient.flatMap { windowJSON($0, in: state, live: false) } ?? NSNull(),
        ]
    }

    // MARK: - Batches

    /// Input is a JSON array of commands (strings or argument arrays) or one command per
    /// line (`#` comments allowed). All commands are validated against a copy of the model
    /// first; if any fails, nothing is applied. Then one refresh applies everything at once.
    func runBatch(_ input: String, dryRun: Bool, _ conn: Connection) {
        var invocations: [Invocation] = []
        do {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [Any] {
                for (i, item) in json.enumerated() {
                    do {
                        if let s = item as? String { invocations.append(try Invocation(parsing: s)) }
                        else if let a = item as? [String] { invocations.append(try Invocation(arguments: a)) }
                        else { throw CommandError("must be a string or an array of strings") }
                    } catch { throw CommandError("command \(i + 1): \(error)") }
                }
            } else {
                for (i, line) in input.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let l = line.trimmingCharacters(in: .whitespaces)
                    if l.isEmpty || l.hasPrefix("#") { continue }
                    do { invocations.append(try Invocation(parsing: l)) } catch { throw CommandError("line \(i + 1): \(error)") }
                }
            }
            guard !invocations.isEmpty else { throw CommandError("batch is empty: pass commands on stdin") }

            var s = state
            var effects: [Effect] = []
            for (i, inv) in invocations.enumerated() {
                do { if let e = try s.apply(inv) { effects.append(e) } }
                catch { throw CommandError("command \(i + 1) failed, nothing was applied: \(error)") }
            }
            if dryRun {
                conn.reply(["ok": true, "result": [
                    "dry_run": true, "commands": invocations.count,
                    "effects": effects.map(describe), "state": snapshot(of: s, live: false),
                ]])
                return
            }
            state = s
            for e in effects {
                if case .exec(let c, _) = e { spawn(c) } else { try run(e) }
            }
            refreshNow()
            conn.reply(["ok": true, "result": ["applied": invocations.count, "effects": effects.map(describe),
                                               "state": snapshot(of: state, live: false)]])
        } catch {
            conn.reply(["ok": false, "error": "\(error)"])
        }
    }

    func describe(_ e: Effect) -> String {
        switch e {
        case .close(let id): return "close \(id)"
        case .launchScratchpad(let n): return "launch scratchpad \(n)"
        case .exec(let c, _): return "exec \(c)"
        case .reload: return "reload"
        case .retile: return "retile"
        case .quit: return "quit"
        }
    }

    // MARK: - exec --wait

    func waitForWindow(_ conn: Connection) {
        windowWaiters.append(conn)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak conn] in
            guard let self, let conn, let i = windowWaiters.firstIndex(where: { $0 === conn }) else { return }
            windowWaiters.remove(at: i)
            conn.reply(["ok": false, "error": "no new window appeared within 10s"])
        }
    }

    /// Called whenever a window enters the model.
    func windowAppeared(_ w: Window) {
        guard !windowWaiters.isEmpty || !subscribers.isEmpty else { return }
        let json = windowJSON(w.id, in: state, live: false) ?? ["id": w.id]
        for c in windowWaiters { c.reply(["ok": true, "result": json]) }
        windowWaiters.removeAll()
        if !subscribers.isEmpty { broadcast(["event": "window-added", "window": json]) }
    }

    // MARK: - Events

    func eventState() -> EventState {
        EventState(focused: state.focusedClient, workspace: state.currentTag,
                   visible: state.screens.map { state.workspaces[$0.workspace].tag },
                   layout: state.currentWorkspace.layouts.currentID)
    }

    func emitStateEvents() {
        let now = eventState()
        defer { lastEventState = now }
        guard let last = lastEventState, last != now else { return }
        if now.workspace != last.workspace || now.visible != last.visible {
            broadcast(["event": "workspace", "workspace": now.workspace, "visible": now.visible,
                       "screen": state.focusedScreen + 1])
        }
        if now.focused != last.focused {
            broadcast(["event": "focus", "window": now.focused.flatMap { windowJSON($0, in: state, live: false) } ?? NSNull()])
        }
        if now.layout != last.layout && now.workspace == last.workspace {
            broadcast(["event": "layout", "workspace": now.workspace, "layout": now.layout])
        }
    }

    func broadcast(_ event: [String: Any]) {
        guard let name = event["event"] as? String else { return }
        subscribers.removeAll { sub in
            if !sub.events.isEmpty && !sub.events.contains(name) { return sub.conn.isClosed }
            return !sub.conn.send(event)
        }
    }

    // MARK: - Snapshots

    /// The whole model as JSON. `live` re-reads titles and floating frames from the apps
    /// (accurate, a few ms); otherwise cached values are used (used for dry runs, events).
    func snapshot(of s: StackSet<WindowID>, live: Bool) -> [String: Any] {
        let plan = s.plan()
        var frames: [WindowID: Rect] = [:]
        frames.reserveCapacity(plan.place.count)
        for (id, r) in plan.place { frames[id] = r }

        var wins: [[String: Any]] = []
        for (wi, ws) in s.workspaces.enumerated() {
            for id in ws.clients {
                if let j = windowJSON(id, in: s, live: live, frames: frames, workspaceIndex: wi) { wins.append(j) }
            }
        }
        for id in s.stashed.sorted() {
            guard let w = windows[id] else { continue }
            var j = baseJSON(w, live: live)
            j["workspace"] = NSNull(); j["visible"] = false; j["floating"] = true; j["focused"] = false
            j["frame"] = NSNull(); j["scratchpad"] = s.scratchpadName(of: id) ?? NSNull()
            wins.append(j)
        }
        for (id, tag) in dormant.sorted(by: { $0.key < $1.key }) {
            guard let w = windows[id] else { continue }
            var j = baseJSON(w, live: live)
            j["workspace"] = tag; j["visible"] = false; j["floating"] = false; j["focused"] = false
            j["frame"] = NSNull(); j["minimized_or_hidden"] = true
            wins.append(j)
        }

        let workspaces: [[String: Any]] = s.workspaces.enumerated().map { wi, ws in
            let screen = s.screenShowing(workspace: wi)
            return [
                "tag": ws.tag,
                "visible": screen != nil,
                "current": wi == s.currentWorkspaceIndex,
                "screen": screen.map { $0 + 1 } ?? NSNull(),
                "layout": ws.layouts.currentID,
                "layouts": ws.layouts.ids,
                "windows": ws.clients,
                "focused": ws.stack?.focus ?? NSNull(),
            ] as [String: Any]
        }
        let screens: [[String: Any]] = s.screens.enumerated().map { i, sc in
            ["screen": i + 1, "frame": rectJSON(sc.area), "workspace": s.workspaces[sc.workspace].tag,
             "focused": i == s.focusedScreen]
        }
        return [
            "focused": [
                "screen": s.focusedScreen + 1,
                "workspace": s.currentTag,
                "window": s.focusedClient ?? NSNull(),
            ] as [String: Any],
            "screens": screens,
            "workspaces": workspaces,
            "windows": wins,
            "scratchpads": config.scratchpads.map { sp -> [String: Any] in
                let id = s.scratchpads[sp.name]
                return ["name": sp.name, "window": id ?? NSNull(),
                        "visible": id.map { s.isVisible($0) } ?? false,
                        "command": sp.spec.command ?? NSNull()]
            },
            "config": ["path": configPath.map { $0 as Any } ?? NSNull(), "warnings": config.warnings] as [String: Any],
        ]
    }

    func windowJSON(_ id: WindowID, in s: StackSet<WindowID>, live: Bool,
                    frames: [WindowID: Rect]? = nil, workspaceIndex: Int? = nil) -> [String: Any]? {
        guard let w = windows[id], let wi = workspaceIndex ?? s.tag(of: id).flatMap(s.workspaceIndex(tag:)) else { return nil }
        let ws = s.workspaces[wi]
        let visible = s.screenShowing(workspace: wi) != nil
        let floating = s.isFloating(id)
        var j = baseJSON(w, live: live)
        j["workspace"] = ws.tag
        j["index"] = ws.clients.firstIndex(of: id) ?? 0
        j["floating"] = floating
        j["visible"] = visible
        j["focused"] = id == s.focusedClient
        j["scratchpad"] = s.scratchpadName(of: id) ?? NSNull()
        let frame: Rect?
        if !visible { frame = nil }
        else if floating { frame = live ? AX.frame(w.element) : w.frame }
        else { frame = (frames ?? Dictionary(uniqueKeysWithValues: s.plan().place.map { ($0.0, $0.1) }))[id] }
        j["frame"] = frame.map(rectJSON) ?? NSNull()
        return j
    }

    func baseJSON(_ w: Window, live: Bool) -> [String: Any] {
        [
            "id": w.id,
            "app": w.info.appName,
            "bundle_id": w.info.bundleID ?? NSNull(),
            "pid": Int(w.pid),
            "title": live ? ((AX.get(w.element, kAXTitleAttribute) as String?) ?? w.info.title) : w.info.title,
        ]
    }

    func rectJSON(_ r: Rect) -> [String: Any] {
        ["x": Int(r.x.rounded()), "y": Int(r.y.rounded()), "w": Int(r.w.rounded()), "h": Int(r.h.rounded())]
    }

    /// `windows [--app NAME] [--title REGEX] [--workspace TAG] [--visible] [--floating]`
    func filteredWindows(_ args: [String]) throws -> [[String: Any]] {
        var app: String?, title: NSRegularExpression?, tag: String?, onlyVisible = false, onlyFloating = false
        var it = args.makeIterator()
        while let a = it.next() {
            switch a {
            case "--app": app = it.next()
            case "--title":
                guard let p = it.next() else { throw CommandError("--title needs a regex") }
                title = try NSRegularExpression(pattern: p, options: .caseInsensitive)
            case "--workspace": tag = it.next()
            case "--visible": onlyVisible = true
            case "--floating": onlyFloating = true
            default: throw CommandError("unknown option '\(a)'. Use --app, --title, --workspace, --visible, --floating")
            }
        }
        let all = (snapshot(of: state, live: true)["windows"] as? [[String: Any]]) ?? []
        return all.filter { w in
            if let app {
                let a = (w["app"] as? String ?? "").lowercased(), b = (w["bundle_id"] as? String ?? "").lowercased()
                if a != app.lowercased() && b != app.lowercased() { return false }
            }
            if let title {
                let t = w["title"] as? String ?? ""
                if title.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) == nil { return false }
            }
            if let tag, (w["workspace"] as? String) != tag { return false }
            if onlyVisible, (w["visible"] as? Bool) != true { return false }
            if onlyFloating, (w["floating"] as? Bool) != true { return false }
            return true
        }
    }

    // MARK: - Config file watching

    /// Reload when the config file changes. Watches the directory too, because editors
    /// usually save by writing a new file and renaming it over the old one.
    func watchConfig() {
        guard let path = configPath else { return }
        configWatchers.forEach { $0.cancel() }
        configWatchers = []
        configStamp = stamp(path)
        let dir = (path as NSString).deletingLastPathComponent
        for target in [dir, path] {
            let fd = open(target, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
            src.setEventHandler { [unowned self] in configMayHaveChanged() }
            src.setCancelHandler { Darwin.close(fd) }
            src.resume()
            configWatchers.append(src)
        }
    }

    func configMayHaveChanged() {
        guard let path = configPath else { return }
        // Debounce: editors often write in several steps.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            let now = stamp(path)
            guard now != configStamp else { return }
            configStamp = now
            if now != nil { try? reload() }
            watchConfig() // the file may be a new inode now
        }
    }

    func stamp(_ path: String) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\(a[.size] ?? 0)-\(a[.systemFileNumber] ?? 0)"
    }
}
