import Cocoa

// On macOS 26.6 only an annotated session tap saw other apps’ type-13 events globally. During a stalled activation every signal could be delayed together.
class WindowAttentionEvents {
    // Private field offsets were verified against SLSEventRecord on macOS 26.6.
    private struct Fields {
        let targetPid: CGEventField
        let windowId: CGEventField
        let subtype: CGEventField

        init?() {
            guard let targetPid = CGEventField(rawValue: 40),
                  let windowId = CGEventField(rawValue: 51),
                  let subtype = CGEventField(rawValue: 83) else { return nil }
            self.targetPid = targetPid
            self.windowId = windowId
            self.subtype = subtype
        }
    }
    private static let fields = Fields()
    private static let appKitDefinedType = NSEvent.EventType.appKitDefined.rawValue

    private static var eventTap: CFMachPort?

    static func observe() {
        guard fields != nil else {
            Logger.debug { "attention tap: event fields unsupported" }
            TrackingTelemetryRecorder.attentionTapLifecycle(.uninstalled)
            return
        }
        eventTap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << appKitDefinedType),
            callback: handler,
            userInfo: nil)
        guard let eventTap else {
            Logger.debug { "attention tap: not installed" }
            TrackingTelemetryRecorder.attentionTapLifecycle(.uninstalled)
            return
        }
        guard let runLoop = BackgroundWork.inputDevicesThread?.runLoop,
              let source = CFMachPortCreateRunLoopSource(nil, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
            Logger.warning { "Could not attach the attention tap" }
            TrackingTelemetryRecorder.attentionTapLifecycle(.uninstalled)
            return
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        TrackingTelemetryRecorder.attentionTapLifecycle(.enabled)
    }

    static func reEnableTapIfNeeded() {
        if CGEvent.reEnableTapIfNeeded(eventTap, wanted: true) {
            TrackingTelemetryRecorder.attentionTapLifecycle(.enabled)
            Logger.warning { "attention tap re-enabled" }
        }
    }

    private static let handler: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            TrackingTelemetryRecorder.attentionTapLifecycle(.disabled)
            DispatchQueue.main.async { reEnableTapIfNeeded() }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == UInt32(appKitDefinedType) else { return Unmanaged.passUnretained(event) }
        decode(event)
        return Unmanaged.passUnretained(event)
    }

    // macOS 27.3 changed the record length without changing the target fields.
    private static func recordLength(_ event: CGEvent) -> Int64? {
        #if DEBUG
        return CGEventField(rawValue: 50).map { event.getIntegerValueField($0) }
        #else
        return nil
        #endif
    }

    private static func decode(_ event: CGEvent) {
        guard let fields else { return }
        let subtype = Int(event.getIntegerValueField(fields.subtype))
        guard let kind = AttentionSubtype(rawValue: subtype) else { return other(subtype) }
        let length = recordLength(event)
        guard let target = SessionTapTarget(pid: event.getIntegerValueField(fields.targetPid),
                                            wid: event.getIntegerValueField(fields.windowId)) else {
            return TrackingTelemetryRecorder.attentionTapInvalid(length: length, subtype: subtype)
        }
        DispatchQueue.main.async { deliver(kind, length: length, target: target) }
    }

    private static func deliver(_ kind: AttentionSubtype, length: Int64?, target: SessionTapTarget) {
        guard !isOurOwnPanel(target.pid) else { return }
        TrackingTelemetryRecorder.sessionTapEvent(length: length, subtype: kind.rawValue, target: target)
        // A resign can name the window which just acquired key. Neither it nor a cycle confirms focus.
        guard kind == .clickActivate || kind == .clickReactivate else { return }
        AttentionEngine.activationClick(pid: target.pid, wid: target.wid)
    }

    private static func isOurOwnPanel(_ pid: pid_t) -> Bool {
        pid == RemoteAXProcess.localPID
    }

    private static func other(_ subtype: Int) {
        guard Logger.debugEnabled else { return }
        Logger.debug { "attention tap: unhandled subtype \(subtype)" }
    }
}

enum AttentionSubtype: Int {
    // CGXSendDeferredAct was the only subtype observed on a cross-app click.
    case clickActivate = 9
    // CGXSendReactivate was silent for in-app clicks.
    case clickReactivate = 18
    // _XCycleWindows emitted no subtype 19 in observed Cmd+` cycles.
    case commandBacktick = 19
    case resignA = 22
    case resignB = 23
}
