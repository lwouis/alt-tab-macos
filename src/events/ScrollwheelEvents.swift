import Cocoa

final class InputTap {
    // The port belongs to the event run loop. All enables and invalidation are serialized
    // under registration, including recovery requested by the main thread.
    private struct Registration {
        let port: CFMachPort
        var enabled = false
    }

    private let registration = Locked<Registration?>(nil)

    func install(_ port: CFMachPort) {
        registration.withLock {
            if let previous = $0 { CFMachPortInvalidate(previous.port) }
            $0 = Registration(port: port)
        }
    }

    func toggle(_ enabled: Bool) {
        registration.withLock {
            guard let tap = $0, tap.enabled != enabled else { return }
            $0?.enabled = enabled
            CGEvent.tapEnable(tap: tap.port, enable: enabled)
        }
    }

    func reEnableTapIfNeeded() {
        let restored = registration.withLock { state in
            guard let tap = state else { return false }
            return CGEvent.reEnableTapIfNeeded(tap.port, wanted: tap.enabled)
        }
        if restored { Logger.warning { "Input tap restored" } }
    }

    func stopForRecovery() {
        registration.withLock {
            guard let tap = $0 else { return }
            $0 = nil
            CFMachPortInvalidate(tap.port)
        }
    }
}

enum ScrollwheelEvents {
    private static let tap = InputTap()

    static func stopForRecovery() { tap.stopForRecovery() }

    static func observe() {
        guard let port = CGEvent.createRequiredTap(.scroll, eventsOfInterest: NSEvent.EventTypeMask.scrollWheel.rawValue,
                                                           callback: handleEvent) else { return }
        tap.install(port)
    }

    static func toggle(_ enabled: Bool) { tap.toggle(enabled) }

    static func reEnableTapIfNeeded() { tap.reEnableTapIfNeeded() }

    private static let handleEvent: CGEventTapCallBack = { _, type, event, _ in
        if type == .scrollWheel, event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 { return nil }
        if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout { tap.reEnableTapIfNeeded() }
        return Unmanaged.passUnretained(event)
    }
}
