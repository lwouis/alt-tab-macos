import Cocoa

enum Screens {
    private(set) static var all = [ScreenUuid: NSScreen]()

    static func refresh() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        all.removeAll(keepingCapacity: true)
        NSScreen.clearDisplayCaches()
        for screen in screens {
            guard let uuid = screen.cachedUuid() else { continue }
            all[uuid] = screen
        }
    }
}

extension NSScreen {
    private(set) static var preferred = NSScreen.screens.first
    private static var displayCache = [ObjectIdentifier: DisplayMeasurements]()
    private static var uuidCache = [ObjectIdentifier: ScreenUuid]()

    // macOS may announce a display change while its screen list is empty. Keep the last usable screen.
    static func updatePreferred() {
        if let screen = detectPreferred() ?? NSScreen.screens.first {
            preferred = screen
        }
    }

    private static func detectPreferred() -> NSScreen? {
        switch Preferences.showOnScreen {
            case .includingMouse: return withMouse()
            case .active: return NSScreen.active()
            case .includingMenubar: return NSScreen.screens.first
        }
    }

    // Full-screen apps and shared Spaces can make .main report the primary screen instead of the active one.
    static func active() -> NSScreen? {
        guard case .window(let identity) = AttentionEngine.currentUserContext,
              let focused = Windows.byWindowId[identity.wid], focused.application.process == identity.process,
              let screenId = focused.screenId else { return withActiveMenubar() }
        // Refreshing display membership here makes the shortcut wait on WindowServer (#5721).
        return Screens.all[screenId] ?? withActiveMenubar()
    }

    static func withActiveMenubar() -> NSScreen? {
        let screens = NSScreen.screens
        guard screens.count > 1 else { return screens.first }
        guard let activeMenubarUuid = CGSCopyActiveMenuBarDisplayIdentifier(CGS_CONNECTION) else { return nil }
        return screens.first { activeMenubarUuid == $0.cachedUuid() }
    }

    static func withMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) }
    }

    func number() -> CGDirectDisplayID? {
        return deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    func uuid() -> ScreenUuid? {
        guard let screenNumber = number(),
        // these APIs implicitly unwrap their return values, but it can actually be nil thus we check
        let screenUuid = CGDisplayCreateUUIDFromDisplayID(screenNumber),
        let uuid = CFUUIDCreateString(nil, screenUuid.takeRetainedValue()) else { return nil }
        return uuid
    }

    static func clearDisplayCaches() {
        displayCache.removeAll(keepingCapacity: true)
        uuidCache.removeAll(keepingCapacity: true)
    }

    func cachedUuid() -> ScreenUuid? {
        let key = ObjectIdentifier(self)
        if let uuid = NSScreen.uuidCache[key] { return uuid }
        guard let uuid = uuid() else { return nil }
        NSScreen.uuidCache[key] = uuid
        return uuid
    }

    func measurements() -> DisplayMeasurements? {
        let key = ObjectIdentifier(self)
        if let display = NSScreen.displayCache[key] { return display }
        let display = DisplayMeasurements(size: frame.size, millimeters: number().map(CGDisplayScreenSize))
        NSScreen.displayCache[key] = display
        return display
    }

    func repositionPanel(_ window: NSWindow) {
        window.centerInVisibleFrame(visibleFrame)
    }
}

typealias ScreenUuid = CFString
