import Cocoa
import Carbon.HIToolbox.Events

class CursorEvents {
    static func stopForRecovery() {
        shouldBeEnabled = false
        movement.reset(enabledSince: nil)
        if let moveTap { CFMachPortInvalidate(moveTap) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        moveTap = nil
        eventTap = nil
        leftPress = .passThrough
        middlePress = .passThrough
        inputSession = nil
    }

    private static var eventTap: CFMachPort?
    private static var moveTap: CFMachPort?
    static let movement = HoverMovement()
    private static var shouldBeEnabled: Bool?
    // A drag started outside AltTab has no local press. AppKit needs its release even if it ends on panel padding.
    private static var leftPress = PointerPress.passThrough
    private static var middlePress = PointerPress.passThrough
    private static var inputSession: UUID?

    static func toggle(_ enabled: Bool) {
        let session = enabled ? SwitcherSession.activeId : nil
        guard enabled != shouldBeEnabled || session != inputSession else { return }
        leftPress = .passThrough
        middlePress = .passThrough
        inputSession = session
        let changingTap = enabled != shouldBeEnabled
        shouldBeEnabled = enabled
        resetDeadzone()
        guard changingTap else { return }
        if let moveTap { CGEvent.tapEnable(tap: moveTap, enable: enabled) }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: enabled)
        }
    }

    static func reEnableTapIfNeeded() {
        _ = CGEvent.reEnableTapIfNeeded(moveTap, wanted: shouldBeEnabled == true)
        if CGEvent.reEnableTapIfNeeded(eventTap, wanted: shouldBeEnabled == true) {
            Logger.warning { "Mouse tap restored" }
        }
    }

    static func observe() {
        let eventMask = [CGEventType.leftMouseDown, CGEventType.leftMouseUp, CGEventType.rightMouseDown, CGEventType.rightMouseUp, CGEventType.otherMouseDown, CGEventType.otherMouseUp].reduce(CGEventMask(0), { $0 | (1 << $1.rawValue) })
        eventTap = CGEvent.createRequiredTap(.mouse, eventsOfInterest: eventMask, callback: handleEvent)
        guard eventTap != nil else { return }
        // Clicks can be swallowed. A passive movement tap lets WindowServer publish the pointer even while AppKit is drawing.
        moveTap = CGEvent.createRequiredTap(.movement, eventsOfInterest: NSEvent.EventTypeMask.mouseMoved.rawValue,
                                                   callback: handleMove)
        toggle(false)
    }

    // WindowServer may still report the previous pointer position at delivery. Use the event coordinates for hit tests.
    private static let handleEvent: CGEventTapCallBack = { _, type, cgEvent, _ in
        precondition(Thread.isMainThread)
        switch type {
            case .leftMouseDown: return handleLeftMouseDown(cgEvent)
            case .leftMouseUp: return handleLeftMouseUp(cgEvent)
            case .rightMouseDown, .rightMouseUp: return handleRightClick(cgEvent)
            case .otherMouseDown: return handleOtherMouseDown(cgEvent)
            case .otherMouseUp: return handleOtherMouseUp(cgEvent)
            case .tapDisabledByUserInput, .tapDisabledByTimeout:
                if shouldBeEnabled == true, let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
                return Unmanaged.passUnretained(cgEvent)
            default: return Unmanaged.passUnretained(cgEvent)
        }
    }

    private static func handleLeftMouseDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        leftPress = .passThrough
        let screenPoint = cgEvent.unflippedLocation
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        guard let session = SwitcherSession.activeId, !forwardClick(screenPoint, point) else { return Unmanaged.passUnretained(cgEvent) }
        leftPress = .background(session)
        guard isPointerInsideUi(point) else { return nil }
        let overlay = TilesView.thumbnailOverView
        if movement.takePending() != nil { overlay.updateHover(at: screenPoint) }
        let location = overlay.convert(point, from: nil)
        if let button = overlay.findButton(location), let window = overlay.controlledWindow {
            leftPress = .target(session, PressTarget(button, window))
        } else if let tile = overlay.findTarget(location), let window = tile.window_ {
            leftPress = .target(session, PressTarget(tile, window))
        }
        return nil
    }

    private static func forwardClick(_ screenPoint: CGPoint, _ point: CGPoint) -> Bool {
        SearchDiscoveryHint.shared.contains(screenPoint) || TilesView.hasMarkedText() || ContextMenuEvents.isMenuOpen || isPointerInsideSearchField(point)
    }

    private static func handleLeftMouseUp(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        let screenPoint = cgEvent.unflippedLocation
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        let overlay = TilesView.thumbnailOverView
        let outside = !isPointerInsideUi(point)
        let location = overlay.convert(point, from: nil)
        let button = outside ? nil : overlay.findButton(location)
        let tile = outside || button != nil ? nil : overlay.findTarget(location)
        let forward = forwardClick(screenPoint, point)
        let target: NSView? = button ?? tile
        switch leftPress.release(in: SwitcherSession.activeId, forwarding: forward, outside: outside,
                                 view: target, owner: button != nil ? overlay.controlledWindow : tile?.window_) {
        case .forward: return Unmanaged.passUnretained(cgEvent)
        case .ignore: break
        case .dismiss: App.hideUi()
        case .activate:
            if let button { overlay.perform(button) } else { tile?.focusBoundWindow() }
        }
        return nil
    }

    private static func handleRightClick(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen || isPointerInsideUi(TilesPanel.shared.convertPoint(fromScreen: cgEvent.unflippedLocation)) {
            return Unmanaged.passUnretained(cgEvent)
        }
        return nil
    }

    // Swallowing only the middle-button release leaves WindowServer believing the button is still pressed.
    private static func handleOtherMouseDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen { return Unmanaged.passUnretained(cgEvent) }
        guard cgEvent.getIntegerValueField(.mouseEventButtonNumber) == 2, let id = SwitcherSession.activeId else { return nil }
        middlePress = .background(id)
        if let tile = tileUnderMiddleButton(cgEvent), let window = tile.window_ {
            middlePress = .target(id, PressTarget(tile, window))
        }
        return nil
    }

    private static func handleOtherMouseUp(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen {
            middlePress = .passThrough
            return Unmanaged.passUnretained(cgEvent)
        }
        guard cgEvent.getIntegerValueField(.mouseEventButtonNumber) == 2 else { return nil }
        let tile = tileUnderMiddleButton(cgEvent)
        let release = middlePress.release(in: SwitcherSession.activeId, forwarding: false, outside: false, view: tile, owner: tile?.window_)
        if release == .activate, let window = tile?.window_ {
            window.isWindowlessApp ? window.application.quit() : window.close()
        }
        return nil
    }

    private static func tileUnderMiddleButton(_ event: CGEvent) -> TileView? {
        let screenPoint = event.unflippedLocation
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        guard isPointerInsideUi(point), !SearchDiscoveryHint.shared.contains(screenPoint) else { return nil }
        let overlay = TilesView.thumbnailOverView
        return overlay.findTarget(overlay.convert(point, from: nil))
    }

    private static let handleMove: CGEventTapCallBack = { _, type, event, _ in
        if type == .mouseMoved {
            if movement.record(event.unflippedLocation, at: event.timestamp) {
                DispatchQueue.main.async { applyPendingHover() }
            }
        } else {
            DispatchQueue.main.async { reEnableTapIfNeeded() }
        }
        return Unmanaged.passUnretained(event)
    }

    static func applyPendingHover() {
        precondition(Thread.isMainThread)
        guard let point = movement.takePending(), SwitcherSession.isActive else { return }
        TilesView.thumbnailOverView.updateHover(at: point)
    }

    static func resetDeadzone() {
        movement.reset(enabledSince: shouldBeEnabled == true ? DispatchTime.now().uptimeNanoseconds : nil)
    }

    private static func isPointerInsideUi(_ point: CGPoint) -> Bool {
        TilesPanel.shared.contentLayoutRect.contains(point)
    }

    private static func isPointerInsideSearchField(_ point: CGPoint) -> Bool {
        let searchField = TilesView.searchField
        if searchField.isHidden { return false }
        return searchField.bounds.contains(searchField.convert(point, from: nil))
    }

}
