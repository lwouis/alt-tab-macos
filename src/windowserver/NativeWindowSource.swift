import Cocoa

/// AppKit uses bottom-left global coordinates. The switcher and WindowServer use the top-left of the
/// primary display, including for a window on a display above, below, or to the left of it.
struct NativeWindowSnapshot: Equatable {
    let wid: CGWindowID
    let title: String
    let frame: CGRect
    let minimized: Bool
    let fullscreen: Bool
    let main: Bool
    let orderedIn: Bool
    let alpha: Float

    static func topLeftFrame(_ frame: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryTop - frame.maxY, width: frame.width, height: frame.height)
    }
}

/// All entrances run on main. The sink owns the catalogue. Weak pending objects let a close cancel an
/// update even when AppKit releases the window before the next run-loop turn.
final class NativeWindowSource: NSObject {
    private final class Observed {
        let wid: CGWindowID
        let title: NSKeyValueObservation

        init(_ wid: CGWindowID, _ title: NSKeyValueObservation) {
            self.wid = wid
            self.title = title
        }
    }
    private let observed = NSMapTable<NSWindow, Observed>.weakToStrongObjects()
    private let pending = NSHashTable<NSWindow>.weakObjects()
    private let closed = NSHashTable<NSWindow>.weakObjects()
    private var scheduled = false
    private var keyPending = false
    private var lastKey: CGWindowID?
    private var hiding = false
    private(set) var started = false
    private let update: (NSWindow, NativeWindowSnapshot) -> Void
    private let remove: (NSWindow, CGWindowID) -> Void
    private let keyChanged: (CGWindowID) -> Void

    init(update: @escaping (NSWindow, NativeWindowSnapshot) -> Void, remove: @escaping (NSWindow, CGWindowID) -> Void,
         keyChanged: @escaping (CGWindowID) -> Void) {
        self.update = update
        self.remove = remove
        self.keyChanged = keyChanged
    }

    func start(center: NotificationCenter = .default, existing: [NSWindow] = NSApp.windows) {
        guard !started else { return }
        started = true
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didEndSheetNotification] {
            center.addObserver(self, selector: #selector(changed), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(willHide), name: NSApplication.willHideNotification, object: nil)
        center.addObserver(self, selector: #selector(didUnhide), name: NSApplication.didUnhideNotification, object: nil)
        hiding = NSApp.isHidden
        for window in existing where window.isVisible || window.isMiniaturized { synchronize(window) }
        publishKey()
    }

    static func destination(for window: NSWindow?) -> NSWindow? {
        guard let window, !(window is SwitcherAuxiliarySurface) else { return nil }
        if let parent = window.sheetParent { return destination(for: parent) }
        guard window.parent == nil, !window.isSheet, !LocalWindowTracking.isTransient(window) else { return nil }
        return window
    }

    @objc private func changed(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        enqueue(window)
    }

    @objc private func displayChanged(_ note: Notification) {
        for window in NSApp.windows { enqueue(window) }
    }

    @objc private func willHide(_ note: Notification) { hiding = true }

    @objc private func didUnhide(_ note: Notification) {
        hiding = false
        for window in observed.keyEnumerator().allObjects.compactMap({ $0 as? NSWindow }) { enqueue(window) }
    }

    @objc private func becameKey(_ note: Notification) {
        guard let window = Self.destination(for: note.object as? NSWindow) else { lastKey = nil; return }
        keyPending = true
        closed.remove(window)
        enqueue(window)
    }

    @objc private func willClose(_ note: Notification) {
        guard let window = note.object as? NSWindow,
              observed.object(forKey: window) != nil || Self.destination(for: window) === window else { return }
        pending.remove(window)
        closed.add(window)
        forget(window)
    }

    func enqueue(_ window: NSWindow) {
        guard started, !closed.contains(window), observed.object(forKey: window) != nil || Self.destination(for: window) === window else { return }
        pending.add(window)
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    private func drain() {
        scheduled = false
        let batch = pending.allObjects
        pending.removeAllObjects()
        for window in batch { synchronize(window) }
        if keyPending {
            keyPending = false
            publishKey()
        }
    }

    func orderedIn(_ window: NSWindow) {
        guard started, Self.destination(for: window) === window, window.isVisible else { return }
        closed.remove(window)
        enqueue(window)
    }

    func focusedWid() -> CGWindowID? {
        guard started, let root = Self.destination(for: NSApp.keyWindow), !closed.contains(root),
              let binding = observed.object(forKey: root) else { return nil }
        return binding.wid
    }

    private func publishKey() {
        let wid = focusedWid()
        guard wid != lastKey else { return }
        lastKey = wid
        if let wid { keyChanged(wid) }
    }

    func synchronize(_ window: NSWindow) {
        guard started, !closed.contains(window) else { return }
        let previous = observed.object(forKey: window)
        guard Self.destination(for: window) === window,
              window.isVisible || window.isMiniaturized || (previous != nil && hiding),
              window.level == .normal || (window.level.rawValue > NSWindow.Level.normal.rawValue &&
                  (window.isMainWindow || window.styleMask.contains(.fullScreen))),
              let wid = CGWindowID(exactly: window.windowNumber),
              wid != 0 else { forget(window); return }
        guard let primaryTop = NSScreen.screens.first?.frame.maxY else { return }
        if previous?.wid != wid {
            forget(window)
            let observation = window.observe(\.title, options: [.new]) { [weak self] window, _ in self?.enqueue(window) }
            observed.setObject(Observed(wid, observation), forKey: window)
        }
        let snapshot = NativeWindowSnapshot(wid: wid, title: window.title,
            frame: NativeWindowSnapshot.topLeftFrame(window.frame, primaryTop: primaryTop),
            minimized: window.isMiniaturized, fullscreen: window.styleMask.contains(.fullScreen),
            main: window.isMainWindow, orderedIn: window.isVisible && !window.isMiniaturized, alpha: Float(window.alphaValue))
        update(window, snapshot)
    }

    private func forget(_ window: NSWindow) {
        guard let old = observed.object(forKey: window) else { return }
        observed.removeObject(forKey: window)
        old.title.invalidate()
        if lastKey == old.wid { lastKey = nil }
        remove(window, old.wid)
    }
}
