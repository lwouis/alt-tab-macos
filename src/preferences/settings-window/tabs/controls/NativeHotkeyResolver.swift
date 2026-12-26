import Carbon.HIToolbox.Events

struct ShortcutSnapshot: Equatable {
    let modifiers: UInt32
    let keyCode: UInt32
}

// The Dock consumes ⌘⇥ and ⌘⇧⇥ before Carbon. AppKit handles ⌘` inside the front app after Carbon.
enum NativeHotkeyResolver {
    struct Resolution {
        let disable: Set<CGSSymbolicHotKey>
        var enable: Set<CGSSymbolicHotKey> { Set(CGSSymbolicHotKey.allCases).subtracting(disable) }

        fileprivate init(_ matches: Set<CGSSymbolicHotKey>) {
            disable = matches.contains(.commandTab) ? matches.union([.commandShiftTab]) : matches
        }
    }

    static func resolve(shortcuts: [ShortcutSnapshot], holdShortcutModifiers: [UInt32]) -> Resolution {
        var disable = Set<CGSSymbolicHotKey>()
        for s in shortcuts {
            if matchesCommandTab(s) { disable.insert(.commandTab) }
            if matchesCommandShiftTab(s, holdShortcutModifiers) { disable.insert(.commandShiftTab) }
        }
        return Resolution(disable)
    }

    private static func matchesCommandTab(_ s: ShortcutSnapshot) -> Bool {
        s.modifiers == UInt32(cmdKey) && s.keyCode == UInt32(kVK_Tab)
    }

    private static func matchesCommandShiftTab(_ s: ShortcutSnapshot, _ holdShortcutModifiers: [UInt32]) -> Bool {
        s.keyCode == UInt32(kVK_Tab) && combinedModifiersMatch(s.modifiers, UInt32(cmdKey | shiftKey), holdShortcutModifiers)
    }

    private static func combinedModifiersMatch(_ modifiers1: UInt32, _ modifiers2: UInt32, _ holdShortcutModifiers: [UInt32]) -> Bool {
        holdShortcutModifiers.contains { (($0 | modifiers1) == ($0 | modifiers2)) }
    }
}
