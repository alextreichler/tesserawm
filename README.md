<p align="center"><img src="Resources/AppIcon.png" width="128" alt="TesseraWM icon"></p>

# TesseraWM

TesseraWM (Tessera for short) is a small, fast tiling window manager for macOS, written in
[Blood](https://github.com/anomalyco/blood) with a thin Objective-C layer over Apple's own frameworks.
It doesn't need SIP turned off.

It's a personal project, inspired by [penrose](https://github.com/sminez/penrose), the Rust
window manager library: a pure, tested model of screens, workspaces and windows, with layouts
you can swap out. I built it to fit how I work. It's MIT licensed, so take it, fork it,
rip parts out, and hack on it however you like.

## What it does

- Automatic tiling layouts: columns, main and stack, monocle, grid, centered.
- Nine workspaces, switched instantly. There are no macOS Spaces involved.
- Borders around windows, scratchpads, and drag-to-swap.
- A settings window, backed by a plain TOML file that reloads as soon as you save it.
- A JSON command-line tool built for scripts and AI agents, with dry runs and all-or-nothing batches.

## Install

```sh
make run         # build ~/Applications/TesseraWM.app and launch it
make link        # put the `tessera` CLI on your PATH
make autostart   # optional: start at login
```

When it first starts, grant **Accessibility** permission (System Settings → Privacy & Security).
It needs macOS 13 or later, the Xcode Command Line Tools and the Blood compiler
([how to install it](https://github.com/anomalyco/blood#readme)). Blood is young and still changing: this
builds with **0.0.23**, and other versions may not work.

TesseraWM was first written in Swift. That version is at the
[`swift-final`](https://github.com/alextreichler/tesserawm/tree/swift-final) tag.

## Keys (defaults)

| | |
|---|---|
| `ctrl-1..9` | go to workspace |
| `ctrl-shift-1..9` | move window to workspace |
| `alt-j` / `alt-k` | focus next / previous |
| `alt-tab` | back to the window you were in before |
| `alt-shift-j` / `alt-shift-k` | swap with next / previous |
| `alt-l` / `alt-h` | make the focused window bigger / smaller (`alt-=` evens them out) |
| `alt-space` | next layout |
| `alt-return` | make the focused window the main one |
| `alt-shift-return` | new terminal |

Change them in **Settings → Keys**, or in `~/.config/tessera/tessera.toml`.

## CLI

```sh
tessera query                     # everything, as JSON
tessera layout columns
tessera move-to-workspace 3 --window 4242
echo '["workspace 2", "layout grid"]' | tessera batch --dry-run
tessera ai                        # a guide written for AI agents
```

## More

[docs/GUIDE.md](docs/GUIDE.md) covers configuration, the CLI, how workspaces work, performance,
and known limitations.

## License

MIT. See [LICENSE](LICENSE).
