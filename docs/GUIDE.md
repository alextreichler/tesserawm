# TesseraWM guide

The full reference. The [README](../README.md) is the short version.

A fast, keyboard-driven tiling window manager for macOS, inspired by
[penrose](https://github.com/sminez/penrose). Like penrose, Tessera is a
**library** at heart, but day to day you configure it with a small TOML file that reloads
live, and drive it from a JSON CLI built for scripts and AI agents. It uses only Apple frameworks
(Accessibility, Carbon hotkeys, AppKit), has no dependencies, and does not need SIP
disabled.

```
Sources/
  TesseraCore/   pure model: Stack, StackSet, Layouts, KeyChord, TOML, commands, settings (tested)
  Tessera/       macOS backend: AX windows, observers, hotkeys, refresh engine, status bar, CLI, socket
  TesseraApp/    main.swift -> the `tessera` binary (window manager + CLI)
  TesseraBench/  micro-benchmarks for the refresh hot path
```

## Install

```sh
make test        # unit tests: model, layouts, config parser, command language, socket protocol
make run         # build ~/Applications/TesseraWM.app and launch it
make link        # put the `tessera` CLI on your PATH (~/.local/bin)
make autostart   # optional: start at login (launchd), `make unautostart` to undo
```

On first launch macOS asks for **Accessibility** permission (System Settings → Privacy &
Security → Accessibility). Tessera waits until it is granted. Ad-hoc signed builds change
signature on every rebuild, so macOS may forget the grant; set `TESSERA_SIGN_IDENTITY` to
a stable code-signing identity (a self-signed one is fine) to avoid re-granting.

`make autostart` installs a login item (`~/Library/LaunchAgents/dev.tessera.wm.plist`)
that starts Tessera at every login and restarts it if it crashes. Quitting it yourself
keeps it quit until the next login. It logs to `~/Library/Logs/Tessera.log`; check it
with `make autostart-status`. If another tiling window manager is running (AeroSpace,
yabai, Amethyst, paneru, GlazeWM, OmniWM), Tessera waits, showing ⏸ in the menu bar, and takes
over when that one quits, so the two never fight over windows.

`make debug` runs it in the foreground with per-keypress and per-refresh timings.
Quitting (menu bar → Quit, `mod-ctrl-shift-q`, `tessera quit`, or Ctrl-C) brings every
hidden window back on screen.

## Default keys

`mod` is Option unless you change it in the config.

| Key | Action | Key | Action |
|---|---|---|---|
| `ctrl-1..9` | view workspace | `ctrl-shift-1..9` | move window to workspace |
| `mod-j` / `mod-k` | focus down / up | `mod-shift-j` / `mod-shift-k` | swap down / up |
| `mod-return` | promote to main | `mod-shift-return` | new terminal |
| `mod-h` / `mod-l` | focused window smaller / bigger (`mod-=` resets) | `mod-,` / `mod-.` | more / fewer main windows |
| `mod-space` / `mod-shift-space` | next / previous layout | `mod-r` / `mod-m` | rotate / mirror layout |
| `mod-tab` / `mod-shift-tab` | previous window (any workspace) / previous workspace | `mod-[` / `mod-]` | cycle workspaces |
| `mod-w` / `mod-e` | focus prev / next screen | `mod-shift-w` / `mod-shift-e` | move window to prev / next screen |
| `mod-t` | toggle floating | `mod-shift-q` | close window |
| `mod-shift-r` | reload config | `mod-ctrl-shift-q` | quit Tessera |

If `ctrl-1..9` currently switch macOS Desktops, turn off "Switch to Desktop N" in System
Settings → Keyboard → Keyboard Shortcuts → Mission Control, or Tessera never sees them.

Drag a tiled window onto another to swap them, or onto another display to move it there.

## Configuring

The easiest way is the settings window: menu bar → **Settings…** (or `tessera settings`).
It edits the file described below, changing only the lines it needs.


One TOML file, `~/.config/tessera/tessera.toml`. It reloads as soon as you save it, and
anything you leave out uses the default. Run `tessera config init` to get an annotated
starter file. Run `tessera config check` to validate it: you get JSON with exact errors
and warnings, and a non-zero exit code when there are problems. A broken file never
takes effect; the previous config stays active and the menu bar shows ⚠.

```toml
mod = "alt"
terminal = "open -na Ghostty"
mouse-follows-focus = true
focus-follows-mouse = true                  # hovering a window focuses it

[gaps]
outer = 8
inner = 8

[layout]
cycle = ["columns", "main-left", "monocle", "grid"]   # also: rows, main-right, main-top, main-bottom, centered
main-ratio = 0.6
single-window-width = 0.7                  # a lone window on an external display: 70% wide, centred
                                            # (the laptop screen is filled unless single-window-on-laptop = true)

[keys]                                      # added to / overriding the defaults
"mod-f"       = "layout monocle"
"mod-shift-b" = "exec open -a Safari"
"mod-m"       = "none"                      # unbind a default

[[rules]]                                   # first match wins
app = "Slack"                               # bundle id or app name
workspace = "9"

[[rules]]
title = "(Settings|Preferences)$"           # regex
float = true
```

### Scratchpads

A scratchpad is a window you summon centred on whatever workspace you are on, and
dismiss with the same key: a terminal, notes, a music player. The first toggle runs its
command, and the window that command opens becomes the scratchpad. After that the key
shows it, focuses it if it is visible but unfocused, brings it over from another
workspace, or hides it when it is already focused.

```toml
[scratchpads.term]
command = "open -na Ghostty --args --title=scratch"
title = "^scratch$"        # optional: also adopt a matching window found at startup
width = 0.6                # fraction of the screen
height = 0.6

[keys]
"mod-grave" = "scratchpad term"
```

`app` (bundle id or name) and `title` (regex) narrow which new window is taken; with
neither, it is the first window to appear within 10 seconds of the launch. To make a
window that is already open play the part, focus it and run `tessera scratchpad claim term`.
`scratchpad release` turns it back into a normal window.

### Borders

A coloured outline in the gap around each window makes it obvious where one ends and the
next begins, and which one has focus.

```toml
[borders]
width = 4
radius = 10                     # match the window's corners; 0 for square
active-color = "#7aa2f7"        # "#rrggbb" or "#rrggbbaa"
inactive-color = "#414868"      # "none": outline only the focused window
floating-color = "#e0af68"      # unfocused floating windows and scratchpads
```

Borders are ordinary click-through windows of Tessera's own, placed in the gap and ordered
just above the window they outline, so no private APIs are involved. They are diffed like
frames: a refresh that changes nothing touches no border. Keep `gaps.inner` at least twice
the border width so neighbours do not overlap.

Key bindings, the CLI and batches all share one command language; `tessera commands`
lists it. Workspace changes need a restart; everything else applies live.

Prefer writing config in code, penrose-style? `Sources/TesseraApp/main.swift` shows how to
build a `Config` in Swift with custom closures, hooks and your own `Layout` types:

```swift
struct Columns: Layout {
    var name: String { "|||" }
    func layout(count: Int, focused: Int, in area: Rect) -> [Rect] { area.columns(count) }
}
```

## CLI and AI agents

`tessera` talks to the running window manager over a private Unix socket. It was built to
be easy for scripts and AI agents to drive. `tessera ai` prints a guide written for agents
(you can paste it into a Claude Code skill or a CLAUDE.md).

- **JSON in, JSON out.** `query`, `windows`, `workspaces` and `focused` return structured
  state with stable window IDs, frames, layouts and stacking order. Actions return where
  focus ended up, so an agent doesn't need a second query.
- **Self-describing.** `tessera commands --json` lists every command with its usage.
- **Dry runs.** Any command, or a whole batch, with `--dry-run` returns the resulting
  state without moving anything. This is cheap because the model is a pure value that
  gets copied.
- **Atomic batches.** `tessera batch` reads commands from stdin and validates all of them
  first. If any fails, none are applied. Then a single refresh moves everything at once.
- **Launch and wait.** `tessera exec --wait open -na Safari` replies with the new window,
  so an agent can place what it just opened.
- **Events.** `tessera subscribe focus window-added` streams JSON lines.
- **Clear failures.** Exit code 1 means the command failed, 2 a usage or config error,
  3 that Tessera isn't running. Errors name the valid choices.

```sh
tessera windows --app Safari
tessera move-to-workspace 3 --window 4242
echo '["workspace 2", "layout grid", "order 4242 5151"]' | tessera batch --dry-run
```

How penrose concepts map:

| penrose | Tessera |
|---|---|
| `Stack`, `StackSet` | `Stack`, `StackSet` (same zipper design, screens → workspaces → stacks) |
| `Layout` trait + `Message` | `Layout` protocol + `LayoutMessage`; layouts are value types, one copy per workspace |
| `MainAndStack`, `Monocle`, `Grid`, `CenteredMain` | same names |
| `LayoutTransformer` (`Gaps`, `ReflectHorizontal`, `ReserveTop`) | `LayoutTransformer` (`Gaps`, `ReflectHorizontal/Vertical`, `ReserveEdges`) |
| `map!{ "M-j" => ... }` key bindings | `[keys]` in TOML, or Swift closures |
| `ManageHook`, `RefreshHook`, `StartupHook` | `[[rules]]`, plus `manageHook`, `refreshHook`, `startupHook` in Swift |

## Performance

`tessera stats` reports recent refresh timings per phase (p50/p95/max), measured on your own
windows; `tessera stats --reset` starts over. On a MacBook with six windows, switching
workspaces takes about 5ms: windows coming back from a hidden workspace keep their size, so
they need a single position write, and focusing the new window runs in parallel with the
other apps' moves. Resizing is bounded by how fast each app redraws (~15ms per window for
Chrome or Electron apps).

The X11 model penrose uses doesn't carry over to macOS: every window operation is a
synchronous IPC call into the owning app. Tessera is built around keeping those calls few
and never letting one block another:

- **Event driven.** AXObserver and NSWorkspace notifications only. No polling, except a
  60 Hz check of the mouse button that runs only while you drag a tiled window.
- **Coalesced.** Any burst of events in one run-loop turn produces a single refresh.
  Hotkeys refresh right away rather than waiting for the next turn.
- **Diffed.** A window gets an AX write only when its target frame changed. Moves use
  position-only or size-only writes when that is enough. Raise and park are diffed too,
  so a no-op refresh makes zero AX calls.
- **Parallel and bounded.** Frame writes fan out one worker per app, so a slow app can't
  hold up the rest. Every AX call has a 250 ms messaging timeout, so a hung app can't
  freeze the WM.
- **No animation penalty.** `AXEnhancedUserInterface` is switched off around writes, which
  removes the animated resizes in Chromium and Electron apps.
- **Cheap hotkeys.** Carbon `RegisterEventHotKey` lets the window server match chords, so
  Tessera never sees ordinary typing and needs no Input Monitoring permission.
- **A cheap model.** `make bench` on an M-series Mac: computing a full plan for 200
  windows across 9 workspaces and 2 screens takes about 10 µs, and an empty refresh under
  1 µs. That is noise next to a single AX call.

## How workspaces work

macOS gives no public API for creating or switching Spaces. Tessera keeps its own
workspaces and parks windows from hidden ones in the bottom-right corner of the display,
with 1px still on screen so macOS leaves them there. This is the same approach AeroSpace
uses, and it is why Tessera needs neither SIP changes nor private SkyLight calls. The one
private call it does make is `_AXUIElementGetWindow`, to get stable window IDs; Rectangle,
Amethyst, yabai and AeroSpace all use it too.

Recommended macOS settings: one native Space per display, and turn off "Automatically
rearrange Spaces based on most recent use".

## Known limitations

- Native fullscreen windows are left alone, since they live on their own Space.
- `focus-follows-mouse` focuses a window when the pointer is over it, but only if it is really the topmost thing there (not under a menu, popup or Alfred), and never mid-drag. Nor does it focus a window when that would bury a dialog, System Settings or another floating window lying over it: macOS cannot put those back on top, so they stay until you close them or click the window behind. `mouse-follows-focus` works the other way round: it moves the pointer to the window you focus with the keyboard.
- Resizing a tiled window with the mouse keeps the new size and refits its neighbours, but
  only along the axis the layout can change (width in columns, height in rows).
- Key codes assume an ANSI layout for the punctuation keys.
- Borders follow a window when Tessera or the app moves it, and when you drag a floating
  window, but they are hidden while you drag a tiled one. Where a floating window overlaps
  a tiled one, the tiled window's border can show on top of the floating window.
