import ApplicationServices
import AppKit
import TesseraCore


/// What a manage hook sees about a new window.
public struct WindowInfo: Sendable {
    public let id: WindowID
    public let pid: pid_t
    public let appName: String
    public let bundleID: String?
    public let title: String
    public let role: String
    public let subrole: String
    /// False for windows whose size the app does not let us change (fixed-size panels, etc).
    public let resizable: Bool
}

/// A managed window. Owned by the main thread, except during a layout pass where
/// each app's windows are written by exactly one worker (see `WindowManager.apply`).
final class Window {
    let id: WindowID
    let pid: pid_t
    let element: AXUIElement
    let info: WindowInfo

    /// The frame we last applied, or last observed via a move/resize notification.
    var frame: Rect?
    /// True while parked off screen because its workspace is hidden.
    var parked = false
    /// Where a floating window was before it was parked.
    var floatingFrame: Rect?
    /// The frame the app actually took after our last write (apps may round or clamp it).
    /// Only read when borders are on.
    var actual: Rect?
    /// When we last wrote this window's frame: move/resize notifications shortly after are
    /// our own echo, not the user or the app.
    var wroteAt: UInt64 = 0

    init(id: WindowID, pid: pid_t, element: AXUIElement, info: WindowInfo) {
        self.id = id; self.pid = pid; self.element = element; self.info = info
    }
}

/// A running application we observe.
final class App {
    let pid: pid_t
    let element: AXUIElement
    let running: NSRunningApplication
    var observer: AXObserver?
    var windows: Set<WindowID> = []

    init(_ running: NSRunningApplication) {
        self.running = running
        self.pid = running.processIdentifier
        self.element = AX.app(pid)
    }

    var name: String { running.localizedName ?? running.bundleIdentifier ?? "pid \(pid)" }
}
