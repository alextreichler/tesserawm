import Testing
@testable import TesseraCore

// MARK: Stack

@Suite struct StackTests {
    @Test func buildAndItems() {
        let s = Stack([1, 2, 3, 4], focusIndex: 2)!
        #expect(s.items == [1, 2, 3, 4])
        #expect(s.focus == 3)
        #expect(s.focusIndex == 2)
        #expect(s.head == 1)
        #expect(Stack<Int>([]) == nil)
    }

    @Test func focusWraps() {
        var s = Stack([1, 2, 3])!
        s.focusUp(); #expect(s.focus == 3); #expect(s.items == [1, 2, 3])
        s.focusDown(); #expect(s.focus == 1)
        s.focusDown(); s.focusDown(); #expect(s.focus == 3)
        s.focusDown(); #expect(s.focus == 1)
    }

    @Test func swapsKeepFocusOnElement() {
        var s = Stack([1, 2, 3])!
        s.swapDown(); #expect(s.items == [2, 1, 3]); #expect(s.focus == 1)
        s.swapDown(); #expect(s.items == [2, 3, 1])
        s.swapDown(); #expect(s.items == [1, 2, 3]); #expect(s.focus == 1) // wraps to head
        s.swapUp(); #expect(s.items == [2, 3, 1]); #expect(s.focus == 1)    // wraps to tail
    }

    @Test func insertRemove() {
        var s = Stack([1, 2])!
        s.insert(9)
        #expect(s.items == [9, 1, 2]); #expect(s.focus == 9)
        let r = s.removing(9)!
        #expect(r.focus == 1); #expect(r.items == [1, 2])
        let last = Stack([1, 2], focusIndex: 1)!.removing(2)!
        #expect(last.focus == 1)
        #expect(Stack([1])!.removing(1) == nil)
        #expect(Stack([1, 2])!.removing(5)!.items == [1, 2])
    }

    @Test func promoteAndRotate() {
        var s = Stack([1, 2, 3], focusIndex: 2)!
        s.swapFocusAndHead(); #expect(s.items == [3, 2, 1]); #expect(s.focus == 3)
        s.swapFocusAndHead(); #expect(s.items == [2, 3, 1]); #expect(s.focus == 2)
        s.rotateDown(); #expect(s.items == [1, 2, 3]); #expect(s.focus == 2)
        s.rotateUp(); #expect(s.items == [2, 3, 1]); #expect(s.focus == 2)
    }
}

// MARK: Layouts

let screen = Rect(x: 0, y: 0, w: 1000, h: 600)

/// Every rect is inside the area and no two overlap.
func tiles(_ rects: [Rect], _ area: Rect) -> Bool {
    for (i, a) in rects.enumerated() {
        if a.x < area.x || a.y < area.y || a.maxX > area.maxX || a.maxY > area.maxY { return false }
        for b in rects[(i + 1)...] {
            if a.x < b.maxX && b.x < a.maxX && a.y < b.maxY && b.y < a.maxY { return false }
        }
    }
    return true
}

@Suite struct LayoutTests {
    @Test func mainAndStack() {
        let l = MainAndStack(ratio: 0.6)
        #expect(l.layout(count: 0, focused: 0, in: screen).isEmpty)
        #expect(l.layout(count: 1, focused: 0, in: screen) == [screen])
        let r = l.layout(count: 3, focused: 0, in: screen)
        #expect(r[0] == Rect(x: 0, y: 0, w: 600, h: 600))
        #expect(r[1] == Rect(x: 600, y: 0, w: 400, h: 300))
        #expect(r[2] == Rect(x: 600, y: 300, w: 400, h: 300))
    }

    @Test func mainAndStackMessages() {
        var l = MainAndStack(ratio: 0.5)
        l.handle(.expandMain); #expect(abs(l.ratio - 0.55) < 1e-9)
        l.handle(.incMain); #expect(l.mainCount == 2)
        l.handle(.mirror); #expect(l.position == .right)
        let r = l.layout(count: 3, focused: 0, in: screen)
        #expect(r[0].x > r[2].x) // main on the right
        l.handle(.rotate); #expect(l.position == .bottom)
        for _ in 0..<5 { l.handle(.decMain) }
        #expect(l.mainCount == 0)
        #expect(tiles(l.layout(count: 4, focused: 0, in: screen), screen))
    }

    @Test(arguments: 1...12) func layoutsTileExactly(n: Int) {
        let layouts: [any Layout] = [MainAndStack(), MainAndStack.bottom(), Grid(), CenteredMain(),
                                     MainAndStack().gaps(), Grid().reflectedHorizontally()]
        for l in layouts {
            let r = l.layout(count: n, focused: 0, in: screen)
            #expect(r.count == n, "\(l.name) n=\(n)")
            #expect(tiles(r, screen), "\(l.name) n=\(n)")
        }
        // Without gaps, the areas add up to the full screen.
        for l in [MainAndStack(), Grid(), CenteredMain()] as [any Layout] {
            let area = l.layout(count: n, focused: 0, in: screen).reduce(0) { $0 + $1.w * $1.h }
            #expect(area == screen.w * screen.h, "\(l.name) n=\(n)")
        }
    }

    @Test func monocle() {
        #expect(Monocle().layout(count: 3, focused: 1, in: screen) == [screen, screen, screen])
        #expect(Monocle().gaps().stacksWindows)       // survives transformers
        #expect(!MainAndStack().gaps().stacksWindows)
    }

    @Test func gapsAreExact() {
        let r = MainAndStack(ratio: 0.5).gaps(outer: 10, inner: 4).layout(count: 2, focused: 0, in: screen)
        #expect(r[0] == Rect(x: 10, y: 10, w: 488, h: 580))
        #expect(r[1] == Rect(x: 502, y: 10, w: 488, h: 580))
    }

    @Test func reflectForwardsMessages() {
        var l: any Layout = MainAndStack(ratio: 0.5).reflectedHorizontally()
        l.handle(.expandMain)
        let r = l.layout(count: 2, focused: 0, in: screen)
        #expect(r[0] == Rect(x: 450, y: 0, w: 550, h: 600))
    }
}

// MARK: StackSet

func makeSet(screens: Int = 1) -> StackSet<Int> {
    let areas = (0..<screens).map { Rect(x: Double($0) * 1000, y: 0, w: 1000, h: 600) }
    return StackSet(tags: ["1", "2", "3", "4"], layouts: { LayoutStack([MainAndStack(), Monocle()]) }, screens: areas)
}

@Suite struct StackSetTests {
    @Test func insertFocusRemove() {
        var s = makeSet()
        s.insert(1); s.insert(2)
        #expect(s.focusedClient == 2)
        #expect(s.currentWorkspace.clients == [2, 1])
        s.remove(2)
        #expect(s.focusedClient == 1)
        #expect(!s.contains(2))
    }

    @Test func workspacesHideAndShow() {
        var s = makeSet()
        s.insert(1)
        s.focusTag("2"); s.insert(2)
        var p = s.plan()
        #expect(p.hide == [1])
        #expect(p.place.map(\.0) == [2])
        s.toggleTag()
        #expect(s.currentTag == "1")
        p = s.plan()
        #expect(p.hide == [2])
        #expect(p.focus == 1)
    }

    @Test func moveToTag() {
        var s = makeSet()
        s.insert(1); s.insert(2)
        s.moveFocused(toTag: "3")
        #expect(s.tag(of: 2) == "3")
        #expect(s.focusedClient == 1)
        s.move(2, toTag: "nope")
        #expect(s.tag(of: 2) == "3")
    }

    @Test func multiScreen() {
        var s = makeSet(screens: 2)
        #expect(s.screens.map(\.workspace) == [0, 1])
        s.insert(1)
        s.focusTag("2") // visible on screen 1: focus moves there
        #expect(s.focusedScreen == 1)
        s.insert(2)
        s.focusTag("1", greedy: true) // swap
        #expect(s.screens.map(\.workspace) == [1, 0])
        let p = s.plan()
        #expect(p.hide.isEmpty)
        #expect(p.place.first { $0.0 == 1 }!.1.x == 1000)
        s.setScreens([screen]) // unplug a display
        #expect(s.screens.count == 1)
        #expect(s.focusedScreen == 0)
        s.setScreens([screen, Rect(x: 1000, y: 0, w: 800, h: 600)])
        #expect(Set(s.screens.map(\.workspace)).count == 2)
    }

    @Test func floatingIsNotTiled() {
        var s = makeSet()
        s.insert(1); s.insert(2, floating: true)
        var p = s.plan()
        #expect(p.place.map(\.0) == [1])
        #expect(p.place[0].1 == screen)
        #expect(p.showFloating == [2])
        #expect(p.raise == [2])
        s.nextLayout() // Monocle: focused tiled window raised, floating still on top
        s.focusDown()
        p = s.plan()
        #expect(p.raise == [1, 2])
    }

    @Test func focusClientSwitchesWorkspace() {
        var s = makeSet()
        s.insert(1)
        s.focusTag("3"); s.insert(3)
        s.focusClient(1)
        #expect(s.currentTag == "1")
        s.noteFocused(3) // not visible: ignored
        #expect(s.currentTag == "1")
    }

    @Test func swapClients() {
        var s = makeSet(screens: 2)
        s.insert(1); s.insert(2)            // ws 1: [2, 1]
        s.focusScreen(1); s.insert(3)       // ws 2: [3]
        s.swap(1, 2)
        #expect(s.workspaces[0].clients == [1, 2])
        #expect(s.focusedClient == 1)
        s.swap(1, 3)                        // across screens
        #expect(s.workspaces[0].clients == [3, 2])
        #expect(s.workspaces[1].clients == [1])
        #expect(s.tag(of: 1) == "2")
        #expect(s.focusedScreen == 1)
    }

    @Test func cycleTag() {
        var s = makeSet()
        s.cycleTag(); #expect(s.currentTag == "2")
        s.cycleTag(forward: false); s.cycleTag(forward: false); #expect(s.currentTag == "4")
        s.insert(1)
        s.cycleTag(skipEmpty: true); #expect(s.currentTag == "4") // nothing else non-empty
    }

    @Test func perWorkspaceLayoutState() {
        var s = makeSet()
        s.sendLayoutMessage(.incMain)
        s.nextLayout()
        s.focusTag("2")
        #expect(s.currentWorkspace.layouts.name == "[]=")
        #expect((s.currentWorkspace.layouts.current as! MainAndStack).mainCount == 1)
    }
}

// MARK: Key chords

@Suite struct KeyChordTests {
    @Test func parses() throws {
        let k = try KeyChord("A-S-j")
        #expect(k.modifiers == [.option, .shift])
        #expect(k.keyCode == 0x26)
        #expect(try KeyChord("ctrl-cmd-Return").modifiers == [.control, .command])
        #expect(try KeyChord("A--").key == "minus")
        #expect(try KeyChord("A-1").keyCode == 0x12)
        #expect(throws: KeyChordError.unknownKey("nope")) { try KeyChord("A-nope") }
        #expect(throws: KeyChordError.unknownModifier("X", in: "X-j")) { try KeyChord("X-j") }
    }
}
