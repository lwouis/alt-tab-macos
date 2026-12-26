import Cocoa

enum TrackpadEvents {
    private static let detector = InputTap()
    private static let absorber = InputTap()
    private static let preference = Locked(GesturePreference.disabled)
    private static var pending: (absorber: CGEvent.PreparedTap, detector: CGEvent.PreparedTap)?
    private static var input = GestureInput()

    static func stopForRecovery() {
        precondition(Thread.isMainThread)
        pending = nil
        preference.snapshot = .disabled
        absorber.stopForRecovery()
        detector.stopForRecovery()
    }

    static func observe() {
        // Head insertion reverses creation order (macOS 26.5), regardless of run-loop registration.
        // The listener has to decide before the active tap handles the same event.
        let mask = NSEvent.EventTypeMask.gesture.rawValue
        guard let swallow = CGEvent.prepareRequiredTap(.trackpad, eventsOfInterest: mask, callback: absorbEvent) else { return }
        absorber.install(swallow.port)
        guard let listen = CGEvent.prepareRequiredTap(.trackpadDetect, eventsOfInterest: mask, callback: handleEvent) else { return }
        detector.install(listen.port)
        pending = (swallow, listen)
        ScrollwheelEvents.observe()
        guard !StartupRecovery.isRecovering else { return }
        configure(Preferences.nextWindowGesture)
    }

    static func configure(_ gesture: GesturePreference) {
        precondition(Thread.isMainThread)
        let previous = preference.snapshot
        guard previous != gesture else { return }
        // Validate both ports at startup, but start the extra thread only on first use.
        if gesture != .disabled, let pending {
            guard pending.absorber.attach() != nil, pending.detector.attach() != nil else { return }
            self.pending = nil
        }
        preference.snapshot = gesture
        detector.toggle(gesture != .disabled)
        if previous != .disabled { resetInput() }
    }

    static func reEnableTapIfNeeded() {
        detector.reEnableTapIfNeeded()
        absorber.reEnableTapIfNeeded()
    }

    static func reset() {
        precondition(Thread.isMainThread)
        if preference.snapshot != .disabled { resetInput() }
    }

    private static func resetInput() {
        BackgroundWork.trackpadGesturesThread?.async {
            absorber.toggle(false)
            ScrollwheelEvents.toggle(false)
            input.reset()
        }
    }

    private static let absorbEvent: CGEventTapCallBack = { _, type, event, _ in
        if type.rawValue == NSEvent.EventType.gesture.rawValue {
            guard let thread = BackgroundWork.trackpadGesturesThread else { return Unmanaged.passUnretained(event) }
            thread.preconditionIsCurrent()
            if input.absorb { return nil }
        } else if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            absorber.reEnableTapIfNeeded()
        }
        return Unmanaged.passUnretained(event)
    }

    private static let handleEvent: CGEventTapCallBack = { _, type, event, _ in
        if type.rawValue == NSEvent.EventType.gesture.rawValue {
            guard let thread = BackgroundWork.trackpadGesturesThread else { return Unmanaged.passUnretained(event) }
            thread.preconditionIsCurrent()
            let gesture = preference.snapshot
            let frame = gesture == .disabled ? nil : decode(event)
            input.handle(frame, gesture)
        } else if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            detector.reEnableTapIfNeeded()
        }
        return Unmanaged.passUnretained(event)
    }

    private struct Touches {
        let session: UUID?
        var count: Int { ids.count }
        let ids: Set<String>
        let active: [GestureTouch]
    }

    private static func decode(_ source: CGEvent) -> Touches? {
        // AppKit needs the main thread. The event is borrowed until this callback returns.
        // Keep detection and absorption together so the active tap sees this event’s verdict.
        dispatchPrecondition(condition: .notOnQueue(.main))
        return DispatchQueue.main.sync { Decoder.read(source) }
    }

    private enum Decoder {
        private static var didLogFirstGesture = false
        private static var emptyTouchEvents = 0
        private static var didWarnUnreadableTouch = false

        static func read(_ event: CGEvent) -> Touches? {
            assert(Thread.isMainThread)
            guard let decoded = NSEvent(cgEvent: event) else {
                report("gesture decode: the CGEvent did not convert to an NSEvent")
                return nil
            }
            let touches = decoded.allTouches().filter { $0.type == .indirect }
            if !didLogFirstGesture { reportFirstDecode(touches) }
            guard !touches.isEmpty else { return nil }
            let down = touches.filter { $0.phase == .began || $0.phase == .moved || $0.phase == .stationary }
            let session = SwitcherSession.activeId
            guard session != nil || down.count > 1 else {
                return Touches(session: nil, ids: [], active: [])
            }
            let ids = Set(down.map { "\($0.identity)" })
            let active = touches.filter { !$0.isResting && ($0.phase == .began || $0.phase == .moved) }.map {
                GestureTouch(id: "\($0.identity)", position: position($0), isBegan: $0.phase == .began)
            }
            return Touches(session: session, ids: ids, active: active)
        }

        private static func reportFirstDecode(_ touches: Set<NSTouch>) {
            if touches.isEmpty {
                emptyTouchEvents += 1
                if emptyTouchEvents >= 20 { report("gesture decode: 0 touches on \(emptyTouchEvents) events") }
                return
            }
            let unreadable = touches.filter { position($0) == nil }.count
            let result = unreadable == 0 ? "position ok" : "position unavailable on \(unreadable)"
            report("gesture decode: \(touches.count) touches, \(result)")
        }

        private static func report(_ message: String) {
            guard !didLogFirstGesture else { return }
            didLogFirstGesture = true
            Logger.info { message }
        }

        private static func position(_ touch: NSTouch) -> CGPoint? {
            // Universal Control can forward an indirect touch whose getter raises an Objective-C exception (#5499).
            var point: CGPoint?
            ObjCExceptionCatcher.attempt { point = touch.normalizedPosition }
            if point == nil, !didWarnUnreadableTouch {
                didWarnUnreadableTouch = true
                Logger.debug { "Ignoring unreadable touch positions" }
            }
            return point
        }
    }

    private struct GestureInput {
        var absorb = false
        private var canAbsorb = false
        private var trigger = GestureTriggerKernel()
        private var navigation = GestureTracker()

        mutating func reset() {
            absorb = false
            canAbsorb = false
            navigation.reset()
            trigger.reset()
        }

        mutating func handle(_ touches: Touches?, _ gesture: GesturePreference) {
            absorb = false
            guard let touches, let swipe = gesture.swipe else { return }
            let fingers = swipe.fingers.rawValue
            let session = touches.session
            // An active HID tap delays cursor motion behind every gesture callback (#5911).
            let needed = session != nil || touches.count >= fingers
            if needed != canAbsorb {
                canAbsorb = needed
                absorber.toggle(needed)
            }
            let ids = touches.ids
            let active = touches.active
            if let session {
                handleSession(session, touches.count, active, ids, fingers)
                absorb = true
                return
            }
            let frame = GestureTriggerKernel.Frame(active: active, down: ids, swipe: swipe)
            guard trigger.handle(frame) == .trigger else { return }
            absorb = true
            DispatchQueue.main.async {
                guard preference.snapshot == gesture, !SwitcherSession.isActive else { return }
                ScrollwheelEvents.toggle(true)
                performHapticFeedback()
                App.showUiOrCycleSelection(.gesture, false)
            }
        }

        private mutating func handleSession(_ sessionId: UUID, _ down: Int, _ active: [GestureTouch],
                                            _ ids: Set<String>, _ fingers: Int) {
            if down <= trigger.maxFingersDownDuringTrigger - fingers {
                DispatchQueue.main.async {
                    guard SwitcherSession.activeId == sessionId, let session = SwitcherSession.current,
                          session.profile == .gesture, !session.forceDoNothingOnRelease,
                          Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease else { return }
                    App.focusTarget()
                }
                return
            }
            navigation.prune(toTouchesDown: ids)
            guard active.count > 1 else { return }
            ScrollwheelEvents.toggle(true)
            let direction = swipe(active)
            DispatchQueue.main.async {
                guard SwitcherSession.activeId == sessionId else { return }
                CursorEvents.resetDeadzone()
                guard let direction else { return }
                performHapticFeedback()
                App.cycleSelection(direction, allowWrap: false)
            }
        }

        private mutating func swipe(_ active: [GestureTouch]) -> Direction? {
            guard !navigation.isNewGesture(active) else { return nil }
            let distance = navigation.averageDistance(active)
            let (x, y) = (abs(distance.x), abs(distance.y))
            guard max(x, y) > 0.03 else { return nil }
            navigation.rebase(active, horizontally: x >= y)
            return x >= y ? (distance.x < 0 ? .left : .right) : (distance.y < 0 ? .down : .up)
        }
    }

    private static func performHapticFeedback() {
        if Preferences.trackpadHapticFeedbackEnabled {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
        }
    }
}
