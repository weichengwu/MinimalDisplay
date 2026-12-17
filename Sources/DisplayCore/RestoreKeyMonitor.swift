import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Passive session listener. The caller checks Input Monitoring authorization before starting it.
final class RestoreKeyMonitor {
    private let receive: () -> Void
    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    init(receive: @escaping () -> Void) { self.receive = receive }

    var running: Bool { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start() -> Bool {
        if running { return true }
        stop()
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, context in
                if let context {
                    Unmanaged<RestoreKeyMonitor>.fromOpaque(context).takeUnretainedValue().handle(type, event)
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return running
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout, let port, CGPreflightListenEventAccess() {
            CGEvent.tapEnable(tap: port, enable: true)
            return
        }
        guard type == .keyDown, !IsSecureEventInputEnabled(), Self.matchesRestoreKey(event) else { return }
        receive()
    }

    static func matchesRestoreKey(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        guard code == Int64(kVK_ANSI_9) || code == Int64(kVK_ANSI_Keypad9) else { return false }
        return event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift, .maskSecondaryFn])
            == [.maskControl, .maskAlternate, .maskCommand]
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    deinit { stop() }
}
