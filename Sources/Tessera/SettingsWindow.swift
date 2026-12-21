import AppKit
import SwiftUI
import TesseraCore

/// The settings window (menu bar → Settings…). It edits the same TOML file that the CLI and
/// AI agents use, changing only the lines it needs and keeping comments, and every change
/// applies immediately through the config watcher.
final class SettingsController {
    private var window: NSWindow?
    private let model: SettingsModel

    init(path: String) { model = SettingsModel(path: path) }

    func show() {
        model.load()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "TesseraWM Settings"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(model: model))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct KeyRow: Identifiable, Equatable {
    let id = UUID()
    var chord: String
    var command: String
}

final class SettingsModel: ObservableObject {
    let path: String
    private var loading = false

    // General
    @Published var mod = "alt" { didSet { save("mod", .string(mod)) } }
    @Published var terminal = "" // saved on submit
    @Published var mouseFollowsFocus = false { didSet { save("mouse-follows-focus", .bool(mouseFollowsFocus)) } }
    @Published var focusFollowsMouse = false { didSet { save("focus-follows-mouse", .bool(focusFollowsMouse)) } }
    @Published var dragToSwap = true { didSet { save("drag-to-swap", .bool(dragToSwap)) } }
    // Layout
    @Published var defaultLayout = "columns" { didSet { saveCycle() } }
    @Published var inCycle: Set<String> = [] { didSet { saveCycle() } }
    @Published var mainRatio = 0.6
    @Published var singleWidth = 0.7
    @Published var singleOnLaptop = false { didSet { save("single-window-on-laptop", .bool(singleOnLaptop), table: "layout") } }
    @Published var gapsOuter = 8.0 { didSet { save("outer", .double(gapsOuter), table: "gaps") } }
    @Published var gapsInner = 8.0 { didSet { save("inner", .double(gapsInner), table: "gaps") } }
    // Borders
    @Published var bordersOn = false { didSet { save("enabled", .bool(bordersOn), table: "borders") } }
    @Published var borderWidth = 3.0 { didSet { save("width", .double(borderWidth), table: "borders") } }
    @Published var borderRadius = 10.0 { didSet { save("radius", .double(borderRadius), table: "borders") } }
    @Published var activeColor = SwiftUI.Color.blue { didSet { save("active-color", .string(hex(activeColor)), table: "borders") } }
    @Published var outlineUnfocused = true { didSet { saveInactive() } }
    @Published var inactiveColor = SwiftUI.Color.gray { didSet { saveInactive() } }
    // Keys (yours; the built-in ones apply underneath)
    @Published var keys: [KeyRow] = []
    @Published var keysDirty = false
    // Feedback
    @Published var problems: [String] = []

    init(path: String) { self.path = path }

    var text: String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? Settings.template
    }

    func load() {
        loading = true
        defer { loading = false }
        let t = text
        guard let s = try? Settings.parse(t) else { problems = ["The config file has an error; fix it or run `tessera config check`."]; return }
        mod = s.mod; terminal = s.terminal
        mouseFollowsFocus = s.mouseFollowsFocus; focusFollowsMouse = s.focusFollowsMouse; dragToSwap = s.dragToSwap
        defaultLayout = s.layoutCycle.first ?? "columns"
        inCycle = Set(s.layoutCycle)
        mainRatio = s.mainRatio; singleWidth = s.singleWidth; singleOnLaptop = s.singleOnBuiltin
        gapsOuter = s.gapsOuter; gapsInner = s.gapsInner
        bordersOn = s.borders.enabled; borderWidth = s.borders.width; borderRadius = s.borders.radius
        activeColor = color(s.borders.active)
        outlineUnfocused = s.borders.inactive != nil
        inactiveColor = color(s.borders.inactive ?? TesseraCore.Color(hex: "#414868")!)
        let table = (try? TOML.parse(t))?["keys"]?.table ?? [:]
        keys = table.keys.sorted().map { KeyRow(chord: $0, command: table[$0]?.string ?? "") }
        keysDirty = false
        problems = s.warnings
    }

    // MARK: Saving

    func save(_ key: String, _ value: TOMLValue, table: String? = nil) {
        guard !loading else { return }
        write(TOMLEditor.set(key, value, table: table, in: text))
    }

    func saveTerminal() { save("terminal", .string(terminal)) }
    func saveMainRatio() { save("main-ratio", .double((mainRatio * 100).rounded() / 100), table: "layout") }
    func saveSingleWidth() { save("single-window-width", .double((singleWidth * 100).rounded() / 100), table: "layout") }

    private func saveCycle() {
        guard !loading else { return }
        let rest = Settings.layoutNames.filter { $0 != defaultLayout && inCycle.contains($0) }
        save("cycle", .array(([defaultLayout] + rest).map { .string($0) }), table: "layout")
    }

    private func saveInactive() {
        save("inactive-color", .string(outlineUnfocused ? hex(inactiveColor) : "none"), table: "borders")
    }

    func saveKeys() {
        let rows = keys.filter { !$0.chord.trimmingCharacters(in: .whitespaces).isEmpty }
        write(TOMLEditor.replaceTable("keys", with: rows.map { ($0.chord.trimmingCharacters(in: .whitespaces), .string($0.command)) }, in: text))
        keysDirty = false
    }

    private func write(_ new: String) {
        do {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try new.write(toFile: path, atomically: true, encoding: .utf8)
            problems = (try? Settings.parse(new).warnings) ?? ["could not parse the config after saving"]
        } catch {
            problems = ["could not save: \(error.localizedDescription)"]
        }
    }

    // MARK: Colours

    private func color(_ c: TesseraCore.Color) -> SwiftUI.Color {
        SwiftUI.Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a)
    }

    private func hex(_ c: SwiftUI.Color) -> String {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return "#ffffff" }
        return TesseraCore.Color(r: Double(n.redComponent), g: Double(n.greenComponent), b: Double(n.blueComponent),
                     a: Double(n.alphaComponent)).description
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                general.tabItem { Text("General") }
                layout.tabItem { Text("Layout") }
                borders.tabItem { Text("Borders") }
                keys.tabItem { Text("Keys") }
            }
            .padding()
            footer
        }
        .frame(minWidth: 520, minHeight: 480)
    }

    private var general: some View {
        Form {
            Picker("Modifier (\"mod\" in key bindings)", selection: $model.mod) {
                Text("Option (alt)").tag("alt")
                Text("Control").tag("ctrl")
                Text("Command").tag("cmd")
                Text("Control + Option").tag("ctrl-alt")
            }
            TextField("Terminal command", text: $model.terminal)
                .onSubmit { model.saveTerminal() }
                .font(.system(.body, design: .monospaced))
            Toggle("Focus follows mouse: hovering a window focuses it", isOn: $model.focusFollowsMouse)
            Toggle("Mouse follows focus: keyboard focus moves the pointer", isOn: $model.mouseFollowsFocus)
            Toggle("Drag a tiled window onto another to swap them", isOn: $model.dragToSwap)
        }
        .formStyle(.grouped)
    }

    private var layout: some View {
        Form {
            Picker("Default layout", selection: $model.defaultLayout) {
                ForEach(Settings.layoutNames, id: \.self) { Text(Self.layoutTitle($0)).tag($0) }
            }
            Section("Layouts alt-space cycles through") {
                ForEach(Settings.layoutNames.filter { $0 != model.defaultLayout }, id: \.self) { name in
                    Toggle(Self.layoutTitle(name), isOn: Binding(
                        get: { model.inCycle.contains(name) },
                        set: { on in if on { model.inCycle.insert(name) } else { model.inCycle.remove(name) } }))
                }
            }
            Section("Sizes") {
                LabeledContent("Main window share") {
                    Slider(value: $model.mainRatio, in: 0.3...0.8) { editing in if !editing { model.saveMainRatio() } }
                    Text("\(Int((model.mainRatio * 100).rounded()))%").monospacedDigit().frame(width: 44)
                }
                LabeledContent("A lone window's width") {
                    Slider(value: $model.singleWidth, in: 0.4...1) { editing in if !editing { model.saveSingleWidth() } }
                    Text(model.singleWidth >= 0.995 ? "full" : "\(Int((model.singleWidth * 100).rounded()))%")
                        .monospacedDigit().frame(width: 44)
                }
                Toggle("Narrow a lone window on the laptop screen too", isOn: $model.singleOnLaptop)
                Stepper("Gap at screen edges: \(Int(model.gapsOuter))", value: $model.gapsOuter, in: 0...80, step: 1)
                Stepper("Gap between windows: \(Int(model.gapsInner))", value: $model.gapsInner, in: 0...80, step: 1)
            }
        }
        .formStyle(.grouped)
    }

    private var borders: some View {
        Form {
            Toggle("Draw borders around windows", isOn: $model.bordersOn)
            Group {
                Stepper("Width: \(Int(model.borderWidth))", value: $model.borderWidth, in: 1...20, step: 1)
                Stepper("Corner radius: \(Int(model.borderRadius))", value: $model.borderRadius, in: 0...30, step: 1)
                ColorPicker("Focused window", selection: $model.activeColor, supportsOpacity: true)
                Toggle("Outline unfocused windows", isOn: $model.outlineUnfocused)
                ColorPicker("Unfocused windows", selection: $model.inactiveColor, supportsOpacity: true)
                    .disabled(!model.outlineUnfocused)
            }
            .disabled(!model.bordersOn)
            if model.bordersOn, model.gapsInner < model.borderWidth * 2 {
                Text("Tip: make the gap between windows at least \(Int(model.borderWidth * 2)) so borders do not overlap.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var keys: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your key bindings. They add to, or replace, the built-in ones. Use \"mod\" for your modifier, ranges like ctrl-1..9 with $1 for the number, and \"none\" to remove a built-in key.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach($model.keys) { $row in
                    HStack {
                        TextField("keys, e.g. cmd-return", text: $row.chord)
                            .frame(width: 150)
                        TextField("command, e.g. exec open -na Ghostty", text: $row.command)
                        Button { model.keys.removeAll { $0.id == row.id }; model.keysDirty = true } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                    .font(.system(.body, design: .monospaced))
                    .onChange(of: row) { _ in model.keysDirty = true }
                }
            }
            HStack {
                Button { model.keys.append(KeyRow(chord: "", command: "")); model.keysDirty = true } label: { Label("Add", systemImage: "plus") }
                Spacer()
                Button("Apply keys") { model.saveKeys() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.keysDirty)
            }
            DisclosureGroup("Built-in keys") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(Settings.defaultKeys.enumerated()), id: \.offset) { _, k in
                            HStack(alignment: .top) {
                                Text(k.0).frame(width: 170, alignment: .leading)
                                Text(k.1).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
        }
        .padding(.horizontal)
    }

    private var footer: some View {
        HStack(alignment: .top) {
            if model.problems.isEmpty {
                Label("Saved. Changes apply immediately.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading) {
                    ForEach(model.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            Spacer()
            Button("Open Config File") { NSWorkspace.shared.open(URL(fileURLWithPath: model.path)) }
        }
        .font(.caption)
        .padding([.horizontal, .bottom])
    }

    static func layoutTitle(_ id: String) -> String {
        switch id {
        case "columns": return "Columns: side by side, full height"
        case "rows": return "Rows: stacked, full width"
        case "main-left": return "Main on the left, others stacked right"
        case "main-right": return "Main on the right"
        case "main-top": return "Main on top, others below"
        case "main-bottom": return "Main at the bottom"
        case "monocle": return "Monocle: one window at a time, full screen"
        case "grid": return "Grid"
        case "centered": return "Centered main, others either side"
        default: return id
        }
    }
}
