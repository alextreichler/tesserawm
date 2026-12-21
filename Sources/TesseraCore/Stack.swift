/// A non-empty zipper over a list with a focused element (penrose's `Stack`).
///
/// `up` holds the elements above the focus, nearest first; `down` the elements
/// below it, nearest first. Focus movement and swaps are O(1) amortised.
public struct Stack<T: Hashable>: Equatable {
    public var up: [T]      // reversed: up.last is the head of the list
    public var focus: T
    public var down: [T]

    public init(up: [T] = [], focus: T, down: [T] = []) {
        self.up = up; self.focus = focus; self.down = down
    }

    /// Build from a list, focusing `focusIndex` (clamped). Returns nil for an empty list.
    public init?(_ items: [T], focusIndex: Int = 0) {
        guard !items.isEmpty else { return nil }
        let i = min(max(focusIndex, 0), items.count - 1)
        self.up = Array(items[..<i].reversed())
        self.focus = items[i]
        self.down = Array(items[(i + 1)...])
    }

    public var count: Int { up.count + 1 + down.count }
    public var focusIndex: Int { up.count }
    public var head: T { up.last ?? focus }

    /// All elements in order, head first.
    public var items: [T] {
        var out = [T]()
        out.reserveCapacity(count)
        out.append(contentsOf: up.reversed())
        out.append(focus)
        out.append(contentsOf: down)
        return out
    }

    public func contains(_ t: T) -> Bool { focus == t || up.contains(t) || down.contains(t) }

    /// Insert a new element above the focus and focus it (the previous focus moves down one).
    public mutating func insert(_ t: T) {
        down.insert(focus, at: 0)
        focus = t
    }

    /// Insert at the bottom of the stack without changing focus.
    public mutating func append(_ t: T) {
        down.append(t)
    }

    /// Remove an element. Focus moves to the next element down, else up. Nil if the stack becomes empty.
    public func removing(_ t: T) -> Stack? {
        var s = self
        if s.focus == t {
            if !s.down.isEmpty { s.focus = s.down.removeFirst(); return s }
            if !s.up.isEmpty { s.focus = s.up.removeFirst(); return s }
            return nil
        }
        if let i = s.up.firstIndex(of: t) { s.up.remove(at: i); return s }
        if let i = s.down.firstIndex(of: t) { s.down.remove(at: i); return s }
        return s
    }

    public mutating func focusDown() {
        if !down.isEmpty {
            up.insert(focus, at: 0)
            focus = down.removeFirst()
        } else if !up.isEmpty {
            // wrap to the head
            let all = items
            self = Stack(all, focusIndex: 0)!
        }
    }

    public mutating func focusUp() {
        if !up.isEmpty {
            down.insert(focus, at: 0)
            focus = up.removeFirst()
        } else if !down.isEmpty {
            let all = items
            self = Stack(all, focusIndex: all.count - 1)!
        }
    }

    /// Focus the given element if present. Returns whether it was found.
    @discardableResult
    public mutating func focusOn(_ t: T) -> Bool {
        if focus == t { return true }
        let all = items
        guard let i = all.firstIndex(of: t) else { return false }
        self = Stack(all, focusIndex: i)!
        return true
    }

    /// Swap the focused element with the one below it (wrapping to the head).
    public mutating func swapDown() {
        if !down.isEmpty {
            up.insert(down.removeFirst(), at: 0)
        } else if !up.isEmpty {
            // focus is last: move it to the head
            down = up.reversed()
            up = []
        }
    }

    /// Swap the focused element with the one above it (wrapping to the tail).
    public mutating func swapUp() {
        if !up.isEmpty {
            down.insert(up.removeFirst(), at: 0)
        } else if !down.isEmpty {
            up = down.reversed()
            down = []
        }
    }

    /// Rotate all elements down one position, keeping the focus on the same element.
    public mutating func rotateDown() {
        guard count > 1 else { return }
        var all = items
        all.insert(all.removeLast(), at: 0)
        self = Stack(all, focusIndex: all.firstIndex(of: focus)!)!
    }

    public mutating func rotateUp() {
        guard count > 1 else { return }
        var all = items
        all.append(all.removeFirst())
        self = Stack(all, focusIndex: all.firstIndex(of: focus)!)!
    }

    /// Swap the focused element with the head (promote to main). If it is already the head,
    /// swap it with the element below, xmonad-style.
    public mutating func swapFocusAndHead() {
        var all = items
        let i = focusIndex
        if i == 0 {
            guard all.count > 1 else { return }
            all.swapAt(0, 1)
            self = Stack(all, focusIndex: 0)!
        } else {
            all.swapAt(0, i)
            self = Stack(all, focusIndex: 0)!
        }
    }
}
