import Cocoa
import Carbon.HIToolbox.Events

class CursorEvents {
    static func stopForRecovery() {
        shouldBeEnabled = false
        movement.reset(enabledSince: nil)
        if let moveTap { CFMachPortInvalidate(moveTap) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
    }

    private static var eventTap: CFMachPort!
    private static var moveTap: CFMachPort?
    static let movement = HoverMovement()
    private static var shouldBeEnabled: Bool!
    private static var mouseDownTarget: NSView?
    private static weak var mouseDownWindow: Window?
    private static var mouseDownInsideSearchField = false
    private static var rightMouseDownWasHandled = false
    private static weak var rightMouseDownWindow: Window?
    private static var searchHintClick = SearchDiscoveryPolicy.Click()
    /// true once the tap has observed a leftMouseDown since the switcher showed (reset per gesture and on
    /// each show). A drag from another app started before the switcher showed, so its down was never seen —
    /// that is how `handleLeftMouseUp` recognizes a drop's up and yields it (see `DragAndDropResolver`).
    private static var sawLeftMouseDown = false

    static func toggle(_ enabled: Bool) {
        guard enabled != shouldBeEnabled else { return }
        shouldBeEnabled = enabled
        resetDeadzone()
        if let moveTap { CGEvent.tapEnable(tap: moveTap, enable: enabled) }
        if enabled {
            rightMouseDownWasHandled = false
            sawLeftMouseDown = false // fresh session: a drag in flight when we show has no down we saw
            searchHintClick = SearchDiscoveryPolicy.Click()
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: enabled)
        }
    }

    static func reEnableTapIfNeeded() {
        _ = CGEvent.reEnableTapIfNeeded(moveTap, wanted: shouldBeEnabled)
        if CGEvent.reEnableTapIfNeeded(eventTap, wanted: shouldBeEnabled) {
            Logger.warning { "" }
        }
    }

    static func observe() {
        let eventMask = [CGEventType.leftMouseDown, CGEventType.leftMouseUp, CGEventType.rightMouseDown, CGEventType.rightMouseUp, CGEventType.otherMouseDown, CGEventType.otherMouseUp].reduce(CGEventMask(0), { $0 | (1 << $1.rawValue) })
        eventTap = CGEvent.createRequiredTap(control: "mouse",
            tap: .cgSessionEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: handleEvent,
            runLoop: CFRunLoopGetMain())
        guard eventTap != nil else { return }
        // Clicks can be swallowed. A passive movement tap lets WindowServer publish the pointer even while AppKit is drawing.
        moveTap = CGEvent.createRequiredTap(control: "mouse", tap: .cgSessionEventTap, options: .listenOnly,
            eventsOfInterest: NSEvent.EventTypeMask.mouseMoved.rawValue, callback: handleMove,
            runLoop: BackgroundWork.keyboardAndMouseAndTrackpadEventsThread.runLoop)
        toggle(false)
    }

    // WindowServer can still publish the previous pointer position while delivering a new event.
    // Use the event's AppKit screen coordinates for every hit test in that gesture.
    private static let handleEvent: CGEventTapCallBack = { _, type, cgEvent, _ in
        switch type {
            case .leftMouseDown: return handleLeftMouseDown(cgEvent)
            case .leftMouseUp: return handleLeftMouseUp(cgEvent)
            case .rightMouseDown: return handleRightMouseDown(cgEvent)
            case .rightMouseUp: return handleRightMouseUp(cgEvent)
            case .otherMouseDown: return handleOtherMouseDown(cgEvent)
            case .otherMouseUp: return handleOtherMouseUp(cgEvent)
            case .tapDisabledByUserInput, .tapDisabledByTimeout:
                if shouldBeEnabled { CGEvent.tapEnable(tap: eventTap!, enable: true) }
                return Unmanaged.passUnretained(cgEvent)
            default: return Unmanaged.passUnretained(cgEvent)
        }
    }

    private static func handleLeftMouseDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        sawLeftMouseDown = true // this gesture's down is ours; its up is a click, not a foreign drop
        let screenPoint = cgEvent.unflippedLocation
        mouseDownTarget = nil
        mouseDownWindow = nil
        if searchHintClick.begin(inside: SearchDiscoveryHint.shared.contains(screenPoint)) {
            mouseDownInsideSearchField = false
            return Unmanaged.passUnretained(cgEvent)
        }
        if TilesView.hasMarkedText() || ContextMenuEvents.isMenuOpen { return Unmanaged.passUnretained(cgEvent) }
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        if isPointerInsideSearchField(point) {
            mouseDownInsideSearchField = true
            return Unmanaged.passUnretained(cgEvent)
        }
        mouseDownInsideSearchField = false
        guard isPointerInsideUi(point) else { return nil }
        let overlay = TilesView.thumbnailOverView
        let location = overlay.convert(point, from: nil)
        if movement.takePending() != nil { overlay.updateHover(at: screenPoint) }
        let button = overlay.findButton(location)
        mouseDownTarget = button ?? overlay.findTarget(location)
        mouseDownWindow = button?.window_ ?? (mouseDownTarget as? TileView)?.window_
        return nil
    }

    private static func handleLeftMouseUp(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        let sawDown = sawLeftMouseDown
        sawLeftMouseDown = false
        let screenPoint = cgEvent.unflippedLocation
        if searchHintClick.end(inside: SearchDiscoveryHint.shared.contains(screenPoint)) {
            mouseDownTarget = nil
            return Unmanaged.passUnretained(cgEvent)
        }
        // a drag from another app ends with a leftMouseUp whose matching down we never saw (it happened
        // before the switcher showed). Don't swallow it, or the drop never concludes and the file stays
        // stuck on the cursor — whether released on a tile, the padding around the tiles, or outside the
        // panel. Let AppKit / the source app conclude the drop (see DragAndDropResolver).
        if DragAndDropResolver.passesThroughMouseUp(mouseDownWasSeen: sawDown) {
            return Unmanaged.passUnretained(cgEvent)
        }
        if TilesView.hasMarkedText() || ContextMenuEvents.isMenuOpen { return Unmanaged.passUnretained(cgEvent) }
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        if mouseDownInsideSearchField || isPointerInsideSearchField(point) {
            mouseDownInsideSearchField = false
            return Unmanaged.passUnretained(cgEvent)
        }
        guard isPointerInsideUi(point) else {
            if mouseDownTarget == nil { App.hideUi() }
            mouseDownTarget = nil
            return nil
        }
        let downTarget = mouseDownTarget
        mouseDownTarget = nil
        let overlay = TilesView.thumbnailOverView
        let location = overlay.convert(point, from: nil)
        if let button = overlay.findButton(location), button === downTarget, button.window_ === mouseDownWindow {
            button.onClick()
            return nil
        }
        if let target = overlay.findTarget(location), target === downTarget, target.window_ === mouseDownWindow {
            target.focusBoundWindow()
            return nil
        }
        return nil
    }

    /// a right-click on a tile hides its window from the switcher; around the tiles, it brings hidden windows back
    private static func handleRightMouseDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        rightMouseDownWasHandled = canHandleRightClick(cgEvent)
        rightMouseDownWindow = rightMouseDownWasHandled ? windowUnderPointer(cgEvent) : nil
        return rightMouseDownWasHandled ? nil : passRightClickInsideUi(cgEvent)
    }

    /// must stay symmetric with `handleRightMouseDown`, wherever the pointer is by then
    private static func handleRightMouseUp(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        guard rightMouseDownWasHandled else { return passRightClickInsideUi(cgEvent) }
        rightMouseDownWasHandled = false
        let window = windowUnderPointer(cgEvent)
        guard canHandleRightClick(cgEvent), window === rightMouseDownWindow else { return nil }
        if let window { Windows.hideFromSwitcher(window) } else { Windows.showUserHidden() }
        return nil
    }

    private static func canHandleRightClick(_ cgEvent: CGEvent) -> Bool {
        let screenPoint = cgEvent.unflippedLocation
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        return SwitcherSession.isActive && !ContextMenuEvents.isMenuOpen && !TilesView.hasMarkedText() && isPointerInsideUi(point)
            && !isPointerInsideSearchField(point) && !SearchDiscoveryHint.shared.contains(screenPoint)
    }

    private static func windowUnderPointer(_ cgEvent: CGEvent) -> Window? {
        let overlay = TilesView.thumbnailOverView
        let point = TilesPanel.shared.convertPoint(fromScreen: cgEvent.unflippedLocation)
        let location = overlay.convert(point, from: nil)
        // Tiles scrolled out of view still have a frame, which can extend under the panel's padding.
        guard let scrollView = overlay.scrollView, scrollView.documentVisibleRect.contains(location) else { return nil }
        return overlay.findTarget(location)?.window_
    }

    private static func passRightClickInsideUi(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen || isPointerInsideUi(TilesPanel.shared.convertPoint(fromScreen: cgEvent.unflippedLocation)) {
            return Unmanaged.passUnretained(cgEvent)
        }
        return nil
    }

    /// must stay symmetric with `handleOtherMouseUp`: we always swallow the up (it's our close-window click),
    /// so letting the down through would leave WindowServer thinking the button is still held
    private static func handleOtherMouseDown(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen { return Unmanaged.passUnretained(cgEvent) }
        return nil
    }

    private static func handleOtherMouseUp(_ cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if ContextMenuEvents.isMenuOpen { return Unmanaged.passUnretained(cgEvent) }
        let screenPoint = cgEvent.unflippedLocation
        let point = TilesPanel.shared.convertPoint(fromScreen: screenPoint)
        let overlay = TilesView.thumbnailOverView
        if isPointerInsideUi(point), !SearchDiscoveryHint.shared.contains(screenPoint),
           cgEvent.getIntegerValueField(.mouseEventButtonNumber) == 2,
           let target = overlay.findTarget(overlay.convert(point, from: nil)),
           let window = target.window_ {
            window.isWindowlessApp ? window.application.quit() : window.close()
        }
        return nil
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
        // Outside search mode the field is detached, and would convert the point as if it sat at the panel's corner.
        guard searchField.superview != nil, !searchField.isHidden else { return false }
        return searchField.bounds.contains(searchField.convert(point, from: nil))
    }

}
