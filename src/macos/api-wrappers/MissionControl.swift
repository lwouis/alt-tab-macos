import Cocoa

// On macOS 27 (26A428) the Dock accepts AXExpose subscriptions but sends no events.
// The WindowManager overlay is independent of those notifications. macOS 12 still needs the Dock.
enum MissionControl {
    private static let observation = Locked(MissionControlObservation())

    static func state() -> MissionControlState {
        let cached = observation.withLock { state in
            state.needsLook(at: ProcessInfo.processInfo.systemUptime) ? nil : state.state
        }
        return cached ?? look()
    }

    static func selectionSnapshot() -> (episode: UInt64, isVisible: Bool) {
        observation.withLock { $0.selection }
    }

    static func setState(_ state: MissionControlState) {
        publish(observation.withLock { $0.announce(state) })
    }

    static func surfacesChanged() {
        guard observation.withLock({ $0.surfacesChanged() }) else { return }
        // An overlay was created 17 ms before becoming visible. Let the rest of the gesture's surfaces settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            CGSCallScheduler.run { _ = look(scheduled: true) }
        }
    }

    private static func publish(_ change: MissionControlObservation.Change?) {
        guard let change else { return }
        Logger.info { change.message }
        if change.endedOverview { DispatchQueue.main.async { AttentionEngine.windowOverviewEnded() } }
    }

    private static func look(scheduled: Bool = false) -> MissionControlState {
        let ticket = observation.withLock { $0.beginLook(scheduled: scheduled) }
        let overlay = overlayState()
        let (state, change) = observation.withLock { observation in
            let change = observation.finish(ticket, overlay, now: ProcessInfo.processInfo.systemUptime)
            return (observation.state, change)
        }
        publish(change)
        return state
    }

    private static func overlayState() -> MissionControlState? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [CGWindow] else { return nil }
        let surfaces = windows.lazy.map { window in
            MissionControlOverlay.Surface(ownerName: window.ownerName(), layer: window.layer(), bounds: window.bounds())
        }
        return MissionControlOverlay.gesture(surfaces, screenSizes: displaySizes())
    }

    // CoreGraphics stays in the same point space as kCGWindowBounds and can be called off the main thread.
    private static func displaySizes() -> [CGSize] {
        var count = UInt32(0)
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0).size }
    }
}
