import Testing
@testable import TesseraCore

@Suite struct TOMLTests {
    @Test func parsesTheBasics() throws {
        let doc = try TOML.parse(#"""
        # comment
        name = "tessera"  # trailing
        lit = 'C:\path'
        n = 1_000
        neg = -3
        f = 0.5
        on = true
        list = [1, 2,
          3, # inside
        ]
        "quoted key" = "x\ty\u00e9"
        a.b.c = 1
        inline = { x = 1, y = "two" }
        multi = """
        line one
        line two"""

        [gaps]
        outer = 8

        [[rules]]
        app = "A"
        [[rules]]
        app = "B"
        sub.deep = true
        """#)
        #expect(doc["name"] == .string("tessera"))
        #expect(doc["lit"] == .string(#"C:\path"#))
        #expect(doc["n"] == .int(1000))
        #expect(doc["neg"] == .int(-3))
        #expect(doc["f"] == .double(0.5))
        #expect(doc["on"] == .bool(true))
        #expect(doc["list"] == .array([.int(1), .int(2), .int(3)]))
        #expect(doc["quoted key"] == .string("x\tyé"))
        #expect(doc["a"]?.table?["b"]?.table?["c"] == .int(1))
        #expect(doc["inline"]?.table?["y"] == .string("two"))
        #expect(doc["multi"] == .string("line one\nline two"))
        #expect(doc["gaps"]?.table?["outer"] == .int(8))
        let rules = doc["rules"]?.array
        #expect(rules?.count == 2)
        #expect(rules?[1].table?["sub"]?.table?["deep"] == .bool(true))
    }

    @Test func reportsErrorsWithLines() {
        #expect(throws: TOMLError(line: 2, message: "invalid value 'bare' (strings need quotes)")) {
            try TOML.parse("a = 1\nb = bare\n")
        }
        #expect(throws: TOMLError(line: 2, message: "duplicate key 'a'")) { try TOML.parse("a = 1\na = 2") }
        #expect((try? TOML.parse("[t]\n[t]")) == nil)
        #expect((try? TOML.parse("s = \"open")) == nil)
    }
}

@Suite struct CommandTests {
    @Test func parses() throws {
        #expect(try Invocation(parsing: "focus down").command == .focus(.down))
        #expect(try Invocation(parsing: "focus 1234").command == .focusWindow(1234))
        #expect(try Invocation(parsing: "move-to-workspace 3 --follow") == Invocation(.moveToWorkspace("3", follow: true)))
        #expect(try Invocation(arguments: ["float", "on", "--window", "42"]) == Invocation(.float(true), window: 42))
        #expect(try Invocation(parsing: "screen 2").command == .screen(.index(1)))
        #expect(try Invocation(parsing: "main grow").command == .layoutMessage(.expandMain))
        #expect(try Invocation(parsing: "layout grid").command == .layoutSet("grid"))
        #expect(try Invocation(parsing: "order 3 1 2").command == .order([3, 1, 2]))
        // exec keeps the rest verbatim, quotes and all
        #expect(try Invocation(parsing: "exec open -a 'Visual Studio Code'").command == .exec("open -a 'Visual Studio Code'", wait: false))
        #expect(try Invocation(arguments: ["exec", "--wait", "open", "-na", "Safari"]).command == .exec("open -na Safari", wait: true))
    }

    @Test func rejectsBadInput() {
        #expect(throws: CommandError.self) { try Invocation(parsing: "focus sideways") }
        #expect(throws: CommandError.self) { try Invocation(parsing: "frobnicate") }
        #expect(throws: CommandError.self) { try Invocation(parsing: "promote --window 3") }
        #expect(throws: CommandError.self) { try Invocation(parsing: "screen 0") }
    }

    @Test func appliesToModel() throws {
        var s = StackSet<WindowID>(tags: ["1", "2"], layouts: { Settings().makeLayouts() }, screens: [Rect(x: 0, y: 0, w: 100, h: 100)])
        s.insert(10); s.insert(11); s.insert(12)
        try s.apply(Invocation(parsing: "order 10 12"))
        #expect(s.currentWorkspace.clients == [10, 12, 11])
        try s.apply(Invocation(.moveToWorkspace("2", follow: false), window: 10))
        #expect(s.tag(of: 10) == "2"); #expect(s.currentTag == "1")
        try s.apply(Invocation(parsing: "layout monocle"))
        #expect(s.currentWorkspace.layouts.currentID == "monocle")
        #expect(try s.apply(Invocation(parsing: "close")) == .close(12))
        // errors leave the model untouched
        let before = s.currentWorkspace.clients
        #expect(throws: CommandError.self) { try s.apply(Invocation(parsing: "workspace 7")) }
        #expect(throws: CommandError.self) { try s.apply(Invocation(.float(true), window: 999)) }
        #expect(throws: CommandError.self) { try s.apply(Invocation(parsing: "layout nope")) }
        #expect(s.currentWorkspace.clients == before)
    }
}

@Suite struct SettingsTests {
    @Test func defaults() {
        let s = Settings()
        #expect(s.keys.count == Settings.defaultKeys.count - 2 + 18) // two ranges of 9
        #expect(s.keys.contains { $0.chord.description == "A-j" && $0.command.command == .focus(.down) })
        #expect(s.keys.contains { $0.chord.description == "C-S-3" && $0.command.command == .moveToWorkspace("3", follow: false) })
        #expect(s.makeLayouts().ids == ["main-left", "main-top", "monocle", "grid"])
    }

    @Test func templateIsValid() throws {
        let s = try Settings.parse(Settings.template)
        #expect(s.warnings.isEmpty, "\(s.warnings)")
        #expect(s.rules.count == 2)
    }

    @Test func overridesAndWarnings() throws {
        let s = try Settings.parse("""
        mod = "ctrl-alt"
        terminal = "open -na Ghostty"
        bogus = 1
        [layout]
        cycle = ["grid", "spiral"]
        [keys]
        "mod-j" = "none"
        "mod-b" = "exec $terminal"
        "mod-x" = "explode"
        [[rules]]
        app = "Slack"
        workspace = "9"
        [[rules]]
        float = true
        """)
        #expect(!s.keys.contains { $0.chord.description == "C-A-j" })
        #expect(s.keys.contains { $0.chord.description == "C-A-b" && $0.command.command == .exec("open -na Ghostty", wait: false) })
        #expect(s.keys.contains { $0.chord.description == "C-A-k" })
        #expect(s.layoutCycle == ["grid"])
        #expect(s.rules == [RuleSpec(app: "Slack", workspace: "9")])
        #expect(s.warnings.count == 4, "\(s.warnings)") // bogus, spiral, explode, rule without matcher
    }
}
