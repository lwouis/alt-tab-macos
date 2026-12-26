import Cocoa
import ApplicationServices.HIServices.AXUIElement

class Application: NSObject, IdentifiedProcess {
    private var kvObservers = [NSKeyValueObservation]()
    private(set) var state: ApplicationState
    var pid: pid_t { state.pid }
    var bundleIdentifier: String? { state.bundleIdentifier }
    var localizedName: String? { state.localizedName }
    var isHidden: Bool {
        get { state.isHidden }
        set {
            guard newValue != state.isHidden else { return }
            state.isHidden = newValue
            Applications.invalidateStates()
        }
    }

    var nameSearch = SearchFieldIndex()
    let runningApplication: NSRunningApplication
    var axUiElement: AXUIElement?
    var windows = ApplicationWindows<Window>()
    var acquisitions = SurfaceAcquisitionPolicy()
    lazy var discoveries = WindowDiscoveryQueue { [weak self] attempts, finish in
        guard let self else { return finish() }
        Applications.acquireDiscoveredWindows(self, attempts, finish)
    }
    var tabCapability = AppTabCapability.unknown
    let inactiveTabScans: InactiveTabScanQueue
    var publishedTabCandidates = [CGWindowID: AxReference]()
    var bundleURL: URL?
    var executableURL: URL?
    private var icons = ApplicationIconCache<CGImage>()
    var icon: CGImage? { icons.rendered?.image }
    var iconSourcePixels: Int? { icons.rendered?.sourcePixels }
    var dockLabel: String?
    // Each dynamic read refreshes the LaunchServices properties. KVO keeps these two values off the placeholder hot path.
    private(set) var activationPolicy: NSApplication.ActivationPolicy
    private(set) var isTerminated: Bool
    weak var focusedWindow: Window? {
        willSet { precondition(newValue == nil || newValue?.application === self) }
    }
    private var replacedWindowlessFocusTime = FocusTime.unobserved
    var alreadyRequestedToQuit = false
    let process: ProcessGeneration
    var debugId: String

    private static let appIconPadding: CGFloat = {
        if #available(macOS 26.0, *) {
            return 84
        }
        return 24
    }()

    // Request a representation with cgImage(forProposedRect:). Drawing the NSImage or its best representation returned nil on some systems.
    private static func appIconWithoutPadding(_ icon: NSImage?, width finalWidth: CGFloat) -> (image: CGImage, sourcePixels: Int)? {
        guard let icon else { return nil }
        // macOS icon padding is measured on a 1024 px canvas.
        let padding = appIconPadding * (finalWidth / (1024 - appIconPadding * 2))
        let sourceWidth = finalWidth + padding * 2
        var proposedRect = CGRect(origin: .zero, size: NSSize(width: sourceWidth, height: sourceWidth))
        let hints: [NSImageRep.HintKey: NSNumber] = [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
        guard let cgImage = icon.cgImage(forProposedRect: &proposedRect, context: nil, hints: hints) else { return nil }
        let paddingScaled = padding * (CGFloat(cgImage.width) / sourceWidth)
        guard let image = cgImage.cropping(to: CGRect(x: paddingScaled, y: paddingScaled, width: CGFloat(cgImage.width) - paddingScaled * 2, height: CGFloat(cgImage.height) - paddingScaled * 2).integral),
              let context = CGContext(data: nil, width: Int(finalWidth), height: Int(finalWidth), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little).rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: NSSize(width: finalWidth, height: finalWidth)))
        guard let result = context.makeImage() else { return nil }
        return (result, cgImage.width)
    }

    init(_ runningApplication: NSRunningApplication, pid: pid_t) {
        process = ProcessGeneration.issue(for: pid)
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
        Logger.debug { self.debugId }
        TrackingTelemetryRecorder.trackingGenerationChanged()
        AxObserverRegistry.processStarted(process)
        ensureAxUiElement()
        kvObservers = [
            observeMirror(\.activationPolicy) { [weak self] app in
                guard let self else { return }
                self.activationPolicy = app.activationPolicy
                self.reconcileWindowlessApp()
                self.ensureAxUiElement()
            },
            observeMirror(\.isTerminated) { [weak self] app in
                self?.isTerminated = app.isTerminated
            },
        ].compactMap { $0 }
    }

    // LaunchServices registration failures raise NSInternalInconsistencyException. The initial values remain usable.
    private func observeMirror<Value>(_ keyPath: KeyPath<NSRunningApplication, Value>,
                                      _ handler: @escaping (NSRunningApplication) -> Void) -> NSKeyValueObservation? {
        var observation: NSKeyValueObservation?
        guard ObjCExceptionCatcher.attempt({
            observation = observeUI(self.runningApplication, keyPath, change: handler)
        }) else {
            Logger.warning { "KVO registration refused by LaunchServices \(self.debugId)" }
            return nil
        }
        return observation
    }

    deinit {
        Logger.debug { self.debugId }
        // A worker can release the last window. Keep its observed app alive until main removes both observers.
        deliverOnMain(retaining: runningApplication) { [process, observers = kvObservers] in
            AxObserverRegistry.processExited(process)
            // Removing an observer after the notification service exits can raise an exception.
            for observer in observers {
                ObjCExceptionCatcher.catching { observer.invalidate() }
            }
        }
    }

    func ensureAxUiElement() {
        guard activationPolicy != .prohibited, axUiElement == nil else { return }
        axUiElement = RemoteAXProcess(pid)?.application
    }

    func fetchAppIcon(refresh: Bool = false) {
        guard let request = icons.begin(width: TilesPanel.appIconPixels, refresh: refresh) else { return }
        BackgroundWork.screenshotsQueue.addOperation { [weak self, runningApplication] in
            guard self != nil else { return }
            let result = Application.appIconWithoutPadding(runningApplication.icon, width: request.width)
            DispatchQueue.main.async { [weak self] in
                self?.icons.finish(request, result)
            }
        }
    }

    func reconcileWindowlessApp(replacing removed: [TrackedWindow] = []) {
        guard Applications.isCurrent(process) else { return }
        let change = windows.placeholderChange(isRegular: activationPolicy == .regular, isTerminated: isTerminated) {
            Windows.byWindowId[$0]?.isPhantom == true
        }
        switch change {
        case .none: return
        case .remove:
            if focusedWindow == nil, !isHidden, !isTerminated, activationPolicy == .regular,
               case .window(let confirmed) = AttentionEngine.currentUserContext,
               let returning = windows.returningFocus(for: confirmed, owner: process, frontmost: Applications.frontmostPid,
                   in: Windows.byWindowId),
               returning.isOrderedIn, !returning.isMinimized, !returning.isPhantom, !returning.isTabbed {
                focusedWindow = returning
            }
            return removeWindowlessAppWindow()
        case .insert: break
        }
        let window = Window(self)
        guard Windows.appendWindow(window) else { return }
        TrackedWindowStateBridge.reduce { state in
            state.inheritWindowlessFocus(window.id, replacing: removed, previousWindowlessFocus: replacedWindowlessFocusTime)
        }
        replacedWindowlessFocusTime = .unobserved
        focusedWindow = nil
        Logger.debug { "windowless + \(self.runningApplication.localizedName ?? "?") pid=\(self.pid) (no non-phantom window)" }
        App.refreshOpenUiAfterExternalEvent([])
    }

    func removeWindowlessAppWindow() {
        guard let windowlessAppWindow = windows.placeholder else { return }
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

    var isFinder: Bool { bundleIdentifier == "com.apple.finder" }

    func canBeQuit() -> Bool {
        !isFinder || Preferences.finderShowsQuitMenuItem
    }

    func quit() {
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
