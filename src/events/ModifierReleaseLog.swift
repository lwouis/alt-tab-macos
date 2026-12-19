import Cocoa
import ShortcutRecorder

/// Carbon timestamps a delayed hotkey at dequeue (F-08). The passive tap therefore retains the order of
/// registered switching chords and modifier changes. Carbon claims the oldest matching non-repeat press.
/// Registration changes, an intercepted press's expiry and Carbon overtaking the tap must all preserve
/// that pairing. The fixed-size log contains no ordinary typing.
///
/// AppKit local events retain their physical timestamp. During a focus-on-release hold, the tap can
/// identify an earlier close/quit command still awaiting AppKit and its logical window. Only delivery
/// to the app can authorize the action (QA U-18…U-21). Both sources share this lock and sequence.
enum ModifierReleaseLog {
    struct Chord: Hashable {
        let keyCode: UInt32
        let modifiers: CarbonModifierFlags

        /// Caps Lock is dropped on both sides: a Carbon hotkey fires with it on, while the tap reports it
        /// in the event's flags, and the two chords would otherwise never match while it is lit.
        init(keyCode: UInt32, modifiers: CarbonModifierFlags) {
            self.keyCode = keyCode
            self.modifiers = modifiers.cleaned() & ~UInt32(alphaLock)
        }
    }

    struct SwitchPress {
        let pressedAt: DispatchTime
        let holdReleased: Bool
    }

    private enum Input {
        case flags(sequence: UInt64, modifiers: CarbonModifierFlags)
        case keyDown(sequence: UInt64, chord: Chord, timestamp: UInt64, claimed: Bool)

        var sequence: UInt64 {
            switch self {
                case let .flags(sequence, _), let .keyDown(sequence, _, _, _): return sequence
            }
        }
    }

    struct ModifierChange {
        let sequence: UInt64
        let timestamp: UInt64
        let pressed: CarbonModifierFlags
    }

    private struct WindowCommand {
        let sequence: UInt64
        let timestamp: UInt64
        let chord: Chord
        var target: String?
        let precedingModifierSequence: UInt64
        var ambiguous = false
        var received = false
    }

    private final class WindowCommands {
        let chords: Set<Chord>
        let hold: CarbonModifierFlags
        let opened: UInt64
        var target: String?
        var releasedAt: UInt64?
        var released: Bool { releasedAt != nil }
        var deliveredThrough: UInt64 = 0
        var observedModifierSequence: UInt64 = 0
        var handledModifier = ModifierChange(sequence: 0, timestamp: 0, pressed: 0)
        var pending = [WindowCommand]()

        init(_ chords: Set<Chord>, _ hold: CarbonModifierFlags, _ opened: UInt64, _ target: String?) {
            self.chords = chords
            self.hold = hold
            self.opened = opened
            self.target = target
        }
    }

    enum LocalDelivery {
        case ordinary, stale, awaitingSwitch
        case command(target: String?, released: Bool)
    }

    private static var commands: WindowCommands?
    private static var claimedSwitchSequence: UInt64?

    /// Only configured close/quit chords in a focus-on-release session can postpone dismissal.
    /// The tap reads a copy; it never consults a session, a preference or an AppKit object.
    static func trackWindowCommands(in session: SwitcherSession?, since timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        var config: WindowCommands?
        if let session, !session.forceDoNothingOnRelease, Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease,
           let hold = ControlsTab.shortcuts[Preferences.indexToName("holdShortcut", session.shortcutIndex)]?.shortcut.carbonModifierFlags.cleaned(), hold != 0 {
            let chords = WindowCommandAction.allCases.compactMap { action -> Chord? in
                guard let binding = ControlsTab.shortcuts[action.rawValue], binding.scope == .local, binding.triggerPhase == .down,
                      binding.index == nil || binding.index == session.shortcutIndex, binding.shortcut.keyCode != .none else { return nil }
                return Chord(keyCode: binding.shortcut.carbonKeyCode, modifiers: binding.shortcut.carbonModifierFlags | hold)
            }
            config = WindowCommands(Set(chords), hold, timestamp, session.selectedTarget)
        }
        lock.lock()
        commands = config
        lock.unlock()
    }

    static func updateWindowCommandTarget(_ target: String?) {
        lock.lock()
        commands?.target = target
        lock.unlock()
    }

    /// The tap can see W before main has finished applying the Tab or arrow physically preceding it.
    static func didNavigate(to target: String?, at timestamp: UInt64?, modifier: ModifierChange? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let config = commands else { return }
        // Modifier edges and W/Q can carry timestamps in the opposite order to the passive tap.
        // AppKit identifies its W/Q by timestamp. The tap orders it against the surrounding modifiers.
        let sequence = modifier?.sequence ?? (timestamp == nil ? claimedSwitchSequence : nil)
        for i in config.pending.indices {
            let press = config.pending[i]
            if sequence.map({ press.sequence > $0 }) ?? (timestamp.map { press.timestamp > $0 } == true) {
                config.pending[i].target = target
            }
        }
    }

    /// A native key event retains its physical timestamp even when its AppKit monitor runs after Option-up.
    static func takeWindowCommand(_ chord: Chord, timestamp: UInt64, isARepeat: Bool) -> LocalDelivery {
        lock.lock()
        defer { lock.unlock() }
        guard timestamp != 0, let config = commands else { return .ordinary }
        guard !isARepeat, config.chords.contains(chord) else {
            // AppKit can deliver the next letter while the released session still awaits a held command.
            // Its own flags also identify an unheld press if it overtakes the modifier tap.
            if let release = config.releasedAt, timestamp >= release { return .stale }
            if !config.pending.isEmpty, chord.modifiers & config.hold != config.hold { return .stale }
            return .ordinary
        }
        if let i = config.pending.firstIndex(where: { $0.timestamp == timestamp && $0.chord == chord }) {
            if switchPrecedesLocked(config.pending[i], config) {
                config.pending[i].received = true
                return .awaitingSwitch
            }
            let press = config.pending.remove(at: i)
            config.deliveredThrough = max(config.deliveredThrough, timestamp)
            return .command(target: press.ambiguous ? nil : press.target, released: config.released)
        }
        guard timestamp >= config.opened, !config.released, timestamp > config.deliveredThrough else { return .stale }
        config.deliveredThrough = timestamp
        let press = WindowCommand(sequence: nextSequence(), timestamp: timestamp, chord: chord, target: config.target, precedingModifierSequence: config.observedModifierSequence)
        guard config.handledModifier.timestamp <= timestamp, !switchPrecedesLocked(press, config) else { return .stale }
        return .command(target: config.target, released: false)
    }

    static func switchPrecedesWindowCommand(_ chord: Chord, timestamp: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let config = commands, let press = config.pending.first(where: { $0.timestamp == timestamp && $0.chord == chord }) else { return false }
        return switchPrecedesLocked(press, config)
    }

    private static func switchPrecedesLocked(_ press: WindowCommand, _ config: WindowCommands) -> Bool {
        if press.precedingModifierSequence > config.handledModifier.sequence { return true }
        for input in inputs.reversed() where input.sequence < press.sequence {
            switch input {
            case let .flags(_, modifiers) where modifiers & config.hold != config.hold: return false
            case let .keyDown(_, _, _, claimed): return !claimed
            default: continue
            }
        }
        return false
    }

    static func windowCommandAwaited(before hotkey: Chord? = nil) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard let first = commands?.pending.first else { return nil }
        if let hotkey, let earlier = inputs.first(where: {
            if case let .keyDown(_, chord, _, claimed) = $0 { return !claimed && chord == hotkey }
            return false
        }), earlier.sequence < first.sequence { return nil }
        return first.sequence
    }

    static var windowHoldWasReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return commands?.released == true
    }

    static func forgetWindowCommand(_ sequence: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let config = commands, let i = config.pending.firstIndex(where: { $0.sequence == sequence }) else { return false }
        if config.released {
            // The whole hold has ended. A burst of intercepted commands shares one grace period.
            config.pending.removeAll { !$0.received }
        } else {
            guard !config.pending[i].received else { return false }
            let press = config.pending.remove(at: i)
            config.deliveredThrough = max(config.deliveredThrough, press.timestamp)
        }
        return true
    }

    private static let capacity = 64
    private static var inputs = [Input]()
    // Expiry callbacks outlive registration changes, so sequence identities must not be reused.
    private static var sequence: UInt64 = 0
    private static var expiredThrough: UInt64 = 0
    private static var claimsAwaitingKeyDown = [Chord: Int]()
    private static var latestModifiers: CarbonModifierFlags = 0
    /// The chords Carbon can report: every registered `nextWindowShortcut`.
    private static var switchingChords = Set<Chord>()
    private static let lock = NSLock()

    /// Registration changed. The log is reset with it: a key-down recorded under the previous registration
    /// is one Carbon may never report.
    static func setSwitchingChords(_ chords: Set<Chord>) {
        lock.lock()
        defer { lock.unlock() }
        switchingChords = chords
        resetLocked()
    }

    @discardableResult
    static func record(_ flags: NSEvent.ModifierFlags, timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) -> ModifierChange {
        let modifiers = cocoaToCarbonFlags(flags).cleaned()
        lock.lock()
        defer { lock.unlock() }
        let change = ModifierChange(sequence: nextSequence(), timestamp: timestamp, pressed: modifiers & ~latestModifiers)
        latestModifiers = modifiers
        if let config = commands, !config.released, timestamp >= config.opened {
            if modifiers & config.hold == config.hold {
                config.observedModifierSequence = change.sequence
            } else {
                config.releasedAt = timestamp
            }
        }
        appendLocked(.flags(sequence: change.sequence, modifiers: modifiers))
        if modifiers == 0 { claimsAwaitingKeyDown.removeAll(keepingCapacity: true) }
        return change
    }

    static func handled(_ change: ModifierChange) {
        lock.lock()
        defer { lock.unlock() }
        guard let config = commands, change.timestamp >= config.opened, change.sequence > config.handledModifier.sequence else { return }
        config.handledModifier = change
    }

    /// Identifies the observed press for cleanup after the main loop can process its hotkey.
    @discardableResult
    static func recordKeyDown(_ keyCode: UInt32, _ flags: NSEvent.ModifierFlags, isARepeat: Bool = false, timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64? {
        guard !isARepeat else { return nil }
        let chord = Chord(keyCode: keyCode, modifiers: cocoaToCarbonFlags(flags))
        lock.lock()
        defer { lock.unlock() }
        guard switchingChords.contains(chord) else {
            recordWindowCommandLocked(chord, timestamp)
            return nil
        }
        let count = claimsAwaitingKeyDown[chord] ?? 0
        if count > 0 { claimsAwaitingKeyDown[chord] = count == 1 ? nil : count - 1 }
        let keySequence = nextSequence()
        appendLocked(.keyDown(sequence: keySequence, chord: chord, timestamp: timestamp, claimed: count > 0))
        return keySequence
    }

    /// The active HID tap consumes a bound Escape before the passive tap can observe it.
    static func recordAbsorbedCommand(_ key: UInt32, _ flags: NSEvent.ModifierFlags, timestamp: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        recordWindowCommandLocked(Chord(keyCode: key, modifiers: cocoaToCarbonFlags(flags)), timestamp)
    }

    private static func recordWindowCommandLocked(_ chord: Chord, _ timestamp: UInt64) {
        guard let config = commands, !config.released, timestamp >= config.opened, timestamp > config.deliveredThrough,
              config.chords.contains(chord) else { return }
        guard config.pending.count < capacity else {
            config.deliveredThrough = timestamp
            return
        }
        config.pending.append(WindowCommand(sequence: nextSequence(), timestamp: timestamp, chord: chord, target: config.target, precedingModifierSequence: config.observedModifierSequence))
    }

    /// Drops this key-down if Carbon never claimed it. Its position is not kept as a boundary either: as far
    /// as AltTab's sessions go, that press never happened.
    @discardableResult
    static func forgetUnreported(_ keySequence: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        expiredThrough = max(expiredThrough, keySequence)
        let count = inputs.count
        inputs.removeAll { input in
            if case let .keyDown(sequence, _, _, claimed) = input { return !claimed && sequence == keySequence }
            return false
        }
        return count != inputs.count
    }

    struct ReleaseWait: Equatable {
        let sequence: UInt64
        let awaitingHotkey: Bool
    }

    /// A later registered press under the same hold must run first. With no such press, a live
    /// modifier read may just be ahead of the tap, or a macro may omit the modifier event entirely.
    static func pressAwaitedByRelease(_ required: CarbonModifierFlags, confirmed: Bool) -> ReleaseWait? {
        lock.lock()
        defer { lock.unlock() }
        guard required != 0, let last = inputs.lastIndex(where: {
            if case .keyDown(_, _, _, true) = $0 { return true }
            return false
        }), case let .keyDown(sequence, lastChord, _, _) = inputs[last], lastChord.modifiers & required == required else { return nil }
        for input in inputs.suffix(from: last + 1) {
            switch input {
            case let .keyDown(sequence, chord, _, _):
                return chord.modifiers & required == required ? ReleaseWait(sequence: sequence, awaitingHotkey: true) : nil
            case let .flags(_, modifiers) where modifiers & required != required: return nil
            default: continue
            }
        }
        return !confirmed && sequence > expiredThrough ? ReleaseWait(sequence: sequence, awaitingHotkey: false) : nil
    }

    /// Claims the oldest physical key-down matching this Carbon hotkey. A release after a later switch key
    /// belongs to that later selection, so the search stops at the next recorded key-down, every one of
    /// which is a switching chord. This is what keeps two Tab taps under one held Option as one session
    /// while splitting two Option-Tab pairs.
    static func claimPress(_ chord: Chord, holdModifiers: CarbonModifierFlags) -> SwitchPress? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = inputs.firstIndex(where: { input in
            if case let .keyDown(_, candidate, _, claimed) = input { return !claimed && candidate == chord }
            return false
        }), case let .keyDown(keySequence, _, timestamp, _) = inputs[index] else {
            claimedSwitchSequence = nil
            if latestModifiers == (latestModifiers | chord.modifiers) {
                claimsAwaitingKeyDown[chord, default: 0] += 1
            }
            return nil
        }
        // Carbon cannot identify which identical press survived a later event tap. If the possible
        // presses straddle a destructive command, neither side of the move is a safe destination.
        if let config = commands, !config.pending.isEmpty,
           let last = inputs.last(where: {
               if case let .keyDown(_, candidate, _, claimed) = $0 { return !claimed && candidate == chord }
               return false
           }) {
            for i in config.pending.indices where keySequence < config.pending[i].sequence && config.pending[i].sequence < last.sequence {
                config.pending[i].ambiguous = true
            }
        }
        claimedSwitchSequence = keySequence
        inputs[index] = .keyDown(sequence: keySequence, chord: chord, timestamp: timestamp, claimed: true)
        let nextKeySequence = inputs.dropFirst(index + 1).first(where: { input in
            if case .keyDown = input { return true }
            return false
        })?.sequence ?? UInt64.max
        let required = holdModifiers.cleaned()
        let released = inputs.dropFirst(index + 1).contains { input in
            guard input.sequence < nextKeySequence, case let .flags(_, modifiers) = input else { return false }
            return modifiers != (modifiers | required)
        }
        return SwitchPress(pressedAt: DispatchTime(uptimeNanoseconds: timestamp), holdReleased: released)
    }

    private static func nextSequence() -> UInt64 {
        sequence &+= 1
        return sequence
    }

    /// Folding modifier changes preserves whether a hold was released without letting typing evict a delayed
    /// hotkey. Close and Quit are recorded separately: folding across a pending command would move a later
    /// release ahead of it and hide the navigation that determines its target.
    private static func appendLocked(_ input: Input) {
        if case let .flags(_, modifiers) = input, case let .flags(sequence, previous)? = inputs.last,
           (commands?.pending.last?.sequence ?? 0) <= sequence {
            inputs[inputs.count - 1] = .flags(sequence: sequence, modifiers: previous & modifiers)
            return
        }
        inputs.append(input)
        if inputs.count > capacity { inputs.removeFirst(inputs.count - capacity) }
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    private static func resetLocked() {
        inputs.removeAll(keepingCapacity: true)
        claimsAwaitingKeyDown.removeAll(keepingCapacity: true)
        latestModifiers = 0
        claimedSwitchSequence = nil
        if let config = commands, let last = config.pending.last {
            config.deliveredThrough = max(config.deliveredThrough, last.timestamp)
            config.pending.removeAll(keepingCapacity: true)
        }
    }
}
