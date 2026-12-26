import Cocoa
import Carbon.HIToolbox.Events

// NSPopover.show silently ignores an anchor whose window or visible rect is not ready.
class AnchoredPopover: NSPopover {
    #if DEBUG
    static var qaPositioningView: ((NSView) -> NSView)?
    #endif
    var takesKeyboardFocus = true
    var dismissesOnEscapeAndOutsideClick = false
    var acknowledgesUserDismissal = false
    var settleTimeout = StatusItemAnchor.settleTimeout
    var isWaitingForAnchor: Bool {
        guard let request else { return false }
        if case .visible = request.phase { return false }
        return true
    }

    private struct Target {
        let content: NSView
        weak var anchor: NSView?
        let anchorIsHidden: () -> Bool
        let canPresent: () -> Bool
        let deadline: DispatchTime
    }

    private final class Request {
        enum Phase {
            case waiting(Target)
            case scheduled(Target)
            case showing(acknowledged: Bool)
            case visible
        }

        var phase: Phase
        var onShown: (() -> Void)?

        init(_ target: Target, onShown: (() -> Void)?) {
            phase = .waiting(target)
            self.onShown = onShown
        }
    }

    private var request: Request?
    private var viewObservations = [NSKeyValueObservation]()
    private var windowObservations = [NSKeyValueObservation]()
    private var updateObserver: NSObjectProtocol?
    private var shownObserver: NSObjectProtocol?
    private var closedObserver: NSObjectProtocol?
    private var floatingAnchor: NSWindow?
    private var appearanceObservation: NSKeyValueObservation?
    private var dismissalMonitors = [Any]()

    func present(_ content: NSView, from item: NSStatusItem?, canPresent: @escaping () -> Bool = { true }, onShown: (() -> Void)? = nil) {
        present(content, from: item?.button, anchorIsHidden: { [weak item] in !(item?.isVisible ?? false) }, canPresent: canPresent, onShown: onShown)
    }

    func present(_ content: NSView, from anchor: NSView?, anchorIsHidden: @escaping () -> Bool = { false }, canPresent: @escaping () -> Bool = { true }, onShown: (() -> Void)? = nil) {
        if isShown { close() } else { cancelPresentation() }
        let target = Target(content: content, anchor: anchor, anchorIsHidden: anchorIsHidden,
            canPresent: canPresent, deadline: .now() + settleTimeout)
        let request = Request(target, onShown: onShown)
        self.request = request
        // NSPopover defaults to vibrant light even in a dark application.
        appearanceObservation = observeUI(NSApplication.shared, \.effectiveAppearance, initial: true) { [weak self] app in
            self?.appearance = app.effectiveAppearance
        }
        if let anchor { observe(anchor) }
        shownObserver = NotificationCenter.default.observeOnMain(NSPopover.didShowNotification, object: self) { [weak self, weak request] in
            guard let self, let request, self.request === request else { return }
            self.acknowledgePresentation()
        }
        closedObserver = NotificationCenter.default.observeOnMain(NSPopover.didCloseNotification, object: self) { [weak self, weak request] in
            guard let self, let request, self.request === request else { return }
            switch request.phase {
            case .waiting, .scheduled: return
            case .showing, .visible:
                self.cancelPresentation()
                self.contentViewController = nil
                self.floatingAnchor?.orderOut(nil)
            }
        }
        // A disabled menu bar item may never produce a layout event.
        DispatchQueue.main.asyncAfter(deadline: target.deadline) { [weak self, weak request] in
            guard let self, let request, self.request === request else { return }
            self.retryPresentation()
        }
        retryPresentation()
    }

    func acknowledgePresentation() {
        guard let request else { return }
        switch request.phase {
        case .waiting, .scheduled: return
        case .showing:
            // didShow may run inside show(), before AppKit has returned its result.
            request.phase = .showing(acknowledged: true)
        case .visible:
            let callback = request.onShown
            request.onShown = nil
            removeObserver(&shownObserver)
            callback?()
        }
    }

    func cancelPresentation() {
        request = nil
        appearanceObservation = nil
        dismissalMonitors.forEach { NSEvent.removeMonitor($0) }
        dismissalMonitors = []
        stopObservingAnchor()
        removeObserver(&shownObserver)
        removeObserver(&closedObserver)
    }

    func retryPresentation() {
        guard let request, case .waiting(let target) = request.phase else { return }
        request.phase = .scheduled(target)
        DispatchQueue.main.async { [weak self, weak request] in
            guard let self, let request, self.request === request,
                  case .scheduled(let target) = request.phase else { return }
            self.attempt(request, target)
        }
    }

    private func attempt(_ current: Request, _ target: Target) {
        let eligible = target.canPresent()
        guard request === current else { return }
        guard eligible else { cancelPresentation(); return }
        let expired = DispatchTime.now() >= target.deadline
        let anchor = target.anchor
        let status = anchor.map { readiness(of: $0, isHidden: target.anchorIsHidden(), deadlinePassed: expired) } ?? .unavailable
        guard request === current else { return }
        guard status != .settling else { current.phase = .waiting(target); return }
        let controller = NSViewController()
        controller.view = target.content
        guard request === current else { return }
        contentViewController = controller
        guard request === current else { return }
        if status == .ready, let anchor {
            current.phase = .showing(acknowledged: false)
            let accepted = showImmediately(from: anchor)
            guard request === current else { return }
            if accepted { finishShowing(current); return }
            guard expired else {
                current.phase = .waiting(target)
                contentViewController = nil
                return
            }
        }
        current.phase = .showing(acknowledged: false)
        let accepted = showUnanchored()
        guard request === current else { return }
        guard accepted else { close(); return }
        finishShowing(current)
    }

    private func finishShowing(_ current: Request) {
        guard case .showing(let acknowledged) = current.phase else { return }
        current.phase = .visible
        stopObservingAnchor()
        monitorDismissalEvents()
        if acknowledged { acknowledgePresentation() }
    }

    private func monitorDismissalEvents() {
        guard dismissesOnEscapeAndOutsideClick else { return }
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        // Nonactivating popovers need dismissal events while another app is active, including with a floating anchor.
        dismissalMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] in
                self?.handleDismissalEvent($0, isGlobal: true)
            },
            NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] in
                self?.handleDismissalEvent($0)
                return $0
            },
        ].compactMap { $0 }
    }

    func handleDismissalEvent(_ event: NSEvent, isGlobal: Bool = false) {
        guard dismissesOnEscapeAndOutsideClick, isShown else { return }
        switch event.type {
        case .keyDown:
            guard event.keyCode == kVK_Escape else { return }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if !isGlobal, let window = contentViewController?.view.window, event.window === window { return }
        default: return
        }
        dismissByUser()
    }

    func dismissByUser() {
        let current = request
        if acknowledgesUserDismissal && isShown { acknowledgePresentation() }
        if request === current { close() }
    }

    func readiness(of anchor: NSView, isHidden: Bool, deadlinePassed: Bool) -> StatusItemAnchor.Readiness {
        let window = anchor.window
        return StatusItemAnchor.readiness(isHidden: isHidden, windowVisible: window?.isVisible ?? false,
            windowFrame: window?.frame ?? .zero, bounds: anchor.bounds, visibleRect: anchor.visibleRect,
            screens: NSScreen.screens.map { StatusItemAnchor.Screen($0) }, deadlinePassed: deadlinePassed)
    }

    func showImmediately(from anchor: NSView) -> Bool {
        floatingAnchor?.orderOut(nil)
        #if DEBUG
        let anchor = Self.qaPositioningView?(anchor) ?? anchor
        #endif
        return display(relativeTo: anchor, hidingArrow: false)
    }

    // On macOS 27 the private shouldHideAnchor hides the arrow pointing at an invisible window.
    func showUnanchored() -> Bool {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return false }
        let window = floatingAnchor ?? Self.makeFloatingAnchor()
        floatingAnchor = window
        window.setFrameOrigin(NSPoint(x: screen.frame.midX, y: screen.visibleFrame.maxY - 1))
        guard let view = window.contentView else { return false }
        window.orderFrontRegardless()
        return display(relativeTo: view, hidingArrow: true)
    }

    private func display(relativeTo view: NSView, hidingArrow: Bool) -> Bool {
        guard let current = request, case .showing = current.phase else { return false }
        if responds(to: NSSelectorFromString("setShouldHideAnchor:")) { setValue(hidingArrow, forKey: "shouldHideAnchor") }
        if takesKeyboardFocus { NSApp.activate(ignoringOtherApps: true) }
        guard request === current else { return false }
        show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        guard request === current else { return false }
        if isShown, let window = contentViewController?.view.window {
            if behavior == .applicationDefined { window.hidesOnDeactivate = false }
            if takesKeyboardFocus { window.makeKey() }
        }
        return isShown
    }

    private static func makeFloatingAnchor() -> NSWindow {
        let window = SwitcherDecorationWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }

    override func close() {
        cancelPresentation()
        // performClose can refuse dismissal while a child window is open.
        let animated = animates
        animates = false
        super.close()
        animates = animated
        contentViewController = nil
        floatingAnchor?.orderOut(nil)
    }

    private func observe(_ anchor: NSView) {
        viewObservations = [
            observeUI(anchor, \.frame) { [weak self] _ in self?.retryPresentation() },
            observeUI(anchor, \.bounds) { [weak self] _ in self?.retryPresentation() },
            observeUI(anchor, \.window) { [weak self] anchor in
                self?.observeWindow(of: anchor)
                self?.retryPresentation()
            },
        ]
        observeWindow(of: anchor)
        updateObserver = NotificationCenter.default.observeOnMain(NSApplication.didUpdateNotification, object: nil) { [weak self] in
            self?.retryPresentation()
        }
    }

    private func observeWindow(of anchor: NSView) {
        windowObservations = []
        guard let window = anchor.window else { return }
        windowObservations = [
            observeUI(window, \.frame) { [weak self] _ in self?.retryPresentation() },
            observeUI(window, \.isVisible) { [weak self] _ in self?.retryPresentation() },
        ]
    }

    private func stopObservingAnchor() {
        viewObservations = []
        windowObservations = []
        removeObserver(&updateObserver)
    }

    private func removeObserver(_ observer: inout NSObjectProtocol?) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    deinit {
        deliverOnMain { [dismissalMonitors, updateObserver, shownObserver, closedObserver, floatingAnchor] in
            dismissalMonitors.forEach { NSEvent.removeMonitor($0) }
            for observer in [updateObserver, shownObserver, closedObserver].compactMap({ $0 }) {
                NotificationCenter.default.removeObserver(observer)
            }
            floatingAnchor?.orderOut(nil)
        }
    }
}

// macOS 27 parks new items at (0, -33) for 50–300 ms. Items hidden by the notch can stay
// there while still reporting themselves visible. Disabling an item in Settings during use
// can leave a valid frame indistinguishable from the last visible one.
enum StatusItemAnchor {
    static let settleTimeout = TimeInterval(1)

    enum Readiness: Equatable {
        case ready
        case settling
        case unavailable
    }

    struct Screen {
        let frame: CGRect
        let notch: CGRect?

        init(frame: CGRect, notch: CGRect? = nil) {
            self.frame = frame
            self.notch = notch
        }

        init(_ screen: NSScreen) {
            frame = screen.frame
            guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, right.minX > left.maxX else {
                notch = nil
                return
            }
            notch = CGRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
        }
    }

    static func readiness(isHidden: Bool, windowVisible: Bool, windowFrame: CGRect, bounds: CGRect, visibleRect: CGRect,
                          screens: [Screen], deadlinePassed: Bool) -> Readiness {
        if isHidden { return .unavailable }
        if windowVisible && windowFrame.isUsableWindowFrame && bounds.isUsableWindowFrame
            && visibleRect.isUsableWindowFrame && !bounds.intersection(visibleRect).isEmpty
            && screens.contains(where: { isInMenuBar(windowFrame, $0) }) {
            return .ready
        }
        return deadlinePassed ? .unavailable : .settling
    }

    private static func isInMenuBar(_ frame: CGRect, _ screen: Screen) -> Bool {
        screen.frame.isUsableWindowFrame && screen.frame.contains(frame) && frame.maxY >= screen.frame.maxY - 1
            && (screen.notch.map { frame.intersection($0).isEmpty } ?? true)
    }
}
