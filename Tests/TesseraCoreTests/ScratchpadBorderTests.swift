import Testing
@testable import TesseraCore

private func model() -> StackSet<WindowID> {
    var s = StackSet<WindowID>(tags: ["1", "2", "3"], layouts: { LayoutStack([MainAndStack()]) },
                              screens: [Rect(x: 0, y: 0, w: 1000, h: 800)])
    s.defineScratchpads(["term": ScratchpadSize(width: 0.5, height: 0.5)])
    return s
}

@Suite struct ScratchpadTests {
    @Test func unclaimedToggleAsksForLaunch() throws {
        var s = model()
        #expect(try s.apply(Invocation(parsing: "scratchpad term")) == .launchScratchpad("term"))
        #expect(throws: CommandError.self) { try s.apply(Invocation(parsing: "scratchpad nope")) }
    }

    @Test func toggleHidesShowsAndFollowsYouAcrossWorkspaces() throws {
        var s = model()
        s.insert(1); s.insert(2)
        s.insert(9)
        s.claimScratchpad("term", 9)
        #expect(s.isFloating(9))

        // Placed centred at the configured size, not tiled.
        var p = s.plan()
        #expect(p.place.first { $0.0 == 9 }?.1 == Rect(x: 250, y: 200, w: 500, h: 400))
        #expect(p.place.filter { $0.0 != 9 }.count == 2)

        // Focused: toggling hides it, off every workspace.
        #expect(try s.apply(Invocation(parsing: "scratchpad term")) == nil)
        #expect(s.stashed.contains(9))
        #expect(s.tag(of: 9) == nil && s.contains(9))
        p = s.plan()
        #expect(p.hide.contains(9))
        #expect(s.focusedClient != 9)

        // Shown again on whatever workspace is current, focused.
        try s.apply(Invocation(parsing: "workspace 2"))
        try s.apply(Invocation(parsing: "scratchpad term"))
        #expect(s.tag(of: 9) == "2" && s.focusedClient == 9)

        // Visible but not focused: toggling focuses it rather than hiding it.
        s.insert(3)
        try s.apply(Invocation(parsing: "scratchpad term"))
        #expect(s.focusedClient == 9)

        // On another workspace: toggling brings it here.
        try s.apply(Invocation(parsing: "workspace 3"))
        try s.apply(Invocation(parsing: "scratchpad term"))
        #expect(s.tag(of: 9) == "3" && s.focusedClient == 9)
    }

    @Test func releaseAndRemoval() throws {
        var s = model()
        s.insert(9)
        try s.apply(Invocation(parsing: "scratchpad claim term"))
        #expect(s.scratchpads["term"] == 9)
        try s.apply(Invocation(parsing: "scratchpad term")) // hide
        try s.apply(Invocation(parsing: "scratchpad release --window 9"))
        #expect(s.scratchpads.isEmpty && !s.stashed.contains(9) && s.tag(of: 9) == "1")

        try s.apply(Invocation(parsing: "scratchpad claim term"))
        try s.apply(Invocation(parsing: "scratchpad term"))
        s.remove(9)
        #expect(!s.contains(9) && s.scratchpads.isEmpty && s.plan().hide.isEmpty)
    }

    @Test func undefiningAScratchpadReturnsItsWindow() {
        var s = model()
        s.insert(9); s.claimScratchpad("term", 9)
        _ = s.toggleScratchpad("term")
        #expect(s.stashed.contains(9))
        s.defineScratchpads([:])
        #expect(s.tag(of: 9) == "1" && s.isFloating(9))
    }

    @Test func parsing() throws {
        #expect(try Invocation(parsing: "scratchpad release").command == .scratchpadRelease)
        #expect(try Invocation(parsing: "scratchpad claim x --window 4") == Invocation(.scratchpadClaim("x"), window: 4))
        #expect(throws: CommandError.self) { try Invocation(parsing: "scratchpad") }
    }
}

@Suite struct BorderSettingsTests {
    @Test func colours() {
        #expect(Color(hex: "#ff0000") == Color(r: 1, g: 0, b: 0))
        #expect(Color(hex: "#f00")?.description == "#ff0000")
        #expect(Color(hex: "#00ff0080")!.a > 0.5 && Color(hex: "#00ff0080")!.a < 0.51)
        #expect(Color(hex: "red") == nil)
        #expect(Color(hex: "#12345") == nil)
    }

    @Test func parsesBordersAndScratchpads() throws {
        let s = try Settings.parse("""
        [borders]
        width = 4
        active-color = "#ff8800"
        inactive-color = "none"
        floating-color = "#123456"

        [scratchpads.term]
        command = "open -na Terminal"
        app = "com.apple.Terminal"
        width = 0.8

        [scratchpads.claim]
        command = "x"
        """)
        #expect(s.borders.enabled)          // a [borders] table turns them on unless it says otherwise
        #expect(s.borders.width == 4)
        #expect(s.borders.active == Color(hex: "#ff8800"))
        #expect(s.borders.inactive == nil)
        #expect(s.borders.floating == Color(hex: "#123456"))
        #expect(s.scratchpads.map(\.name) == ["term"])
        #expect(s.scratchpads[0].size == ScratchpadSize(width: 0.8, height: 0.6))
        #expect(s.warnings.count == 1) // reserved name
    }

    @Test func badColourWarns() throws {
        let s = try Settings.parse("[borders]\nactive-color = \"blue\"\n")
        #expect(s.warnings.contains { $0.contains("active-color") })
        #expect(s.borders.active == BorderSpec().active)
    }

    @Test func templateKeepsBordersOff() throws {
        let s = try Settings.parse(Settings.template)
        #expect(!s.borders.enabled && s.warnings.isEmpty && s.scratchpads.isEmpty)
    }
}

@Suite struct SingleWindowTests {
    let screen = Rect(x: 0, y: 0, w: 1000, h: 800)

    @Test func loneWindowIsCentredAtSeventyPercent() {
        let l = SingleWindow(MainAndStack().gaps(outer: 10, inner: 10), width: 0.7)
        #expect(l.layout(count: 1, focused: 0, in: screen) == [Rect(x: 150, y: 10, w: 700, h: 780)])
        // Two windows tile as usual.
        #expect(l.layout(count: 2, focused: 0, in: screen) == MainAndStack().gaps(outer: 10, inner: 10).layout(count: 2, focused: 0, in: screen))
    }

    @Test func settings() throws {
        #expect(Settings().singleWidth == 0.7 && !Settings().singleOnBuiltin)
        #expect(try Settings.parse("[layout]\nsingle-window-on-laptop = true\n").singleOnBuiltin)
        let bad = try Settings.parse("[layout]\nsingle-window-width = 70\n")
        #expect(bad.warnings.count == 1 && bad.singleWidth == 0.7)
    }

    /// Narrow on an external display, in every layout; fill the laptop's own screen.
    @Test func externalNarrowLaptopFull() throws {
        let laptop = Rect(x: 0, y: 0, w: 1000, h: 800), external = Rect(x: 1000, y: 0, w: 2000, h: 1000)
        var s = StackSet<WindowID>(tags: ["1", "2"], layouts: { Settings().makeLayouts() }, screens: [laptop, external])
        s.setScreens([laptop, external], builtin: [true, false])
        s.singleWindowWidth = 0.7
        s.insert(1, tag: "1"); s.insert(2, tag: "2")
        for _ in Settings().layoutCycle {
            let p = s.plan()
            #expect(p.place.first { $0.0 == 1 }?.1 == Rect(x: 8, y: 8, w: 984, h: 784))        // laptop: full
            #expect(p.place.first { $0.0 == 2 }?.1 == Rect(x: 1300, y: 8, w: 1400, h: 984))    // external: 70%
            s.focusScreen(1); s.nextLayout(); s.focusScreen(0); s.nextLayout()
        }
        s.singleWindowOnBuiltin = true
        #expect(s.plan().place.first { $0.0 == 1 }?.1.w == 700)
        s.insert(3, tag: "2")
        #expect(s.plan().place.filter { $0.0 != 1 }.allSatisfy { $0.1.w < 1400 }) // two windows tile normally
    }
}

@Suite struct DirectionalTests {
    @Test func focusAndSwapLeftRight() throws {
        var s = StackSet<WindowID>(tags: ["1", "2"], layouts: { LayoutStack([MainAndStack()]) },
                                   screens: [Rect(x: 0, y: 0, w: 1000, h: 800), Rect(x: 1000, y: 0, w: 1000, h: 800)])
        s.insert(3); s.insert(2); s.insert(1)   // 1 is main (left), 2 and 3 stacked on the right
        try s.apply(Invocation(parsing: "focus right"))
        #expect(s.focusedClient == 2)              // nearest on the right, vertically closest... both equal dx: top one by dy
        try s.apply(Invocation(parsing: "focus down"))
        #expect(s.focusedClient == 3)
        try s.apply(Invocation(parsing: "focus left"))
        #expect(s.focusedClient == 1)
        try s.apply(Invocation(parsing: "swap right"))
        #expect(s.currentWorkspace.clients.first != 1 && s.focusedClient == 1)
        // At the right edge of the screen, swap right moves the window to the next screen.
        try s.apply(Invocation(parsing: "swap right"))
        #expect(s.tag(of: 1) == "2" && s.focusedScreen == 1)
        // focus left at the left edge of screen 2 goes back to screen 1.
        try s.apply(Invocation(parsing: "focus left"))
        #expect(s.focusedScreen == 0)
    }
}
