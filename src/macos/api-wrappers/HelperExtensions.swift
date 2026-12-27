import Cocoa
import Darwin
import Carbon.HIToolbox.Events

final class NoAnimationDelegate: NSObject, CALayerDelegate {
    static let shared = NoAnimationDelegate()
    func action(for layer: CALayer, forKey event: String) -> (any CAAction)? { NSNull() }
}

func noAnimation<T: CALayer>(_ make: () -> T) -> T {
    let layer = make()
    layer.delegate = NoAnimationDelegate.shared
    return layer
}

func caTransaction(_ body: () -> Void) {
    CATransaction.begin()
    defer { CATransaction.commit() }
    CATransaction.setDisableActions(true)
    body()
}

extension NSAppearance {
    func getThemeName() -> AppearanceThemePreference {
        let appearance = NSApp.effectiveAppearance.name
        return appearance == .darkAqua || appearance == .vibrantDark ? .dark : .light
    }

    // The appearance being drawn can differ from NSApp.effectiveAppearance.
    var isDarkMode: Bool {
        bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

extension NSColor {
    class var systemAccentColor: NSColor {
        NSColor.controlAccentColor
    }

    // Views resolve dynamic NSColors on appearance changes. A layer storing a CGColor needs a redraw.
    private static func dynamicAppearanceColor(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.isDarkMode ? dark : light }
    }

    class var tableSeparatorColor: NSColor {
        dynamicAppearanceColor(
            light: NSColor(srgbRed: 231 / 255, green: 231 / 255, blue: 231 / 255, alpha: 0.8),  // #e7e7e7
            dark: NSColor(srgbRed: 53 / 255, green: 53 / 255, blue: 53 / 255, alpha: 0.8))       // #353535
    }

    class var tableHoverColor: NSColor {
        dynamicAppearanceColor(
            light: NSColor(srgbRed: 235 / 255, green: 235 / 255, blue: 235 / 255, alpha: 0.8),  // #ebebeb
            dark: NSColor(srgbRed: 54 / 255, green: 54 / 255, blue: 54 / 255, alpha: 0.8))       // #363636
    }
}

extension CALayer {
    func centerInSuperlayer(x: Bool = false, y: Bool = false) {
        guard let superlayer else { return }
        if x { frame.origin.x = ((superlayer.bounds.width - frame.width) / 2).rounded() }
        if y { frame.origin.y = ((superlayer.bounds.height - frame.height) / 2).rounded() }
    }

    func applyShadow(_ shadow: NSShadow?) {
        guard let shadow else { shadowOpacity = 0; return }
        shadowColor = shadow.shadowColor?.cgColor
        shadowOffset = shadow.shadowOffset
        shadowRadius = shadow.shadowBlurRadius
        shadowOpacity = 1.0
    }
}

extension NSView {
    func addSubviews(_ views: [NSView]) {
        subviews = subviews + views
    }

    func setSubviewAbove(_ view: NSView) {
        addSubview(view, positioned: .above, relativeTo: nil)
    }
}

extension Collection {
    subscript(safe index: Index) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}

extension NSView {
    func moveIfNeeded(x: CGFloat, y: CGFloat) {
        let origin = NSPoint(x: x, y: y)
        if frame.origin != origin { setFrameOrigin(origin) }
    }

    func setHiddenIfNeeded(_ hidden: Bool) {
        if isHidden != hidden { isHidden = hidden }
    }
}

extension CALayer {
    func moveIfNeeded(x: CGFloat, y: CGFloat) {
        let origin = CGPoint(x: x, y: y)
        if frame.origin != origin { frame.origin = origin }
    }
}

extension NSView {
    // A full-size content view extends under the traffic-light buttons.
    func wrappedWithTitlebarPadding(_ padding: CGFloat = 10) -> NSView {
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(self)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: wrapper.topAnchor, constant: padding),
            leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }
}

extension NSImage {
    // NSImage(named:) reuses cached instances across views.
    static func initCopy(_ name: String) -> NSImage {
        guard let original = NSImage(named: name) else { return NSImage(size: .zero) }
        return original.copy() as? NSImage ?? original
    }
}

extension CGImage {
    func size() -> NSSize {
        return NSSize(width: width, height: height)
    }
}

extension String {
    init(_ fourCharCode: FourCharCode) { // or `OSType`, or `UInt32`
        self = NSFileTypeForHFSTypeCode(fourCharCode).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }
}

// A secondary window becoming key on dismissal steals focus from the switch destination.
enum SecondaryWindows {
    static var canBecomeKey = true
}

extension NSPanel {
    // Joining every Space keeps the panel visible during transitions. An unknown accessibility subrole excludes it from AltTab’s own list.
    func applyFloatingPanelChrome() {
        isFloatingPanel = true
        animationBehavior = .none
        hidesOnDeactivate = false
        titleVisibility = .hidden
        backgroundColor = .clear
        collectionBehavior = .canJoinAllSpaces
        setAccessibilitySubrole(.unknown)
    }
}

extension NSSearchField {
    // macOS 26 draws a taller search field than macOS 13–15.
    func applySearchStyle() {
        placeholderString = NSLocalizedString("Search", comment: "")
        sendsSearchStringImmediately = true
        sendsWholeSearchString = true
        bezelStyle = .roundedBezel
        if #available(macOS 26.0, *) {
            controlSize = .extraLarge
        } else if #available(macOS 13.0, *) {
            controlSize = .large
        }
    }
}

extension NotificationCenter {
    // Resubscription depends on the token becoming nil.
    func removeObserver(_ observer: inout NSObjectProtocol?) {
        guard let token = observer else { return }
        removeObserver(token)
        observer = nil
    }
}

extension NSWindow {
    func applySecondaryWindowChrome(_ title: String, hiddenTitlebar: Bool = true) {
        self.title = title
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        if hiddenTitlebar {
            titleVisibility = .hidden
            titlebarAppearsTransparent = true
        }
    }

    func hideAppIfLastWindowIsClosed() {
        if (!NSApp.windows.contains { $0.isVisible && $0.className != "NSStatusBarWindow" && $0.windowNumber != windowNumber }) {
            App.shared.hide(nil)
        }
    }

    // setFrameAutosaveName immediately applies the saved frame. A corrupt frame can abort the process.
    @discardableResult
    func setFrameAutosaveNameSafely(_ name: NSWindow.FrameAutosaveName) -> Bool {
        let key = "NSWindow Frame \(name)"
        let saved = UserDefaults.standard.object(forKey: key)
        let valid = (saved as? String).map { Self.isValidPersistedFrame($0) } ?? false
        if saved != nil && !valid {
            Logger.debug { "Dropping corrupt persisted frame for \(key)" }
            UserDefaults.standard.removeObject(forKey: key)
        }
        setFrameAutosaveName(name)
        return valid
    }
}

class ModifierFlags {
    static func sampleCombined(verifyKeys: Bool, _ completion: @escaping (HoldModifierSample) -> Void) {
        BackgroundWork.repeatingKeyQueue.async {
            let session = CGEventSource.flagsState(.combinedSessionState)
            let hardware = CGEventSource.flagsState(.hidSystemState)
            // If both releases went missing, the session can keep Option latched.
            // Check the actual keys off main, only for the original system chord.
            let up = verifyKeys && session.contains(.maskAlternate) && !hardware.contains(.maskAlternate) &&
                !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Tab)) &&
                !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Option)) &&
                !CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_RightOption))
            let sample = HoldModifierSample(session: NSEvent.ModifierFlags(rawValue: UInt(session.rawValue)),
                hardware: NSEvent.ModifierFlags(rawValue: UInt(hardware.rawValue)), optionAndTabUp: up)
            DispatchQueue.main.async { completion(sample) }
        }
    }

    static var current: NSEvent.ModifierFlags {
        return NSEvent.modifierFlags
    }
}

extension Optional {
    enum Error: Swift.Error {
        case unexpectedNil
    }

    func unwrapOrThrow() throws -> Wrapped {
        if let self { return self } else { throw Error.unexpectedNil }
    }
}

extension NSRunningApplication {
    func debugId() -> String { "(pid:\(processIdentifier) \(bundleIdentifier ?? bundleURL?.absoluteString ?? executableURL?.absoluteString ?? localizedName))" }
}

// Optional interpolation logs the stored value without the Optional wrapper.
extension String.StringInterpolation {
    mutating func appendInterpolation<T>(_ value: T?) {
        if let value {
            appendInterpolation(value)
        } else {
            appendLiteral("nil")
        }
    }
}

extension CGEvent {
    struct PreparedTap {
        let port: CFMachPort
        fileprivate let input: RequiredInput
        fileprivate let source: CFRunLoopSource

        func attach() -> CFMachPort? {
            guard let loop = input.runLoop else {
                CFMachPortInvalidate(port)
                StartupRecovery.failed(input.rawValue)
                return nil
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            return port
        }
    }

    static func createRequiredTap(_ input: RequiredInput, eventsOfInterest: CGEventMask,
                                  callback: @escaping CGEventTapCallBack) -> CFMachPort? {
        prepareRequiredTap(input, eventsOfInterest: eventsOfInterest, callback: callback)?.attach()
    }

    static func prepareRequiredTap(_ input: RequiredInput, eventsOfInterest: CGEventMask,
                                   callback: @escaping CGEventTapCallBack) -> PreparedTap? {
        precondition(Thread.isMainThread)
        guard !StartupRecovery.isRecovering else { return nil }
        #if DEBUG
        guard !StartupRecovery.shouldFail(input) else {
            StartupRecovery.failed(input.rawValue)
            return nil
        }
        #endif
        guard let port = CGEvent.tapCreate(tap: input.location, place: .headInsertEventTap, options: input.options,
                                                  eventsOfInterest: eventsOfInterest, callback: callback, userInfo: nil) else {
            StartupRecovery.failed(input.rawValue)
            return nil
        }
        if !input.activeAtLaunch { CGEvent.tapEnable(tap: port, enable: false) }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            StartupRecovery.failed(input.rawValue)
            return nil
        }
        guard CFMachPortIsValid(port), StartupRecovery.installed(input) else {
            CFMachPortInvalidate(port)
            StartupRecovery.failed(input.rawValue)
            return nil
        }
        return PreparedTap(port: port, input: input, source: source)
    }

    // macOS disables taps on sleep and on a callback timeout (#5723).
    static func reEnableTapIfNeeded(_ port: CFMachPort?, wanted: Bool) -> Bool {
        guard let port, wanted, CFMachPortIsValid(port), !CGEvent.tapIsEnabled(tap: port) else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }
}

extension Timer {
    static func onMain(after delay: TimeInterval, tolerance: TimeInterval = 0,
                       mode: RunLoop.Mode = .common, _ action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            precondition(Thread.isMainThread)
            action()
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: mode)
        return timer
    }
}
