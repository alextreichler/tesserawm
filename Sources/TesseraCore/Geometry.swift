/// A rectangle in global top-left-origin coordinates (the Accessibility API's coordinate space).
public struct Rect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    @inlinable
    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    public static let zero = Rect(x: 0, y: 0, w: 0, h: 0)

    @inlinable public var maxX: Double { x + w }
    @inlinable public var maxY: Double { y + h }
    @inlinable public var midX: Double { x + w / 2 }
    @inlinable public var midY: Double { y + h / 2 }

    public var description: String { "(\(x), \(y)) \(w)x\(h)" }

    /// Shrink by `n` on every side, never going below 1x1.
    @inlinable
    public func inset(_ n: Double) -> Rect {
        Rect(x: x + n, y: y + n, w: max(1, w - 2 * n), h: max(1, h - 2 * n))
    }

    /// Split at `ratio` of the width: (left, right).
    @inlinable
    public func splitHorizontal(_ ratio: Double) -> (Rect, Rect) {
        let lw = (w * ratio).rounded()
        return (Rect(x: x, y: y, w: lw, h: h), Rect(x: x + lw, y: y, w: w - lw, h: h))
    }

    /// Split at `ratio` of the height: (top, bottom).
    @inlinable
    public func splitVertical(_ ratio: Double) -> (Rect, Rect) {
        let th = (h * ratio).rounded()
        return (Rect(x: x, y: y, w: w, h: th), Rect(x: x, y: y + th, w: w, h: h - th))
    }

    /// `n` equal rows, the rounding remainder absorbed by the last.
    public func rows(_ n: Int) -> [Rect] {
        guard n > 0 else { return [] }
        let step = (h / Double(n)).rounded(.down)
        return (0..<n).map { i in
            let top = y + Double(i) * step
            return Rect(x: x, y: top, w: w, h: i == n - 1 ? maxY - top : step)
        }
    }

    /// Columns sized by relative weights, the rounding remainder absorbed by the last.
    public func columns(weights: [Double]) -> [Rect] {
        let total = weights.reduce(0, +)
        guard !weights.isEmpty, total > 0 else { return columns(weights.count) }
        var left = x
        return weights.enumerated().map { i, wt in
            let width = i == weights.count - 1 ? maxX - left : (w * wt / total).rounded(.down)
            defer { left += width }
            return Rect(x: left, y: y, w: width, h: h)
        }
    }

    /// Rows sized by relative weights, the rounding remainder absorbed by the last.
    public func rows(weights: [Double]) -> [Rect] {
        let total = weights.reduce(0, +)
        guard !weights.isEmpty, total > 0 else { return rows(weights.count) }
        var top = y
        return weights.enumerated().map { i, wt in
            let height = i == weights.count - 1 ? maxY - top : (h * wt / total).rounded(.down)
            defer { top += height }
            return Rect(x: x, y: top, w: w, h: height)
        }
    }

    /// `n` equal columns, the rounding remainder absorbed by the last.
    public func columns(_ n: Int) -> [Rect] {
        guard n > 0 else { return [] }
        let step = (w / Double(n)).rounded(.down)
        return (0..<n).map { i in
            let left = x + Double(i) * step
            return Rect(x: left, y: y, w: i == n - 1 ? maxX - left : step, h: h)
        }
    }

    @inlinable
    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px < maxX && py >= y && py < maxY
    }

    /// Approximate equality: the Accessibility API rounds frames, so treat sub-pixel differences as equal.
    @inlinable
    public func approximatelyEquals(_ o: Rect, tolerance: Double = 1) -> Bool {
        abs(x - o.x) <= tolerance && abs(y - o.y) <= tolerance
            && abs(w - o.w) <= tolerance && abs(h - o.h) <= tolerance
    }
}
