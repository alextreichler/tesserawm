import Carbon.HIToolbox
import TesseraCore

/// Global hotkeys through Carbon's RegisterEventHotKey.
///
/// This is the cheapest way to get global keys on macOS: the window server matches
/// the chord and only wakes us for our own bindings, so we never see (or slow down)
/// ordinary typing, and it needs no Input Monitoring permission, unlike a CGEventTap.
final class HotKeys {
    private var refs: [EventHotKeyRef] = []
    private var handlers: [UInt32: () -> Void] = [:]
    private var handlerRef: EventHandlerRef?
    private static let signature: OSType = 0x5453_5352 // 'TSSR'

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            guard let event, let ctx else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard err == noErr else { return err }
            let this = Unmanaged<HotKeys>.fromOpaque(ctx).takeUnretainedValue()
            this.handlers[hk.id]?()
            return noErr
        }, 1, &spec, me, &handlerRef)
    }

    deinit { unregisterAll(); if let h = handlerRef { RemoveEventHandler(h) } }

    /// Register a chord. Returns false if another app already owns it.
    @discardableResult
    func register(_ chord: KeyChord, _ handler: @escaping () -> Void) -> Bool {
        let id = UInt32(handlers.count + 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(chord.keyCode, Self.carbonModifiers(chord.modifiers),
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs.append(ref)
        handlers[id] = handler
        return true
    }

    func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll(); handlers.removeAll()
    }

    static func carbonModifiers(_ m: Modifiers) -> UInt32 {
        var c: UInt32 = 0
        if m.contains(.option) { c |= UInt32(optionKey) }
        if m.contains(.control) { c |= UInt32(controlKey) }
        if m.contains(.shift) { c |= UInt32(shiftKey) }
        if m.contains(.command) { c |= UInt32(cmdKey) }
        return c
    }
}
