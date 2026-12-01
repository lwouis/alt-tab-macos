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
        let model = existing ?? Window(nil, app, wid, title, snapshot.fullscreen, snapshot.minimized,
            snapshot.frame.origin, snapshot.frame.size, .native)
        let sizeChanged = model.size != snapshot.frame.size
        let changed = sizeChanged || model.position != snapshot.frame.origin || model.title != title ||
            model.isFullscreen != snapshot.fullscreen || model.isMinimized != snapshot.minimized ||
            model.isMainWindow != snapshot.main || model.isOrderedIn != snapshot.orderedIn || model.alpha != snapshot.alpha
        guard existing == nil || changed else { return }
        model.nativeWindow = window
        model.updateDescription(title, snapshot.frame.size, snapshot.frame.origin, snapshot.fullscreen, snapshot.minimized)
        model.isMainWindow = snapshot.main
        model.isOrderedIn = snapshot.orderedIn
        model.alpha = snapshot.alpha
        if existing == nil {
            Windows.appendWindow(model)
            TrackedWindowStateBridge.dispatch(.discoveryLanded(wid: wid, accepted: true, newlyTracked: true,
                adoptedAsInactiveTab: false, spaceMembership: .unavailable, isOrderedIn: snapshot.orderedIn, tabGroup: .standalone))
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
