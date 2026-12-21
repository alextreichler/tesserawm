import ApplicationServices
import AppKit
import TesseraCore

/// Private but long-stable HIServices call (used by yabai, AeroSpace, Rectangle, Amethyst):
/// maps an AX window element to its CGWindowID, our stable window identity.
@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Thin, allocation-conscious helpers over the C Accessibility API.
enum AX {
    /// Bound every AX round trip so a hung app can never stall the window manager.
    static let messagingTimeout: Float = 0.25

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, messagingTimeout)
        return e
    }

    @inline(__always)
    static func get<T>(_ e: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func bool(_ e: AXUIElement, _ attr: String) -> Bool {
        (get(e, attr) as Bool?) ?? false
    }

    @inline(__always)
    @discardableResult
    static func set(_ e: AXUIElement, _ attr: String, _ v: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(e, attr as CFString, v)
    }

    static func windowID(_ e: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(e, &id) == .success && id != 0 ? id : nil
    }

    static func windows(_ app: AXUIElement) -> [AXUIElement] {
        (get(app, kAXWindowsAttribute) as [AXUIElement]?) ?? []
    }

    static func isSettable(_ e: AXUIElement, _ attr: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, attr as CFString, &settable) == .success && settable.boolValue
    }

    // MARK: Geometry

    static func position(_ e: AXUIElement) -> CGPoint? {
        guard let v: AXValue = get(e, kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v, .cgPoint, &p) ? p : nil
    }

    static func size(_ e: AXUIElement) -> CGSize? {
        guard let v: AXValue = get(e, kAXSizeAttribute) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v, .cgSize, &s) ? s : nil
    }

    static func frame(_ e: AXUIElement) -> Rect? {
        guard let p = position(e), let s = size(e) else { return nil }
        return Rect(x: p.x, y: p.y, w: s.width, h: s.height)
    }

    @discardableResult
    static func setPosition(_ e: AXUIElement, x: Double, y: Double) -> Bool {
        var p = CGPoint(x: x, y: y)
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        return set(e, kAXPositionAttribute, v) == .success
    }

    @discardableResult
    static func setSize(_ e: AXUIElement, w: Double, h: Double) -> Bool {
        var s = CGSize(width: w, height: h)
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        return set(e, kAXSizeAttribute, v) == .success
    }

    // MARK: Actions

    static func raise(_ e: AXUIElement) {
        AXUIElementPerformAction(e, kAXRaiseAction as CFString)
    }

    static func press(_ e: AXUIElement) {
        AXUIElementPerformAction(e, kAXPressAction as CFString)
    }

    /// Run `body` with the app's AXEnhancedUserInterface switched off.
    ///
    /// Chromium/Electron apps and anything that enables enhanced UI for VoiceOver animate
    /// every frame change, which makes tiling visibly slow. Turning it off around our
    /// writes makes them instant; we restore it afterwards so assistive tech keeps working.
    @inline(__always)
    static func withoutEnhancedUI(_ app: AXUIElement, _ body: () -> Void) {
        let attr = "AXEnhancedUserInterface"
        let was = bool(app, attr)
        if was { set(app, attr, kCFBooleanFalse) }
        body()
        if was { set(app, attr, kCFBooleanTrue) }
    }
}
