import Cocoa
import ApplicationServices.HIServices.AXUIElement

@dynamicMemberLookup
class Application: NSObject {
    // kvObservers should be listed first, so it gets deinit'ed first; otherwise it can crash
    var kvObservers: [NSKeyValueObservation]?
    /// Canonical data record this application exposes to the switcher's logic kernels (see
    /// `ApplicationState`). The subscript below forwards `app.pid` / `app.bundleIdentifier` /
    /// `app.localizedName` / `app.isHidden` through here, so call sites read/write `state`'s
    /// fields by their original names without per-property boilerplate on this class.
    var state: ApplicationState
    var runningApplication: NSRunningApplication
    var axUiElement: AXUIElement?
    var inactiveTabScans: InactiveTabScanQueue
    var bundleURL: URL?
    var executableURL: URL?
    var icon: CGImage?
    /// Pixel width of the representation `NSImage` handed us for `icon`. When it is below the
    /// requested source width, `appIconWithoutPadding` had to upscale, and the tile looks soft.
    /// Reported in the debug profile: it is the only way to tell a blurry icon caused by a
    /// low-res source apart from one caused by an undersized `maxPossibleAppIconSize`.
    var iconSourcePixels: Int?
    private var pendingIconGeneration: UInt64?
    var dockLabel: String?
    /// Mirrors of the two `NSRunningApplication` properties this class reads repeatedly. Reading either one
    /// off `runningApplication` triggers a full LaunchServices dynamic-property refresh, and
    /// `canShowWindowlessPlaceholder` reads three of them per call. Both are KVO-compliant, so the observers
    /// below keep these exact instead of re-fetching. Seeded before `ensureAxUiElement()`, which reads
    /// `activationPolicy` during `init`.
    private(set) var activationPolicy: NSApplication.ActivationPolicy
    private(set) var isTerminated: Bool
    var focusedWindow: Window? = nil
    /// A window can replace the app tile without taking focus. Keep the tile's time until it returns.
    private var replacedWindowlessFocusTime: TimeInterval = 0
    var alreadyRequestedToQuit = false
    /// The tracking pipeline's identity for this process, so a late teardown cannot hit a replacement that
    /// reused the pid (`AxObserverRegistry.processExited`).
    var trackingGeneration: UInt64 = 0
    var debugId: String

    /// Forwards every `ApplicationState` field by name — `app.pid` resolves to `state.pid`,
    /// `app.isHidden = true` writes through. Replaces a stack of one-per-field computed properties.
    subscript<T>(dynamicMember keyPath: WritableKeyPath<ApplicationState, T>) -> T {
        get { state[keyPath: keyPath] }
        set { state[keyPath: keyPath] = newValue }
    }

    private static let appIconPadding: CGFloat = {
        // Tahoe redesigned app icons. Keeping their rounded look, and reducing their size; we trim that padding
        if #available(macOS 26.0, *) {
            return 84
        }
        // Big Sur redesigned app icons. A big change from square icons to rounded icons, and reducing their size; we trim that padding
        return 24
    }()

    /// Converting NSImage to CGImage may seem simple, but it's actually very tricky. Lots of time has been put to make it work robustly
    /// The RunningApplication.icon can have store bitmaps or vectors. We have to rasterize into pixels. This is not easy as there are many APIs:
    ///   * icon.cgImage(forProposedRect:) > context.draw -> only API which works
    ///   * icon.cgImage(forProposedRect:) > cgImage.draw -> returns nil for some users (could never reproduce it locally)
    ///   * icon.draw() -> returns nil for some users (could never reproduce it locally)
    ///   * icon.bestRepresentation() > bestRep.draw(in:) -> returns nil for some users (could never reproduce it locally)
    /// MacOS Big Sur also introduced a constant padding around app icons. It was later increased with Tahoe. We have to crop it
    /// Returns the cropped icon, plus the pixel width of the source representation `NSImage` gave us
    /// (below `sourceWidth` means we upscaled, i.e. the tile will look soft).
    static func appIconWithoutPadding(_ icon: NSImage?, finalWidth: CGFloat) -> (image: CGImage, sourcePixels: Int)? {
        guard let icon else { return nil }
        // we hardcode cropping values based on a reference 1024 icon, and depending on the macOS version
        let padding = appIconPadding * (finalWidth / (1024 - appIconPadding * 2))
        // we need a bigger image size, since we'll crop to reach finalWidth
        let sourceWidth = finalWidth + padding * 2
        // we ask the NSImage for the closest image it has to our desired size. It's likely to return a 1024x1024 or 512x512 image; whichever is closest
        var proposedRect = CGRect(origin: .zero, size: NSSize(width: sourceWidth, height: sourceWidth))
        let hints: [NSImageRep.HintKey: NSNumber] = [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
        guard let cgImage = icon.cgImage(forProposedRect: &proposedRect, context: nil, hints: hints) else { return nil }
        // we have to crop this image; let's scale our intended padding, given the image size we got
        let paddingScaled = padding * (CGFloat(cgImage.width) / sourceWidth)
        guard let image = cgImage.cropping(to: CGRect(x: paddingScaled, y: paddingScaled, width: CGFloat(cgImage.width) - paddingScaled * 2, height: CGFloat(cgImage.height) - paddingScaled * 2).integral),
              let context = CGContext(data: nil, width: Int(finalWidth), height: Int(finalWidth), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little).rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: NSSize(width: finalWidth, height: finalWidth)))
        guard let result = context.makeImage() else { return nil }
        return (result, cgImage.width)
    }

    init(_ runningApplication: NSRunningApplication, pid: pid_t) {
        self.runningApplication = runningApplication
        state = ApplicationState(
            pid: pid,
            bundleIdentifier: runningApplication.bundleIdentifier,
            localizedName: runningApplication.localizedName,
            isHidden: runningApplication.isHidden)
        inactiveTabScans = InactiveTabScanQueue(bundleIdentifier: state.bundleIdentifier, registeredAtMs: CACurrentMediaTime() * 1000)
        activationPolicy = runningApplication.activationPolicy
        isTerminated = runningApplication.isTerminated
        bundleURL = runningApplication.bundleURL
        executableURL = runningApplication.executableURL
        debugId = "(pid:\(state.pid) \(state.bundleIdentifier ?? bundleURL?.absoluteString ?? executableURL?.absoluteString ?? state.localizedName))"
        super.init()
        // debug, not info: this fires for EVERY running process AltTab tracks, so at launch it printed ~50
        // lines of daemons and agents that can never appear in the switcher (PowerChime, loginwindow,
        // AXVisualSupportAgent…). A process listing is not what a bug report needs; `DebugProfile` already
        // reports the count, and `RunningApplicationsEvents` logs launches and quits.
        Logger.debug { self.debugId }
        // Here rather than at a call site: a process reaches the model through `Applications.createActualApp`
        // AND through the synchronous `findOrCreate` an AX/WindowServer event for an unknown pid takes, and
        // hooking only the first left every app discovered by the second with no AX observer at all.
        AttentionEngine.processStarted(state.pid)
        trackingGeneration = AttentionEngine.generation(of: state.pid)
        AxObserverRegistry.shared.processStarted(state.pid)
        ensureAxUiElement()
        kvObservers = [
            observeMirror(\.activationPolicy) { [weak self] app, _ in
                guard let self else { return }
                self.activationPolicy = app.activationPolicy
                if self.canShowWindowlessPlaceholder() { _ = self.addWindowlessWindowIfNeeded() }
                else { self.removeWindowlessAppWindow() }
                self.ensureAxUiElement()
            },
            observeMirror(\.isTerminated) { [weak self] app, _ in
                self?.isTerminated = app.isTerminated
            },
        ].compactMap { $0 }
    }

    /// Observing an `NSRunningApplication` property makes AppKit subscribe to a LaunchServices notification
    /// callback, and when that subscription fails AppKit raises NSInternalInconsistencyException
    /// ("Failed to register for runningApplicationNotificationCallback") instead of returning, which
    /// terminated AltTab from `init`. Losing an observer only costs the mirror's freshness: the value
    /// seeded above stands, and `RunningApplicationsEvents` still sees launches and quits.
    private func observeMirror<Value>(_ keyPath: KeyPath<NSRunningApplication, Value>,
                                      _ handler: @escaping (NSRunningApplication, NSKeyValueObservedChange<Value>) -> Void) -> NSKeyValueObservation? {
        var observation: NSKeyValueObservation?
        guard ObjCExceptionCatcher.attempt({
            observation = self.runningApplication.observe(keyPath, options: [.new], changeHandler: handler)
        }) else {
            Logger.warning { "KVO registration refused by LaunchServices \(self.debugId)" }
            return nil
        }
        return observation
    }

    deinit {
        Logger.debug { self.debugId }
        // Safety net for any path that drops an Application without going through
        // `Applications.removeRunningApplications`. Checked against the generation this object registered,
        // so a late deinit cannot tear down a replacement process that reused the pid.
        AxObserverRegistry.shared.processExited(state.pid, generation: trackingGeneration)
        // Removing the observation raises the same AppKit exception as registering it (see `observeMirror`),
        // here when the notification XPC service has gone away: the observed app terminated, or we are
        // quitting. Invalidate inside an ObjC try/catch, so the automatic ivar destroy below is a no-op.
        let observers = kvObservers
        kvObservers = nil
        ObjCExceptionCatcher.catching {
            observers?.forEach { $0.invalidate() }
        }
    }

    func ensureAxUiElement() {
        // The app-level observer registry owns semantic notifications. This element is the separate handle
        // used for discovery reads (subrole/title/tabs), the focused-window seed, and window actions.
        if self.pid != getpid() && activationPolicy != .prohibited && axUiElement == nil {
            axUiElement = AXUIElementCreateApplication(self.pid)
        }
    }

    func fetchAppIcon(force: Bool = false) {
        guard force || icon == nil else { return }
        let request = Applications.iconRefresh.generation
        let size = TilesPanel.maxPossibleAppIconSize
        guard pendingIconGeneration != request, size.width > 0, size.height > 0 else { return }
        pendingIconGeneration = request
        let finalWidth = max(size.width, size.height)
        BackgroundWork.screenshotsQueue.addOperation { [weak self] in
            guard let self else { return }
            let result = Application.appIconWithoutPadding(self.runningApplication.icon, finalWidth: finalWidth)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingIconGeneration == request else { return }
                self.pendingIconGeneration = nil
                guard Applications.iconRefresh.accepts(request, hasImage: result != nil), let result else { return }
                guard force || self.icon == nil else { return }
                self.icon = result.image
                self.iconSourcePixels = result.sourcePixels
                if force, let session = SwitcherSession.current {
                    App.requestPresentation(.layout, for: session)
                }
            }
        }
    }

    @discardableResult
    func addWindowlessWindowIfNeeded(replacing removed: [TrackedWindow] = []) -> Window? {
        guard canShowWindowlessPlaceholder() else { return nil }
        let window = Window(self)
        Windows.appendWindow(window)
        var state = TrackedWindowStateBridge.snapshot()
        state.inheritWindowlessFocus(window.id, replacing: removed, previousWindowlessFocus: replacedWindowlessFocusTime)
        TrackedWindowStateBridge.apply(state)
        replacedWindowlessFocusTime = 0
        focusedWindow = nil
        // The add/remove pair is logged because the placeholder's LIFECYCLE was the #5849 bug: it is added
        // while an app's only window looks phantom, and one un-phantom path forgot to remove it, so the app
        // showed two tiles forever. Nothing recorded either step, so it had to be inferred from the tiles.
        Logger.debug { "windowless + \(self.runningApplication.localizedName ?? "?") pid=\(self.pid) (no non-phantom window)" }
        App.refreshOpenUiAfterExternalEvent([])
        return window
    }

    private func canShowWindowlessPlaceholder() -> Bool {
        let ownWindows = Windows.list.filter { $0.application.pid == state.pid }
        return WindowlessApplicationResolver.shouldCreate(
            isRegular: activationPolicy == .regular,
            isTerminated: isTerminated,
            hasExistingPlaceholder: ownWindows.contains { $0.isWindowlessApp },
            hasNonPhantomWindow: ownWindows.contains { !$0.isWindowlessApp && !$0.isPhantom })
    }

    func removeWindowlessAppWindow() {
        guard let windowlessAppWindow = (Windows.list.first { $0.isWindowlessApp == true && $0.application.pid == self.pid }) else { return }
        replacedWindowlessFocusTime = windowlessAppWindow.focusedAt
        Windows.removeWindows([windowlessAppWindow], false)
        Logger.debug { "windowless - \(self.runningApplication.localizedName ?? "?") pid=\(self.pid)" }
        App.refreshOpenUiAfterExternalEvent([])
    }

    func hideOrShow() {
        if runningApplication.isHidden {
            runningApplication.unhide()
        } else {
            runningApplication.hide()
        }
    }

    func canBeQuit() -> Bool {
        return self.bundleIdentifier != "com.apple.finder" || Preferences.finderShowsQuitMenuItem
    }

    func quit() {
        // only let power users quit Finder if they opt-in
        if !canBeQuit() {
            NSSound.beep()
            return
        }
        if alreadyRequestedToQuit {
            runningApplication.forceTerminate()
        } else {
            runningApplication.terminate()
            alreadyRequestedToQuit = true
        }
    }
}
