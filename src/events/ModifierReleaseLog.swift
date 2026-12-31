import Cocoa
import Carbon.HIToolbox.Events
import CoreAudio
import IOKit.hidsystem
import ShortcutRecorder

// Carbon timestamps a delayed hotkey at dequeue. AppKit retains the physical event timestamp.
// The passive tap must never retain ordinary typing.
enum ModifierReleaseLog {
    struct Chord: Hashable {
        let keyCode: UInt32
        let modifiers: CarbonModifierFlags

        // Carbon ignores Caps Lock here, but the passive tap includes it.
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
        var timestamp: UInt64
        let chord: Chord
        enum Destination {
            case selection(String?)
            case ambiguous

            var target: String? {
                if case .selection(let id) = self { return id }
                return nil
            }

            mutating func follow(_ id: String?) {
                if case .selection = self { self = .selection(id) }
            }
        }
        var destination: Destination
        let precedingModifierSequence: UInt64
        var received = false
    }

    private struct WindowCommands {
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

    private static let state = Locked(History())
    static var inputSequence: UInt64 { state.withLock { $0.sequence } }

    private enum SystemOptionTab {
        case option(side: UInt, timestamp: UInt64)
        case tab(sequence: UInt64, pressedAt: DispatchTime)

        static func side(_ flags: NSEvent.ModifierFlags) -> UInt {
            flags.rawValue & UInt(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)
        }

        static func down(_ key: Int64?, _ flags: NSEvent.ModifierFlags, _ timestamp: UInt64) -> Self? {
            guard let key, timestamp > 0, flags.intersection(.deviceIndependentFlagsMask) == .option else { return nil }
            let side = Self.side(flags)
            guard (key == kVK_Option && side == UInt(NX_DEVICELALTKEYMASK)) ||
                (key == kVK_RightOption && side == UInt(NX_DEVICERALTKEYMASK)) else { return nil }
            return .option(side: side, timestamp: timestamp)
        }
    }

    private struct History {
        private let capacity = 64
        var commands: WindowCommands?
        var claimedSwitchSequence: UInt64?
        var inputs = [Input]()
        var sequence: UInt64 = 0
        var expiredThrough: UInt64 = 0
        var claimsAwaitingKeyDown = [Chord: Int]()
        var latestModifiers: CarbonModifierFlags = 0
        var systemOptionTab: SystemOptionTab?
        var switchingChords = Set<Chord>()

        func switchPrecedes(_ press: WindowCommand, _ config: WindowCommands) -> Bool {
            press.precedingModifierSequence > config.handledModifier.sequence || lastSwitch(before: press, config)?.claimed == false
        }

        func lastSwitch(before press: WindowCommand, _ config: WindowCommands) -> (sequence: UInt64, timestamp: UInt64, claimed: Bool)? {
            for input in inputs.reversed() where input.sequence < press.sequence {
                switch input {
                case let .flags(_, modifiers) where modifiers & config.hold != config.hold: return nil
                case let .keyDown(sequence, _, timestamp, claimed): return (sequence, timestamp, claimed)
                default: continue
                }
            }
            return nil
        }

        mutating func recordWindowCommand(_ chord: Chord, _ timestamp: UInt64) {
            guard let config = commands, !config.released, timestamp >= config.opened, timestamp > config.deliveredThrough,
                  config.chords.contains(chord) else { return }
            guard config.pending.count < capacity else {
                commands?.deliveredThrough = timestamp
                return
            }
            let command = WindowCommand(sequence: nextSequence(), timestamp: timestamp, chord: chord, destination: .selection(config.target), precedingModifierSequence: config.observedModifierSequence)
            commands?.pending.append(command)
        }

        mutating func nextSequence() -> UInt64 {
            sequence &+= 1
            return sequence
        }

        mutating func append(_ input: Input) {
            if case let .flags(_, modifiers) = input, case let .flags(sequence, previous)? = inputs.last,
               (commands?.pending.last?.sequence ?? 0) <= sequence {
                inputs[inputs.count - 1] = .flags(sequence: sequence, modifiers: previous & modifiers)
                return
            }
            inputs.append(input)
            if inputs.count > capacity { inputs.removeFirst(inputs.count - capacity) }
        }

        mutating func reset() {
            inputs.removeAll(keepingCapacity: true)
            claimsAwaitingKeyDown.removeAll(keepingCapacity: true)
            latestModifiers = 0
            systemOptionTab = nil
            claimedSwitchSequence = nil
            if let config = commands, let last = config.pending.last {
                commands?.deliveredThrough = max(config.deliveredThrough, last.timestamp)
                commands?.pending.removeAll(keepingCapacity: true)
            }
        }
    }

    static let commandsBeforeRelease = Set(WindowCommandAction.allCases.map(\.rawValue) + [
        LocalShortcut.searchShortcut.rawValue, LocalShortcut.cancelShortcut.rawValue,
    ])

    // The tap reads a copy. It never consults a session, a preference or an AppKit object.
    static func trackHoldCommands(in session: SwitcherSession?, since timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        var config: WindowCommands?
        if let session, !session.forceDoNothingOnRelease, Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease,
           let slot = session.profile.slot, let hold = ControlsTab.shortcuts[slot.key(.holdShortcut)]?.shortcut.carbonModifierFlags.cleaned(), hold != 0 {
            let chords = commandsBeforeRelease.compactMap { id -> Chord? in
                guard let binding = ControlsTab.shortcuts[id], binding.role == .local,
                      binding.shortcut.keyCode != .none else { return nil }
                return Chord(keyCode: binding.shortcut.carbonKeyCode, modifiers: binding.shortcut.carbonModifierFlags | hold)
            }
            config = WindowCommands(Set(chords), hold, timestamp, session.selectedTarget)
        }
        state.withLock { $0.commands = config }
    }

    static func updateWindowCommandTarget(_ target: String?) {
        state.withLock { $0.commands?.target = target }
    }

    // A passive tap can observe W before main has applied the preceding navigation.
    static func didNavigate(to target: String?, at timestamp: UInt64?, modifier: ModifierChange? = nil) {
        state.withLock { history in
            guard let config = history.commands else { return }
            // Modifier edges and W/Q can carry timestamps in the opposite order to the passive tap.
            // AppKit identifies its W/Q by timestamp. The tap orders it against the surrounding modifiers.
            let sequence = modifier?.sequence ?? (timestamp == nil ? history.claimedSwitchSequence : nil)
            for i in config.pending.indices {
                let press = config.pending[i]
                if sequence.map({ press.sequence > $0 }) ?? (timestamp.map { press.timestamp > $0 } == true) {
                    history.commands?.pending[i].destination.follow(target)
                }
            }
        }
    }

    static func takeWindowCommand(_ chord: Chord, timestamp: UInt64, isARepeat: Bool) -> LocalDelivery {
        state.withLock { history in
            guard timestamp != 0, var config = history.commands else { return .ordinary }
            defer { history.commands = config }
            guard !isARepeat, config.chords.contains(chord) else {
                // AppKit can deliver the next letter while the released session still awaits a held command.
                // Its own flags also identify an unheld press if it overtakes the modifier tap.
                if let release = config.releasedAt, timestamp >= release { return .stale }
                if !config.pending.isEmpty, chord.modifiers & config.hold != config.hold { return .stale }
                return .ordinary
            }
            if let i = config.pending.firstIndex(where: { $0.timestamp == timestamp && $0.chord == chord }) {
                if history.switchPrecedes(config.pending[i], config) {
                    config.pending[i].received = true
                    return .awaitingSwitch
                }
                let press = config.pending.remove(at: i)
                config.deliveredThrough = max(config.deliveredThrough, timestamp)
                return .command(target: press.destination.target, released: config.released)
            }
            guard timestamp >= config.opened, !config.released, timestamp > config.deliveredThrough else { return .stale }
            config.deliveredThrough = timestamp
            guard config.handledModifier.timestamp <= timestamp,
                  config.observedModifierSequence <= config.handledModifier.sequence else { return .stale }
            var press = WindowCommand(sequence: history.nextSequence(), timestamp: timestamp, chord: chord,
                destination: .selection(config.target), precedingModifierSequence: config.observedModifierSequence)
            let previous = history.lastSwitch(before: press, config)
            if let previous, previous.timestamp >= timestamp { return .stale }
            // The same press can reach the tap and AppKit with different timestamps. Never
            // guess by proximity or move a destructive command across a change of target.
            if let observed = config.pending.first {
                guard config.pending.count == 1, !observed.received, observed.chord == chord,
                      observed.sequence > (previous?.sequence ?? 0),
                      observed.precedingModifierSequence == config.observedModifierSequence,
                      case let .selection(target) = observed.destination, target == config.target else { return .stale }
                config.deliveredThrough = max(config.deliveredThrough, observed.timestamp)
                press = config.pending.removeLast()
                press.timestamp = timestamp
            }
            guard let previous, !previous.claimed else { return .command(target: config.target, released: false) }
            // AppKit can also beat the tap. Keep the delivery until the earlier Tab is
            // claimed or expires. The watermark consumes either copy of this command.
            guard previous.timestamp >= config.opened else { return .stale }
            press.received = true
            config.pending.append(press)
            return .awaitingSwitch
        }
    }

    static func switchPrecedesWindowCommand(_ chord: Chord, timestamp: UInt64) -> Bool {
        state.withLock { history in
            guard let config = history.commands, let press = config.pending.first(where: { $0.timestamp == timestamp && $0.chord == chord }) else { return false }
            return history.switchPrecedes(press, config)
        }
    }

    static func windowCommandAwaited(before hotkey: Chord? = nil) -> UInt64? {
        state.withLock { history in
            guard let first = history.commands?.pending.first else { return nil }
            if let hotkey, let earlier = history.inputs.first(where: {
                if case let .keyDown(_, chord, _, claimed) = $0 { return !claimed && chord == hotkey }
                return false
            }), earlier.sequence < first.sequence { return nil }
            return first.sequence
        }
    }

    static var windowHoldWasReleased: Bool {
        state.withLock { return $0.commands?.released == true }
    }

    static func forgetWindowCommand(_ sequence: UInt64) -> Bool {
        state.withLock { history in
            guard var config = history.commands, let i = config.pending.firstIndex(where: { $0.sequence == sequence }) else { return false }
            defer { history.commands = config }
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
    }

    static func setSwitchingChords(_ chords: Set<Chord>) {
        state.withLock { history in
            history.switchingChords = chords
            history.reset()
        }
    }

    @discardableResult
    static func record(_ flags: NSEvent.ModifierFlags, timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds,
                       systemOption: Int64? = nil) -> ModifierChange {
        let modifiers = cocoaToCarbonFlags(flags).cleaned()
        return state.withLock { history in
            let change = ModifierChange(sequence: history.nextSequence(), timestamp: timestamp, pressed: modifiers & ~history.latestModifiers)
            history.systemOptionTab = change.pressed == optionKey ? SystemOptionTab.down(systemOption, flags, timestamp) : nil
            history.latestModifiers = modifiers
            if let config = history.commands, !config.released, timestamp >= config.opened {
                if modifiers & config.hold == config.hold {
                    history.commands?.observedModifierSequence = change.sequence
                } else {
                    history.commands?.releasedAt = timestamp
                }
            }
            history.append(.flags(sequence: change.sequence, modifiers: modifiers))
            if modifiers == 0 { history.claimsAwaitingKeyDown.removeAll(keepingCapacity: true) }
            return change
        }
    }

    static func handled(_ change: ModifierChange) {
        state.withLock { history in
            guard let config = history.commands, change.timestamp >= config.opened, change.sequence > config.handledModifier.sequence else { return }
            history.commands?.handledModifier = change
        }
    }

    @discardableResult
    static func recordKeyDown(_ keyCode: UInt32, _ flags: NSEvent.ModifierFlags, isARepeat: Bool = false,
                              timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds, systemSource: Bool = false) -> UInt64? {
        guard !isARepeat else { return nil }
        let chord = Chord(keyCode: keyCode, modifiers: cocoaToCarbonFlags(flags))
        return state.withLock { history in
            let hold = history.systemOptionTab
            history.systemOptionTab = nil
            guard history.switchingChords.contains(chord) else {
                history.recordWindowCommand(chord, timestamp)
                return nil
            }
            let count = history.claimsAwaitingKeyDown[chord] ?? 0
            if count > 0 { history.claimsAwaitingKeyDown[chord] = count == 1 ? nil : count - 1 }
            let keySequence = history.nextSequence()
            if systemSource, keyCode == kVK_Tab, case let .option(side, down) = hold, down < timestamp,
               flags.intersection(.deviceIndependentFlagsMask) == .option, SystemOptionTab.side(flags) == side {
                history.systemOptionTab = .tab(sequence: keySequence, pressedAt: DispatchTime(uptimeNanoseconds: timestamp))
            }
            history.append(.keyDown(sequence: keySequence, chord: chord, timestamp: timestamp, claimed: count > 0))
            return keySequence
        }
    }

    // A session-only shortcut can intentionally hold Option with no physical key down.
    // Consider hardware evidence only for an uninterrupted, claimed system chord.
    static func isLatestSystemOptionTab(_ opening: DispatchTime?) -> Bool {
        state.withLock { history in
            guard let opening, case let .tab(sequence, press) = history.systemOptionTab else { return false }
            return opening == press && sequence == history.sequence && sequence == history.claimedSwitchSequence
        }
    }

    static func recordEscape(_ flags: NSEvent.ModifierFlags, hidTimestamp: UInt64, sourcePID: Int64,
                             isARepeat: Bool = false, receivedAt: UInt64 = mach_absolute_time()) -> UInt64 {
        // On macOS 27.3 the HID tap gets hardware Escape in Mach ticks. Posted keys and
        // the session tap (including Option release) use uptime nanoseconds.
        let timestamp = sourcePID == 0 && hidTimestamp <= receivedAt ? AudioConvertHostTimeToNanos(hidTimestamp) : hidTimestamp
        if !isARepeat {
            let chord = Chord(keyCode: UInt32(kVK_Escape), modifiers: cocoaToCarbonFlags(flags))
            state.withLock { $0.recordWindowCommand(chord, timestamp) }
        }
        return timestamp
    }

    @discardableResult
    static func forgetUnreported(_ keySequence: UInt64) -> Bool {
        state.withLock { history in
            history.expiredThrough = max(history.expiredThrough, keySequence)
            let count = history.inputs.count
            history.inputs.removeAll { input in
                if case let .keyDown(sequence, _, _, claimed) = input { return !claimed && sequence == keySequence }
                return false
            }
            return count != history.inputs.count
        }
    }

    enum ReleaseWait: Equatable {
        case awaitingHotkey(UInt64)
        case awaitingContinuation(UInt64)

        var sequence: UInt64 {
            switch self {
            case .awaitingHotkey(let sequence), .awaitingContinuation(let sequence): return sequence
            }
        }
    }

    // A macro can omit the modifier event, and a live read can precede the tap.
    static func pressAwaitedByRelease(_ required: CarbonModifierFlags, confirmed: Bool) -> ReleaseWait? {
        state.withLock { history in
            guard required != 0, let last = history.inputs.lastIndex(where: {
                if case .keyDown(_, _, _, true) = $0 { return true }
                return false
            }), case let .keyDown(sequence, lastChord, _, _) = history.inputs[last], lastChord.modifiers & required == required else { return nil }
            for input in history.inputs.suffix(from: last + 1) {
                switch input {
                case let .keyDown(sequence, chord, _, _):
                    return chord.modifiers & required == required ? .awaitingHotkey(sequence) : nil
                case let .flags(_, modifiers) where modifiers & required != required: return nil
                default: continue
                }
            }
            return !confirmed && sequence > history.expiredThrough ? .awaitingContinuation(sequence) : nil
        }
    }

    static func hasLaterPress(of keyCode: UInt32) -> Bool {
        state.withLock { history in
            var pending = false
            for event in history.inputs.reversed() {
                guard case let .keyDown(_, chord, _, claimed) = event, chord.keyCode == keyCode else { continue }
                if claimed { return pending }
                pending = true
            }
            return pending && history.claimedSwitchSequence != nil
        }
    }

    static func claimPress(_ chord: Chord, holdModifiers: CarbonModifierFlags) -> SwitchPress? {
        state.withLock { history in
            guard let index = history.inputs.firstIndex(where: { input in
                if case let .keyDown(_, candidate, _, claimed) = input { return !claimed && candidate == chord }
                return false
            }), case let .keyDown(keySequence, _, timestamp, _) = history.inputs[index] else {
                history.claimedSwitchSequence = nil
                if history.latestModifiers == (history.latestModifiers | chord.modifiers) {
                    history.claimsAwaitingKeyDown[chord, default: 0] += 1
                }
                return nil
            }
            // Carbon cannot identify which identical press survived a later event tap. If the possible
            // presses straddle a destructive command, neither side of the move is a safe destination.
            if let config = history.commands, !config.pending.isEmpty,
               let last = history.inputs.last(where: {
                   if case let .keyDown(_, candidate, _, claimed) = $0 { return !claimed && candidate == chord }
                   return false
               }) {
                for i in config.pending.indices where keySequence < config.pending[i].sequence && config.pending[i].sequence < last.sequence {
                    history.commands?.pending[i].destination = .ambiguous
                }
            }
            history.claimedSwitchSequence = keySequence
            history.inputs[index] = .keyDown(sequence: keySequence, chord: chord, timestamp: timestamp, claimed: true)
            let nextKeySequence = history.inputs.dropFirst(index + 1).first(where: { input in
                if case .keyDown = input { return true }
                return false
            })?.sequence ?? UInt64.max
            let required = holdModifiers.cleaned()
            let released = history.inputs.dropFirst(index + 1).contains { input in
                guard input.sequence < nextKeySequence, case let .flags(_, modifiers) = input else { return false }
                return modifiers != (modifiers | required)
            }
            return SwitchPress(pressedAt: DispatchTime(uptimeNanoseconds: timestamp), holdReleased: released)
        }
    }

    static func reset() {
        state.withLock { $0.reset() }
    }
}
