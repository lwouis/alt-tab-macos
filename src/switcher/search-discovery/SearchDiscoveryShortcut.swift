import Cocoa
import ShortcutRecorder

enum SearchDiscoveryShortcut {
    static func keyToPress(_ next: Shortcut) -> Shortcut? {
        guard next.keyCode != .none else { return nil }
        let key = Shortcut(code: next.keyCode, modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil)
        return label(key) == nil ? nil : key
    }

    static func label(_ shortcut: Shortcut) -> String? {
        let modifiers: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let prefix = modifiers.filter { shortcut.modifierFlags.contains($0.0) }.map { $0.1 }.joined()
        guard shortcut.keyCode != .none else { return prefix.isEmpty ? nil : prefix }
        guard let key = LiteralKeyCodeTransformer.shared.transformedValue(NSNumber(value: shortcut.carbonKeyCode)),
              !key.isEmpty else { return nil }
        return prefix + key.uppercased()
    }
}

final class ProSearchInstruction: NSTextField {
    private var key: String?

    func update(feature: ProJourneyFeature, license: LicenseState, startsInSearch: Bool,
                shortcut: @autoclosure () -> Shortcut?,
                spokenLabel: (Shortcut) -> String = { $0.readableStringRepresentation(isASCII: false) }) {
        guard feature == .search, case .trial = license, !startsInSearch,
              let shortcut = shortcut(), let label = SearchDiscoveryShortcut.label(shortcut) else {
            key = nil
            isHidden = true
            return
        }
        key = label
        setAccessibilityLabel(String(format: Self.message, spokenLabel(shortcut)))
        render()
        isHidden = false
    }

    private static let message = NSLocalizedString(
        "In the switcher, press %@ and type a window title or app name.",
        comment: "Search in Pro settings. The placeholder is the configured shortcut."
    )

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    private func render() {
        guard let key else { return }
        let marker = "\u{E000}"
        let text = NSMutableAttributedString(string: String(format: Self.message, marker),
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        let range = (text.string as NSString).range(of: marker)
        guard range.location != NSNotFound else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let image = SearchDiscoveryPanel.keycap(key, dark: dark,
            highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        let attachment = NSTextAttachment()
        attachment.attachmentCell = SearchDiscoveryKeycapCell(imageCell: image)
        text.replaceCharacters(in: range, with: NSAttributedString(attachment: attachment))
        attributedStringValue = text
        alignment = .center
    }
}
