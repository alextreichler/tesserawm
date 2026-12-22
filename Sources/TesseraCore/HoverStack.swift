/// Decides whether focusing a window by hovering would cover something that should stay
/// on top. Pure, so it can be tested without a screen.
public enum HoverStack {
    public enum Role: Sendable {
        /// Moves to the front when the hovered window gets focus.
        case comesForward
        /// A dialog or floating window of another app.
        case keepOnTop
    }

    public struct Entry: Sendable {
        public var rect: Rect
        public var role: Role
        public init(_ rect: Rect, _ role: Role) { self.rect = rect; self.role = role }
    }

    /// `stack` is ordered front to back. True if a window that comes forward lies under
    /// one to keep on top. Those already behind have nothing to lose and do not count.
    public static func wouldBury(_ stack: [Entry]) -> Bool {
        var above: [Rect] = []
        for e in stack {
            switch e.role {
            case .keepOnTop: above.append(e.rect)
            case .comesForward:
                if above.contains(where: { a in
                    min(a.maxX, e.rect.maxX) - max(a.x, e.rect.x) > 1 && min(a.maxY, e.rect.maxY) - max(a.y, e.rect.y) > 1
                }) { return true }
            }
        }
        return false
    }
}
