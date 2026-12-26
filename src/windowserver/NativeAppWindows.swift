import Cocoa

enum NativeAppWindows {
    static let source = NativeWindowSource(update: update, remove: remove, keyChanged: { wid in
        guard let window = Windows.byWindowId[wid], window.trackingSource == .native else { return }
        window.application.focusedWindow = window
        TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: getpid(), wid: wid, viaActivationRead: false))
    })

    @discardableResult
    static func synchronize(_ wid: CGWindowID) -> Window? {
        let previous = Windows.byWindowId[wid]
        let bound = previous?.nativeWindow
        guard let window = (bound?.windowNumber == Int(wid) ? bound : nil) ?? NSApp.window(withWindowNumber: Int(wid)) else {
            if let previous, previous.trackingSource == .native { Windows.removeWindows([previous], true) }
            return nil
        }
        source.synchronize(window)
        guard let model = Windows.byWindowId[wid], model.nativeWindow === window else { return nil }
        return model
    }

    private static func update(_ window: NSWindow, _ snapshot: NativeWindowSnapshot) {
        let wid = snapshot.wid
        if let old = Windows.byWindowId[wid], old.nativeWindow !== window {
            Windows.removeWindows([old], true)
        }
        let existing = Windows.byWindowId[wid]
        guard let app = existing?.application ?? Applications.findOrCreate(getpid()) else { return }
        let title = WindowTitle.singleLine(snapshot.title.isEmpty ? (app.localizedName ?? App.name) : snapshot.title)
        let state = WsWindowSnapshot(wid: wid, position: snapshot.frame.origin, size: snapshot.frame.size,
            isFullscreen: snapshot.fullscreen, isVisible: snapshot.orderedIn,
            isMinimized: snapshot.minimized, alpha: snapshot.alpha)
        let model = existing ?? Window(app, .native(window), title: title, snapshot: state)
        let sizeChanged = model.size != snapshot.frame.size
        let changed = sizeChanged || model.position != snapshot.frame.origin || model.title != title ||
            model.isFullscreen != snapshot.fullscreen || model.isMinimized != snapshot.minimized ||
            model.isMainWindow != snapshot.main || model.isOrderedIn != snapshot.orderedIn || model.alpha != snapshot.alpha
        guard existing == nil || changed else { return }
        if existing != nil { model.updateDescription(title, snapshot: state) }
        model.acceptNativeState(isMain: snapshot.main, orderedIn: snapshot.orderedIn)
        if existing == nil {
            guard Windows.appendWindow(model) else { return }
            let presence = WindowDiscovery.Presence(orderedIn: snapshot.orderedIn, spaces: .unavailable)
            TrackedWindowStateBridge.dispatch(.discoveryLanded(wid: wid, .admitted(.inserted, presence, .standalone)))
            Windows.reseedZOrderDuringStartup()
        } else if SwitcherSession.isActive {
            App.refreshOpenUiAfterExternalEvent(sizeChanged ? [model] : [])
        }
    }

    private static func remove(_ window: NSWindow, _ wid: CGWindowID) {
        guard let model = Windows.byWindowId[wid], model.nativeWindow === window else { return }
        Windows.removeWindows([model], true)
    }
}
