import AppKit
import QuartzCore
import TesseraCore

/// Coloured outlines around managed windows.
///
/// Each border is a click-through, borderless, transparent window of our own whose only
/// content is a layer border. It sits in the gap just outside the window it outlines, so it
/// never covers content, and is ordered directly above that window. No private APIs.
///
/// Cost: borders are diffed like frames. A refresh that changes nothing touches no border;
/// a moved window is one `setFrame` on our own window, which needs no Accessibility call.
final class Borders {
    enum Kind { case active, inactive, floating }

    private final class Overlay {
        let window: NSWindow
        let layer: CALayer
        var rect: Rect?
        var color: Color?

        init() {
            window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            window.level = .normal
            window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
            let view = NSView()
            view.wantsLayer = true
            layer = view.layer!
            window.contentView = view
        }
    }

    private(set) var style: BorderSpec
    private var overlays: [WindowID: Overlay] = [:]

    init(_ style: BorderSpec) { self.style = style }

    func restyle(_ s: BorderSpec) {
        guard s != style else { return }
        style = s
        for o in overlays.values { o.rect = nil; o.color = nil } // force a redraw
    }

    /// Show exactly these borders (rects in AX coordinates) and hide every other one.
    /// Returns true when any border was newly shown, so the caller can re-order.
    @discardableResult
    func update(_ items: [(id: WindowID, rect: Rect, kind: Kind)]) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var seen = Set<WindowID>()
        seen.reserveCapacity(items.count)
        var shown = false
        let h = WindowManager.primaryHeight
        let bw = style.width
        for (id, rect, kind) in items {
            let color: Color?
            switch kind {
            case .active: color = style.active
            case .inactive: color = style.inactive
            case .floating: color = style.floating ?? style.inactive
            }
            guard let color, color.a > 0 else { continue }
            seen.insert(id)
            let o = overlays[id] ?? { let n = Overlay(); overlays[id] = n; return n }()
            if o.color != color {
                o.layer.borderColor = CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a)
                o.layer.borderWidth = bw
                o.layer.cornerRadius = style.radius > 0 ? style.radius + bw : 0
                o.color = color
            }
            if o.rect.map({ !$0.approximatelyEquals(rect) }) ?? true {
                let f = NSRect(x: rect.x - bw, y: h - rect.y - rect.h - bw, width: rect.w + 2 * bw, height: rect.h + 2 * bw)
                o.window.setFrame(f, display: false)
                if o.rect == nil { shown = true }
                o.rect = rect
            }
            if !o.window.isVisible { shown = true }
        }
        for (id, o) in overlays where !seen.contains(id) {
            if o.window.isVisible { o.window.orderOut(nil) }
            o.rect = nil
        }
        return shown
    }

    /// Move one border, e.g. when its floating window was dragged.
    func move(_ id: WindowID, to rect: Rect) {
        guard let o = overlays[id], o.window.isVisible, let old = o.rect, !old.approximatelyEquals(rect) else { return }
        let bw = style.width, h = WindowManager.primaryHeight
        CATransaction.begin(); CATransaction.setDisableActions(true)
        o.window.setFrame(NSRect(x: rect.x - bw, y: h - rect.y - rect.h - bw, width: rect.w + 2 * bw, height: rect.h + 2 * bw), display: false)
        CATransaction.commit()
        o.rect = rect
    }

    func hide(_ id: WindowID) {
        guard let o = overlays[id] else { return }
        o.window.orderOut(nil)
        o.rect = nil
    }

    func forget(_ id: WindowID) {
        overlays.removeValue(forKey: id)?.window.orderOut(nil)
    }

    func removeAll() {
        for o in overlays.values { o.window.orderOut(nil) }
        overlays.removeAll()
    }

    /// Put each border directly above its window. Only needed when stacking changed.
    func reorder(_ ids: [WindowID]) {
        for id in ids {
            guard let o = overlays[id], o.rect != nil else { continue }
            o.window.order(.above, relativeTo: Int(id))
        }
    }

    var visibleIDs: [WindowID] { overlays.compactMap { $0.value.rect != nil ? $0.key : nil } }
}
