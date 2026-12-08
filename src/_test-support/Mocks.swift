import Cocoa
import ShortcutRecorder

// Stubs so ProBadgeView.swift compiles in the test target. The real Symbols
// enum and NSImage.fromSymbol live in TileFontIconView.swift and
// HelperExtensions.swift respectively, neither of which is in the test
// target's source membership. Tests never actually render an icon, so a
// minimal stub satisfying the signatures is enough — isTemplate = true
// matches the production contract that ProBadgeViewSegmentTests asserts on.
enum Symbols: String {
    case stub = ""
}

extension NSImage {
    static func fromSymbol(_ symbol: Symbols, pointSize: CGFloat, rotated180: Bool = false, margin: CGFloat = 0) -> NSImage {
        let image = NSImage()
        image.isTemplate = true
        return image
    }
}

// Stub so SwitcherSession.swift's Preview-frame cache compiles in the test target. The real enum
// lives in LightImageView.swift (not in the test target); the session only stores and returns
// values, so mirroring the cases without the helper methods is enough.
enum CALayerContents {
    case cgImage(CGImage?)
    case pixelBuffer(CVPixelBuffer?)
}

// Test-target reimplementation of `SettingsSearchIndex`'s inline-registration API. The production
// type lives in the app target but its `sheetSearchableStrings(forButtonAction:)` references the
// sheet classes + AppearanceTab/ControlsTab selectors, which would drag the whole settings window
// into the test target. The indexing surface that the row/label widgets actually call
// (`registerString` / `registerStrings` / `registerTarget`) and that the editor tests drive
// (`indexed { ... }`) is small and self-contained, so we mirror just that here. Keep in sync with
// the production version's behavior for these five members.
enum SettingsSearchIndex {
    static var current: Builder?

    final class Builder {
        var strings: [String] = []
        var targets: [SettingsSearchHighlightTarget] = []
    }

    static func indexed<T>(_ build: () -> T) -> (result: T, builder: Builder) {
        let previous = current
        let builder = Builder()
        current = builder
        defer { current = previous }
        let result = build()
        return (result, builder)
    }

    static func registerString(_ s: String?) {
        guard let current, let s else { return }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { current.strings.append(trimmed) }
    }

    static func registerStrings(_ strings: [String]) {
        guard let current else { return }
        for s in strings {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { current.strings.append(t) }
        }
    }

    static func registerTarget(_ target: SettingsSearchHighlightTarget?) {
        guard let target, let current else { return }
        current.targets.append(target)
    }
}

class Appearance {
    static var searchMatchHighlightColor: NSColor = .yellow
    static var searchMatchForegroundColor: NSColor = .black
}

// Minimal stubs so `TableGroupView.swift` / `SidebarList.swift` compile in the test target without
// dragging in `AppearanceTab` (which `IllustratedImageThemeView` lives in) or the full
// `SettingsWindow`. Tests never instantiate these — they only need the symbols to resolve.
class SettingsWindow: NSWindow {
    static let contentWidth = CGFloat(700)
}

class IllustratedImageThemeView: NSView {}

// `EventClosure` is declared in `LabelAndControl.swift` (app target only). `TableGroupView`
// uses it in its row-builder signatures, so mirror the typealias here.
typealias EventClosure = (NSEvent, NSView) -> Void

// Helpers from `HelperExtensions.swift` (app target only) that `TableGroupView` /
// `SettingsSearchHighlight` reference. The test never exercises their visual behavior — it only
// needs the symbols to resolve — so these are functional-but-minimal stand-ins.
func noAnimation<T: CALayer>(_ make: () -> T) -> T {
    return make()
}

func caTransaction(_ body: () -> Void) {
    body()
}

// Stand-ins for the `NSColor` extensions in HelperExtensions.swift, which the test target doesn't
// compile. The tests never inspect these values, only that they resolve.
extension NSColor {
    class var systemAccentColor: NSColor { .controlAccentColor }
    class var tableSeparatorColor: NSColor { .gridColor }
    class var tableHoverColor: NSColor { .selectedControlColor }
}

extension NSView {
    func addOrUpdateConstraint(_ anchor: NSLayoutDimension, _ constant: CGFloat) {
        if let constraint = (constraints.first { $0.firstAnchor == anchor && $0.secondAnchor == nil }) {
            constraint.constant = constant
        } else {
            anchor.constraint(equalToConstant: constant).isActive = true
        }
    }

    func observeWindowKeyChanges(replacing previous: [NSObjectProtocol], _ onChange: @escaping () -> Void) -> [NSObjectProtocol] {
        previous.forEach { NotificationCenter.default.removeObserver($0) }
        guard let window else { return [] }
        return [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in onChange() }
        }
    }
}

enum SearchKeyResult {
    case handled
    case passToField
    case passToShortcuts
}

class TilesViewMock {
    var isSearchEditing = false
    func handleSearchEditingKeyDown(_ event: NSEvent) -> SearchKeyResult { return .passToField }
}

class TilesPanelMock {
    var tilesView = TilesViewMock()
    var isKeyWindow = false
}

class App {
    class AppMock {
        var tilesPanel = TilesPanelMock()
    }
    static func previousWindowShortcutWithRepeatingKey() { ShortcutActions.execute("previousWindowShortcut") }
    static let app = AppMock()
    static let bundleIdentifier = "com.lwouis.alt-tab-macos"
}

class TilesPanel {
    static let shared = TilesPanel()
    var isKeyWindow: Bool {
        get { App.app.tilesPanel.isKeyWindow }
        set { App.app.tilesPanel.isKeyWindow = newValue }
    }
}

class TilesView {
    static var isSearchEditing: Bool {
        get { App.app.tilesPanel.tilesView.isSearchEditing }
        set { App.app.tilesPanel.tilesView.isSearchEditing = newValue }
    }

    static func handleSearchEditingKeyDown(_ event: NSEvent) -> SearchKeyResult {
        return App.app.tilesPanel.tilesView.handleSearchEditingKeyDown(event)
    }

    static func giveTheFieldTheCaretNow() {}
}

class ControlsTab {
    // Fidelity gaps vs production — tests relying on this registry inherit them, so override
    // entries explicitly when they matter (two conflict-detector bugs hid behind them already):
    // 1. every hold is the same ⌥, so a conflict that should be found via a shortcut's OWN hold
    //    is accidentally also found via the other holds (production defaults share this shape;
    //    use a unique hold like ⌃ to isolate same-index detection);
    // 2. nextWindowShortcut/nextWindowShortcut2 are stored RAW (⇥, `) while production stores
    //    them COMBINED with their hold (⌥⇥, ⌥`).
    static let defaultShortcuts = [
        "holdShortcut": ATShortcut(Shortcut(keyEquivalent: "⌥")!, "holdShortcut", .global, .up, 0),
        "holdShortcut2": ATShortcut(Shortcut(keyEquivalent: "⌥")!, "holdShortcut2", .global, .up, 1),
        "holdShortcut3": ATShortcut(Shortcut(keyEquivalent: "⌥")!, "holdShortcut3", .global, .up, 2),
        "nextWindowShortcut": ATShortcut(Shortcut(keyEquivalent: "⇥")!, "nextWindowShortcut", .global, .down),
        "nextWindowShortcut2": ATShortcut(Shortcut(keyEquivalent: "`")!, "nextWindowShortcut2", .global, .down),
        "→": ATShortcut(Shortcut(keyEquivalent: "→")!, "→", .local, .down),
        "←": ATShortcut(Shortcut(keyEquivalent: "←")!, "←", .local, .down),
        "↑": ATShortcut(Shortcut(keyEquivalent: "↑")!, "↑", .local, .down),
        "↓": ATShortcut(Shortcut(keyEquivalent: "↓")!, "↓", .local, .down),
//        "vimCycleRight": ATShortcut(Shortcut(keyEquivalent: "l")!, "vimCycleRight", .local, .down),
//        "vimCycleLeft": ATShortcut(Shortcut(keyEquivalent: "h")!, "vimCycleLeft", .local, .down),
//        "vimCycleUp": ATShortcut(Shortcut(keyEquivalent: "k")!, "vimCycleUp", .local, .down),
//        "vimCycleDown": ATShortcut(Shortcut(keyEquivalent: "j")!, "vimCycleDown", .local, .down),
        "focusWindowShortcut": ATShortcut(Shortcut(keyEquivalent: " ")!, "focusWindowShortcut", .local, .down),
        "previousWindowShortcut": ATShortcut(Shortcut(keyEquivalent: "⇧")!, "previousWindowShortcut", .local, .down),
        "cancelShortcut": ATShortcut(Shortcut(keyEquivalent: "⎋")!, "cancelShortcut", .local, .down),
        "searchShortcut": ATShortcut(Shortcut(keyEquivalent: "s")!, "searchShortcut", .local, .down),
        "closeWindowShortcut": ATShortcut(Shortcut(keyEquivalent: "w")!, "closeWindowShortcut", .local, .down),
        "minDeminWindowShortcut": ATShortcut(Shortcut(keyEquivalent: "m")!, "minDeminWindowShortcut", .local, .down),
        "toggleFullscreenWindowShortcut": ATShortcut(Shortcut(keyEquivalent: "f")!, "toggleFullscreenWindowShortcut", .local, .down),
        "quitAppShortcut": ATShortcut(Shortcut(keyEquivalent: "q")!, "quitAppShortcut", .local, .down),
        "hideShowAppShortcut": ATShortcut(Shortcut(keyEquivalent: "h")!, "hideShowAppShortcut", .local, .down),
    ]
    static var shortcuts = defaultShortcuts

    static func executeAction(_ action: String) {
        shortcutsActionsTriggered.append(action)
        if let session = SwitcherSession.current, session.selectedTarget != nil {
            if action == "previousWindowShortcut" { session.selectedTarget = "previous" }
            if action == "nextWindowShortcut" { session.selectedTarget = "next" }
        }
        if action.starts(with: "holdShortcut") {
            if let target = SwitcherSession.current?.selectedTarget { focusedTargets.append(target) }
            SwitcherSession.current = nil
        }
        if action.starts(with: "nextWindowShortcut") {
            let session = SwitcherSession.current ?? {
                let new = SwitcherSession()
                SwitcherSession.current = new
                return new
            }()
            session.shortcutIndex = Preferences.nameToIndex(action)
        }
    }

    static var focusedTargets = [String]()
    static var shortcutsActionsTriggered: [String] = []
}

enum ShortcutActions {
    static var windowCommandTargets = [String]()

    static func executeWindowCommand(_ action: WindowCommandAction, target: String, isARepeat: Bool) {
        windowCommandTargets.append(target)
        ControlsTab.executeAction(action.rawValue)
    }

    static func execute(_ id: String, pressedAt: DispatchTime? = nil) {
        ControlsTab.executeAction(id)
    }
}

// These OS boundaries are scoped to the production timer in the unit-test target.
extension KeyRepeatTimer {
    enum ProcessInfo {
        static let processInfo = Clock()
        final class Clock { var systemUptime: TimeInterval = 0 }
    }

    enum CGEventSource {
        static var lastReadWasOnMain: Bool?
        static var physicalTabDown = false
        static var readDelay: TimeInterval = 0

        static func keyState(_ source: CGEventSourceStateID, key: CGKeyCode) -> Bool {
            lastReadWasOnMain = Thread.isMainThread
            ProcessInfo.processInfo.systemUptime += readDelay
            return physicalTabDown
        }
    }

    enum BackgroundWork {
        struct RepeatQueue { let strongUnderlyingQueue = DispatchQueue(label: "test.repeat") }
        static let repeatingKeyQueue = RepeatQueue()
    }

    enum DispatchSource {
        static func makeTimerSource(queue: DispatchQueue) -> TestRepeatSource { TestRepeatSource(queue: queue) }
    }

    final class TestRepeatSource {
        let queue: DispatchQueue
        init(queue: DispatchQueue) { self.queue = queue }
        var handler: (() -> Void)?
        func setEventHandler(handler: @escaping () -> Void) { self.handler = handler }
        struct Deadline {
            var seconds: TimeInterval
            static func now() -> Self { Self(seconds: ProcessInfo.processInfo.systemUptime) }
            static func + (start: Self, delay: Double) -> Self { Self(seconds: start.seconds + delay) }
        }

        var deadline: Deadline?
        private(set) var active = false
        func schedule(deadline: Deadline, leeway: DispatchTimeInterval) { self.deadline = deadline }
        func resume() { active = true }
        func suspend() { active = false }
    }

    enum CachedUserDefaults {
        static func globalString(_ key: String) -> String? { nil }
    }
}

class Logger {
    static func debug(_ message: @escaping () -> Any?, file: String = #file, function: String = #function, line: Int = #line, context: Any? = nil) {}
    static func info(_ message: @escaping () -> Any?, file: String = #file, function: String = #function, line: Int = #line, context: Any? = nil) {}
    static func warning(_ message: @escaping () -> Any?, file: String = #file, function: String = #function, line: Int = #line, context: Any? = nil) {}
    static func error(_ message: @escaping () -> Any?, file: String = #file, function: String = #function, line: Int = #line, context: Any? = nil) {}
}

class Preferences {
    static var shortcutStyle: ShortcutStylePreference = .focusOnRelease
    static var holdShortcut = ["⌥", "⌥", "⌥"]
    static let minShortcutCount = 1
    static let maxShortcutCount = 9
    // Matches `defaultShortcuts` (3 hold slots: holdShortcut / holdShortcut2 / holdShortcut3).
    static var shortcutCount = 3

    static func indexToName(_ baseName: String, _ index: Int) -> String {
        return baseName + (index == 0 ? "" : String(index + 1))
    }

    static func nameToIndex(_ name: String) -> Int {
        guard let number = name.last?.wholeNumberValue else { return 0 }
        return number - 1
    }

    static func effectiveShortcutStyle(_ index: Int) -> ShortcutStylePreference {
        return shortcutStyle
    }
}

enum ShortcutStylePreference: CaseIterable {
    case focusOnRelease
    case doNothingOnRelease
    case searchOnRelease
}

class ModifierFlags {
    static var current: NSEvent.ModifierFlags = []
}

/// Scratch `UserDefaults` suite for tests.
///
/// `removePersistentDomain` clears a suite's keys but never unlinks its plist,
/// so a suite named after a fresh UUID leaves one empty 42-byte file in
/// ~/Library/Preferences per test, per run. That is how a dev machine ended up
/// with 62k of them. Reuse one fixed suite name per test class and delete the
/// file on the way out. Safe because the Test scheme sets parallelizable = NO.
enum TestDefaults {
    static func make(_ suiteName: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    static func tearDown(_ defaults: UserDefaults, _ suiteName: String) {
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeSuite(named: suiteName)
        let plist = NSHomeDirectory() + "/Library/Preferences/\(suiteName).plist"
        try? FileManager.default.removeItem(atPath: plist)
    }
}
