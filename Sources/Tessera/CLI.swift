import Foundation
import TesseraCore

/// The `tessera` command: starts the window manager, or talks to the running one.
///
/// Exit codes: 0 ok, 1 the command failed, 2 usage or config error, 3 Tessera not running.
public enum TesseraCLI {
    public static func main(_ argv: [String] = CommandLine.arguments) -> Int32 {
        var args = Array(argv.dropFirst())
        var configPath = Config.defaultPath
        let compact = args.contains("--compact")
        args.removeAll { $0 == "--compact" }
        if let i = args.firstIndex(of: "--config") {
            guard i + 1 < args.count else { return usage("--config needs a path") }
            configPath = args[i + 1]
            args.removeSubrange(i...(i + 1))
        }

        // Launched from Finder/`open`/launchd with no arguments: be the window manager.
        guard let cmd = args.first else {
            if getppid() == 1 { start(configPath) }
            print(help)
            return 0
        }

        switch cmd {
        case "start": start(configPath)
        case "help", "--help", "-h": print(help); return 0
        case "version", "--version": print(TesseraVersion.current); return 0
        case "ai": print(aiGuide); return 0
        case "commands": return commands(json: args.contains("--json"), compact: compact)
        case "config": return config(Array(args.dropFirst()), path: configPath, compact: compact)
        case "subscribe": return subscribe(args)
        case "batch":
            let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            return send(args, input: input, compact: compact)
        default:
            return send(args, input: nil, compact: compact)
        }
    }

    static func start(_ path: String) -> Never {
        var config: Config
        do {
            config = try Config.load(path: path)
        } catch {
            FileHandle.standardError.write(Data("tessera: config error in \(path): \(error)\ntessera: starting with defaults\n".utf8))
            config = Config(settings: Settings())
            config.warnings.append("config error: \(error)")
        }
        WindowManager(config, configPath: path).run()
    }

    // MARK: - Talking to the running WM

    static func send(_ args: [String], input: String?, compact: Bool) -> Int32 {
        do {
            let resp = try IPCClient.request(args, input: input)
            if resp["ok"] as? Bool == true {
                if let r = resp["result"], !(r is NSNull) { output(r, compact: compact) }
                return 0
            }
            err(resp["error"] as? String ?? "unknown error")
            return 1
        } catch IPCClient.Failure.notRunning {
            err("Tessera is not running. Start it with `open ~/Applications/TesseraWM.app` (or `tessera start`).")
            return 3
        } catch {
            err("lost connection to Tessera")
            return 1
        }
    }

    static func subscribe(_ args: [String]) -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            try IPCClient.stream(args) { line in
                FileHandle.standardOutput.write(line)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
            return 0
        } catch IPCClient.Failure.notRunning {
            err("Tessera is not running.")
            return 3
        } catch {
            return 1
        }
    }

    // MARK: - Local commands (no running WM needed)

    static func commands(json: Bool, compact: Bool) -> Int32 {
        if json {
            output(Command.specs.map { ["name": $0.name, "usage": $0.usage, "summary": $0.summary, "accepts_window": $0.acceptsWindow] },
                   compact: compact)
        } else {
            for s in Command.specs { print("  \(s.usage.padded(44)) \(s.summary)") }
        }
        return 0
    }

    static func config(_ args: [String], path: String, compact: Bool) -> Int32 {
        switch args.first ?? "check" {
        case "path":
            print(path)
            return 0
        case "check":
            let p = args.count > 1 ? args[1] : path
            guard FileManager.default.fileExists(atPath: p) else {
                output(["path": p, "exists": false, "valid": true, "warnings": [] as [String],
                        "note": "no config file; defaults are in use. Create one with `tessera config init`."], compact: compact)
                return 0
            }
            do {
                let s = try Settings.parse(try String(contentsOfFile: p, encoding: .utf8))
                let c = Config(settings: s)
                output(["path": p, "exists": true, "valid": true, "warnings": c.warnings,
                        "keys": c.bindings.count, "rules": s.rules.count, "workspaces": s.workspaces,
                        "layouts": s.layoutCycle, "scratchpads": c.scratchpads.map(\.name),
                        "borders": s.borders.enabled ? ["width": s.borders.width, "active": s.borders.active.description,
                                                        "inactive": s.borders.inactive?.description ?? "none"] as [String: Any] : false],
               compact: compact)
                return c.warnings.isEmpty ? 0 : 1
            } catch {
                output(["path": p, "exists": true, "valid": false, "error": "\(error)"], compact: compact)
                return 2
            }
        case "init":
            let force = args.contains("--force")
            if FileManager.default.fileExists(atPath: path) && !force {
                err("\(path) already exists (use --force to overwrite)")
                return 1
            }
            do {
                try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true)
                try Settings.template.write(toFile: path, atomically: true, encoding: .utf8)
                print(path)
                return 0
            } catch {
                err("could not write \(path): \(error)")
                return 1
            }
        case "default":
            print(Settings.template)
            return 0
        default:
            return usage("config path|check [file]|init [--force]|default")
        }
    }

    // MARK: - Output

    static func output(_ obj: Any, compact: Bool) {
        if JSONSerialization.isValidJSONObject(obj) {
            FileHandle.standardOutput.write(IPC.encode(obj, pretty: !compact))
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            print(obj)
        }
    }

    static func err(_ m: String) { FileHandle.standardError.write(Data("tessera: \(m)\n".utf8)) }

    static func usage(_ m: String) -> Int32 { err(m); return 2 }

    // MARK: - Text

    static let help = """
    tessera \(TesseraVersion.current): a tiling window manager for macOS

    USAGE
      tessera start                     run the window manager (the app does this for you)
      tessera <command> [--dry-run]     run a command in the running window manager
      tessera query                     full state as JSON: screens, workspaces, windows
      tessera windows [filters]         windows as JSON (--app, --title REGEX, --workspace, --visible, --floating)
      tessera workspaces | focused      just those parts of the state
      tessera batch [--dry-run]         run commands from stdin atomically, in one refresh
      tessera subscribe [events...]     stream JSON events: focus, workspace, layout, window-added, window-removed
      tessera commands [--json]         list every command
      tessera settings                  open the settings window (also in the menu bar)
      tessera stats [--reset]           refresh timings per phase (plan, apply+focus, raise, pointer, borders)
      tessera config path|check|init    find, validate or create the config file
      tessera ai                        a guide for AI agents driving Tessera

    OPTIONS
      --config PATH   config file (default: $TESSERA_CONFIG or ~/.config/tessera/tessera.toml)
      --compact       one-line JSON output
      --window ID     act on this window instead of the focused one (where the command allows)

    COMMANDS
    \(Command.specs.map { "  " + $0.usage.padded(44) + " " + $0.summary }.joined(separator: "\n"))

    EXIT CODES
      0 ok · 1 command failed · 2 usage or config error · 3 Tessera is not running
    """

    static let aiGuide = """
    # Driving Tessera from an AI agent

    Tessera is a tiling window manager for macOS. Everything it can do is available
    from the `tessera` CLI, which talks to the running window manager over a local socket.
    Output is JSON on stdout; errors are one line on stderr with a non-zero exit code
    (1 command failed, 2 usage/config error, 3 not running).

    ## Model
    - Screens (numbered from 1, left to right) each show one workspace.
    - Workspaces have a tag (e.g. "1".."9"), an ordered list of windows, and a layout.
      The first tiled window is the "main" window; the layout places the rest.
    - Windows have a stable numeric `id` (the macOS window id). Use ids, not titles,
      to target windows; titles change.
    - Floating windows are not tiled and keep their own frame.
    - Scratchpads are named floating windows that are toggled onto the current workspace
      and hidden again. A hidden one has `"workspace": null` and a `"scratchpad"` name;
      `query` also lists them under `scratchpads`.

    ## Look before you act
        tessera query                         # everything
        tessera windows --app Safari          # filter: --app, --title REGEX, --workspace TAG, --visible, --floating
        tessera focused
        tessera commands --json               # every command with usage

    ## Act
    Every command also accepts --dry-run: it returns the resulting state without
    changing anything. Prefer a dry run before rearranging many windows.
        tessera focus 4242                    # focus a window by id (switches workspace if needed)
        tessera move-to-workspace 3 --window 4242
        tessera workspace 3
        tessera layout grid                   # main-left, main-right, main-top, main-bottom, monocle, grid, centered
        tessera order 4242 5151 6060          # put these first, in this order (first = main)
        tessera float on --window 4242
        tessera exec --wait open -na Safari   # run a command; replies with the new window's JSON (10s timeout)
        tessera scratchpad term               # toggle a scratchpad ([scratchpads.term] in the config)
        tessera scratchpad claim term --window 4242   # make an existing window play it

    ## Many changes at once
    `batch` reads commands from stdin (a JSON array, or one per line). All are validated
    first; if any fails, none are applied. Then one refresh applies them together.
        echo '[["move-to-workspace","2","--window","4242"],
               ["move-to-workspace","2","--window","5151"],
               "workspace 2", "layout main-left", "order 4242 5151"]' | tessera batch --dry-run
    Drop --dry-run to apply. The result includes the new state.

    ## Watch
        tessera subscribe focus window-added  # one JSON object per line, until interrupted

    ## Config
    The config file (`tessera config path`) is TOML and reloads automatically when saved.
    Validate edits with `tessera config check` (JSON with errors and warnings); see the
    annotated defaults with `tessera config default`.

    ## Etiquette
    - `close` presses the window's close button: apps may prompt to save. Do not close
      windows the user did not ask about.
    - Moving windows is cheap and reversible; prefer it to closing or quitting apps.
    - `quit` stops the window manager. Avoid it unless asked.
    """
}

private extension String {
    func padded(_ n: Int) -> String { count >= n ? self : self + String(repeating: " ", count: n - count) }
}
