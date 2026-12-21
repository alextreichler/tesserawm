// Micro-benchmark of the hot path that runs on every refresh: computing the plan.
// Run with: swift run -c release tessera-bench
import TesseraCore
import Foundation

func bench(_ name: String, iterations: Int, _ body: () -> Void) {
    for _ in 0..<1000 { body() } // warm up
    let t0 = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iterations { body() }
    let ns = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(iterations)
    print("\(name.padding(toLength: 44, withPad: " ", startingAt: 0)) \(String(format: "%8.2f", ns / 1000)) µs/op")
}

let screens = [Rect(x: 0, y: 25, w: 3008, h: 1667), Rect(x: 3008, y: 0, w: 2560, h: 1415)]
for windows in [10, 50, 200] {
    var s = StackSet<UInt32>(
        tags: (1...9).map(String.init),
        layouts: { LayoutStack([MainAndStack().gaps(), Monocle(), Grid().gaps()]) },
        screens: screens)
    for i in 0..<windows {
        s.insert(UInt32(i + 1), tag: String(i % 9 + 1), floating: i % 7 == 0)
    }
    var sink = 0
    bench("plan() \(windows) windows, 9 workspaces, 2 screens", iterations: 100_000) {
        sink &+= s.plan().place.count
    }
    bench("focusDown + plan() \(windows) windows", iterations: 100_000) {
        s.focusDown(); sink &+= s.plan().place.count
    }
    bench("focusTag + plan() \(windows) windows", iterations: 100_000) {
        s.focusTag(String(sink % 9 + 1)); sink &+= s.plan().hide.count
    }
    if sink == 42 { print("") }
}

// Component costs
let area = screens[0]
var lsink = 0
let ls = LayoutStack([MainAndStack().gaps(), Monocle()])
bench("layout MainAndStack+Gaps n=5 via LayoutStack", iterations: 1_000_000) { lsink &+= ls.layout(count: 5, focused: 0, in: area).count }
let direct = MainAndStack()
bench("layout MainAndStack n=5 direct", iterations: 1_000_000) { lsink &+= direct.layout(count: 5, focused: 0, in: area).count }
var st = StackSet<UInt32>(tags: (1...9).map(String.init), layouts: { LayoutStack([MainAndStack()]) }, screens: [area])
bench("plan() empty 9 workspaces", iterations: 1_000_000) { lsink &+= st.plan().place.count }
if lsink == 42 { print("") }
