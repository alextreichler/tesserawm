/// Messages sent to the active layout of a workspace (penrose's `Message`).
public enum LayoutMessage: Equatable, Sendable {
    case incMain        // one more window in the main area
    case decMain        // one fewer window in the main area
    case expandMain     // grow the main area
    case shrinkMain     // shrink the main area
    case rotate         // flip the main area's orientation (side <-> bottom)
    case mirror         // put the main area on the other side
    case custom(String) // for user layouts
    /// Make the window at `index` (of `count` tiled windows) bigger or smaller.
    case resize(index: Int, count: Int, grow: Bool)
    /// The user resized the window at `index` with the mouse: it should now take this share
    /// of the screen's width and height. Each layout uses the axis it can change.
    case resizeTo(index: Int, count: Int, width: Double, height: Double)
    /// Back to the default sizes.
    case resetSizes
}

/// A layout turns "n windows, this one focused, in this rect" into one rect per window.
///
/// Layouts work on positions rather than window handles: this keeps them platform-free,
/// allocation-light, and trivially testable. Layouts are value types; every workspace
/// owns its own copy, so per-workspace state (ratio, main count) is isolated.
public protocol Layout {
    var name: String { get }
    /// One rect per window, in stack order (head first). Must return exactly `count` rects.
    func layout(count: Int, focused: Int, in area: Rect) -> [Rect]
    /// Update internal state in response to a message. Unknown messages are ignored.
    mutating func handle(_ message: LayoutMessage)
    /// True for layouts where windows overlap, so the focused window must be raised.
    var stacksWindows: Bool { get }
}

public extension Layout {
    mutating func handle(_ message: LayoutMessage) {}
    var stacksWindows: Bool { false }
}

// MARK: - Built-in layouts

/// One or more main windows with the rest stacked beside (or below) them. The default.
public struct MainAndStack: Layout {
    public enum Position: Sendable { case left, right, top, bottom }
    public var position: Position
    public var mainCount: Int
    public var ratio: Double
    public var ratioStep: Double
    public let defaultRatio: Double

    public init(position: Position = .left, mainCount: Int = 1, ratio: Double = 0.6, ratioStep: Double = 0.05) {
        self.position = position; self.mainCount = mainCount; self.ratio = ratio; self.ratioStep = ratioStep
        defaultRatio = ratio
    }

    public static func side(mainCount: Int = 1, ratio: Double = 0.6) -> MainAndStack {
        MainAndStack(position: .left, mainCount: mainCount, ratio: ratio)
    }

    public static func bottom(mainCount: Int = 1, ratio: Double = 0.6) -> MainAndStack {
        MainAndStack(position: .top, mainCount: mainCount, ratio: ratio)
    }

    public var name: String {
        switch position {
        case .left: return "[]="
        case .right: return "=[]"
        case .top: return "TTT"
        case .bottom: return "___"
        }
    }

    public func layout(count n: Int, focused: Int, in r: Rect) -> [Rect] {
        guard n > 0 else { return [] }
        let m = min(mainCount, n)
        let vertical = position == .left || position == .right
        // No stack, or no main: use the whole area for whichever exists.
        if m == 0 || m == n {
            return vertical ? r.rows(n) : r.columns(n)
        }
        let (mainArea, stackArea): (Rect, Rect)
        switch position {
        case .left:
            (mainArea, stackArea) = r.splitHorizontal(ratio)
        case .right:
            let (a, b) = r.splitHorizontal(1 - ratio); (mainArea, stackArea) = (b, a)
        case .top:
            (mainArea, stackArea) = r.splitVertical(ratio)
        case .bottom:
            let (a, b) = r.splitVertical(1 - ratio); (mainArea, stackArea) = (b, a)
        }
        if vertical {
            return mainArea.rows(m) + stackArea.rows(n - m)
        } else {
            return mainArea.columns(m) + stackArea.columns(n - m)
        }
    }

    public mutating func handle(_ message: LayoutMessage) {
        switch message {
        case .incMain: mainCount += 1
        case .decMain: mainCount = max(0, mainCount - 1)
        case .expandMain: ratio = min(0.95, ratio + ratioStep)
        case .shrinkMain: ratio = max(0.05, ratio - ratioStep)
        case .resize(let i, let n, let grow):
            // Growing a main window grows the main area; growing a stacked one shrinks it.
            let inMain = i < min(mainCount, n)
            ratio = grow == inMain ? min(0.95, ratio + ratioStep) : max(0.05, ratio - ratioStep)
        case .resizeTo(let i, let n, let w, let h):
            guard n > 1 else { return }
            let share = position == .left || position == .right ? w : h
            let inMain = i < min(mainCount, n)
            ratio = min(0.95, max(0.05, inMain ? share : 1 - share))
        case .resetSizes: ratio = defaultRatio
        case .rotate:
            switch position {
            case .left: position = .top
            case .top: position = .left
            case .right: position = .bottom
            case .bottom: position = .right
            }
        case .mirror:
            switch position {
            case .left: position = .right
            case .right: position = .left
            case .top: position = .bottom
            case .bottom: position = .top
            }
        case .custom: break
        }
    }
}

/// Every window fills the area; only the focused one is on top.
public struct Monocle: Layout {
    public init() {}
    public var name: String { "[M]" }
    public var stacksWindows: Bool { true }
    public func layout(count n: Int, focused: Int, in r: Rect) -> [Rect] {
        Array(repeating: r, count: n)
    }
}

/// Every window a full-height column, side by side. Equal widths until you resize one.
public struct Columns: Layout {
    /// Relative widths; only used while the window count matches. A new or closed window
    /// starts over from equal widths.
    public var weights: [Double] = []
    public init() {}
    public var name: String { "|||" }
    public func layout(count: Int, focused: Int, in area: Rect) -> [Rect] {
        weights.count == count ? area.columns(weights: weights) : area.columns(count)
    }
    public mutating func handle(_ message: LayoutMessage) {
        if case .resizeTo(let i, let n, let w, _) = message { weights.setShare(i, n, w) } else { weights.resize(message) }
    }
}

/// Every window a full-width row, stacked top to bottom. Equal heights until resized.
public struct Rows: Layout {
    public var weights: [Double] = []
    public init() {}
    public var name: String { "☰" }
    public func layout(count: Int, focused: Int, in area: Rect) -> [Rect] {
        weights.count == count ? area.rows(weights: weights) : area.rows(count)
    }
    public mutating func handle(_ message: LayoutMessage) {
        if case .resizeTo(let i, let n, _, let h) = message { weights.setShare(i, n, h) } else { weights.resize(message) }
    }
}

extension Array where Element == Double {
    /// Grow or shrink one share by 15% of an equal share, keeping every share at least
    /// a third of an equal one.
    mutating func resize(_ m: LayoutMessage) {
        switch m {
        case .resize(let i, let n, let grow):
            guard n > 1, i < n else { return }
            if count != n { self = Array(repeating: 1, count: n) }
            let floor = 1.0 / 3, step = 0.15
            let target = grow ? self[i] + step : Swift.max(floor, self[i] - step)
            // Take from (or give to) the others evenly, never pushing one below the floor.
            var delta = target - self[i]
            let others = indices.filter { $0 != i }
            if delta > 0 {
                let room = others.reduce(0) { $0 + Swift.max(0, self[$1] - floor) }
                delta = Swift.min(delta, room)
                guard delta > 0 else { return }
                for j in others { self[j] -= delta * Swift.max(0, self[j] - floor) / room }
            } else {
                for j in others { self[j] -= delta / Double(others.count) }
            }
            self[i] += delta
        case .resetSizes: self = []
        default: break
        }
    }

    /// Give share `share` (0...1) of the total to `i`, scaling the others to fill the rest.
    mutating func setShare(_ i: Int, _ n: Int, _ share: Double) {
        guard n > 1, i < n else { return }
        if count != n { self = Array(repeating: 1, count: n) }
        let floor = 1.0 / 3 / Double(n)            // a third of an equal share, as a fraction
        let s = Swift.min(1 - floor * Double(n - 1), Swift.max(floor, share))
        let othersTotal = indices.filter { $0 != i }.reduce(0) { $0 + self[$1] }
        let total = Double(n)
        for j in indices where j != i { self[j] = othersTotal > 0 ? self[j] / othersTotal * (1 - s) * total : (1 - s) * total / Double(n - 1) }
        self[i] = s * total
    }
}

/// A near-square grid.
public struct Grid: Layout {
    public init() {}
    public var name: String { "###" }
    public func layout(count n: Int, focused: Int, in r: Rect) -> [Rect] {
        guard n > 0 else { return [] }
        let cols = Int(Double(n).squareRoot().rounded(.up))
        let fullRows = n / cols
        let rem = n % cols
        let rowCount = fullRows + (rem > 0 ? 1 : 0)
        var out = [Rect]()
        out.reserveCapacity(n)
        for (i, row) in r.rows(rowCount).enumerated() {
            let inRow = (i == rowCount - 1 && rem > 0) ? rem : cols
            out.append(contentsOf: row.columns(inRow))
        }
        return out
    }
}

/// Main window centred with the stack split either side. Good for ultrawide displays.
public struct CenteredMain: Layout {
    public var ratio: Double
    public var ratioStep: Double
    public init(ratio: Double = 0.5, ratioStep: Double = 0.05) { self.ratio = ratio; self.ratioStep = ratioStep }
    public var name: String { "|M|" }

    public func layout(count n: Int, focused: Int, in r: Rect) -> [Rect] {
        guard n > 0 else { return [] }
        if n == 1 { return [r] }
        if n == 2 { return [r.splitHorizontal(ratio).0, r.splitHorizontal(ratio).1] }
        let sideW = ((r.w * (1 - ratio)) / 2).rounded()
        let left = Rect(x: r.x, y: r.y, w: sideW, h: r.h)
        let main = Rect(x: r.x + sideW, y: r.y, w: r.w - 2 * sideW, h: r.h)
        let right = Rect(x: main.maxX, y: r.y, w: r.maxX - main.maxX, h: r.h)
        let rest = n - 1
        let nLeft = rest / 2
        let nRight = rest - nLeft
        return [main] + left.rows(nLeft) + right.rows(nRight)
    }

    public mutating func handle(_ message: LayoutMessage) {
        switch message {
        case .expandMain: ratio = min(0.9, ratio + ratioStep)
        case .shrinkMain: ratio = max(0.1, ratio - ratioStep)
        default: break
        }
    }
}

// MARK: - Transformers (penrose's LayoutTransformer)

/// Wraps another layout, forwarding messages and post-processing its output.
public protocol LayoutTransformer: Layout {
    var inner: any Layout { get set }
    func transformArea(_ area: Rect) -> Rect
    func transformRects(_ rects: [Rect], area: Rect) -> [Rect]
}

public extension LayoutTransformer {
    var name: String { inner.name }
    var stacksWindows: Bool { inner.stacksWindows }
    func transformArea(_ area: Rect) -> Rect { area }
    func transformRects(_ rects: [Rect], area: Rect) -> [Rect] { rects }
    func layout(count: Int, focused: Int, in area: Rect) -> [Rect] {
        let a = transformArea(area)
        return transformRects(inner.layout(count: count, focused: focused, in: a), area: a)
    }
    mutating func handle(_ message: LayoutMessage) { inner.handle(message) }
}

/// Gaps around the screen edge (`outer`) and between windows (`inner`).
public struct Gaps: LayoutTransformer {
    public var inner: any Layout
    public var outer: Double
    public var innerGap: Double
    public init(_ inner: any Layout, outer: Double = 8, inner innerGap: Double = 8) {
        self.inner = inner; self.outer = outer; self.innerGap = innerGap
    }
    public func transformArea(_ area: Rect) -> Rect { area.inset(outer) }
    public func transformRects(_ rects: [Rect], area: Rect) -> [Rect] {
        let half = innerGap / 2
        return rects.map { r in
            // Only inset edges that touch other windows, so outer gaps stay exact.
            let l = r.x > area.x + 0.5 ? half : 0
            let t = r.y > area.y + 0.5 ? half : 0
            let rr = r.maxX < area.maxX - 0.5 ? half : 0
            let b = r.maxY < area.maxY - 0.5 ? half : 0
            return Rect(x: r.x + l, y: r.y + t, w: max(1, r.w - l - rr), h: max(1, r.h - t - b))
        }
    }
}

/// Mirror the inner layout left-to-right.
public struct ReflectHorizontal: LayoutTransformer {
    public var inner: any Layout
    public init(_ inner: any Layout) { self.inner = inner }
    public func transformRects(_ rects: [Rect], area: Rect) -> [Rect] {
        rects.map { Rect(x: area.x + (area.maxX - $0.maxX), y: $0.y, w: $0.w, h: $0.h) }
    }
}

/// A lone window gets a centred column instead of the whole screen: `width` is its share
/// of the screen's width (0.7 leaves 15% empty on each side). Two or more windows tile
/// normally. Wrap it outside `Gaps` so the fraction is of the whole screen.
public struct SingleWindow: LayoutTransformer {
    public var inner: any Layout
    public var width: Double
    public init(_ inner: any Layout, width: Double = 0.7) {
        self.inner = inner; self.width = min(1, max(0.1, width))
    }
    public func transformRects(_ rects: [Rect], area: Rect) -> [Rect] {
        guard rects.count == 1, width < 1 else { return rects }
        return [Self.narrow(rects[0], in: area, width: width)]
    }

    public static func narrow(_ r: Rect, in area: Rect, width: Double) -> Rect {
        let w = min(r.w, (area.w * width).rounded())
        return Rect(x: (area.x + (area.w - w) / 2).rounded(), y: r.y, w: w, h: r.h)
    }
}

/// Mirror the inner layout top-to-bottom.
public struct ReflectVertical: LayoutTransformer {
    public var inner: any Layout
    public init(_ inner: any Layout) { self.inner = inner }
    public func transformRects(_ rects: [Rect], area: Rect) -> [Rect] {
        rects.map { Rect(x: $0.x, y: area.y + (area.maxY - $0.maxY), w: $0.w, h: $0.h) }
    }
}

/// Reserve space on the screen edges, e.g. for a status bar.
public struct ReserveEdges: LayoutTransformer {
    public var inner: any Layout
    public var top, bottom, left, right: Double
    public init(_ inner: any Layout, top: Double = 0, bottom: Double = 0, left: Double = 0, right: Double = 0) {
        self.inner = inner; self.top = top; self.bottom = bottom; self.left = left; self.right = right
    }
    public func transformArea(_ a: Rect) -> Rect {
        Rect(x: a.x + left, y: a.y + top, w: max(1, a.w - left - right), h: max(1, a.h - top - bottom))
    }
}

public extension Layout {
    func gaps(outer: Double = 8, inner: Double = 8) -> Gaps { Gaps(self, outer: outer, inner: inner) }
    func reflectedHorizontally() -> ReflectHorizontal { ReflectHorizontal(self) }
    func reflectedVertically() -> ReflectVertical { ReflectVertical(self) }
}

// MARK: - Layout stack

/// The set of layouts a workspace can cycle through, with one active.
public struct LayoutStack {
    public private(set) var layouts: [any Layout]
    /// Stable names for selecting a layout (`layout grid`). Defaults to each layout's symbol.
    public private(set) var ids: [String]
    public private(set) var index: Int = 0

    public init(_ layouts: [any Layout], ids: [String]? = nil) {
        precondition(!layouts.isEmpty, "a workspace needs at least one layout")
        precondition(ids == nil || ids!.count == layouts.count, "one id per layout")
        self.layouts = layouts
        self.ids = ids ?? layouts.map(\.name)
    }

    public var current: any Layout { layouts[index] }
    public var currentID: String { ids[index] }
    public var name: String { current.name }

    public mutating func next() { index = (index + 1) % layouts.count }
    public mutating func previous() { index = (index - 1 + layouts.count) % layouts.count }
    public mutating func handle(_ m: LayoutMessage) { layouts[index].handle(m) }

    @discardableResult
    public mutating func select(_ id: String) -> Bool {
        guard let i = ids.firstIndex(of: id) else { return false }
        index = i
        return true
    }

    public func layout(count: Int, focused: Int, in area: Rect) -> [Rect] {
        current.layout(count: count, focused: focused, in: area)
    }
}
