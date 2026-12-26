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

extension LocalizedInstruction {
    func keycaps(attributes: [NSAttributedString.Key: Any], dark: Bool, highContrast: Bool,
                 label: (Control) -> String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: "\n", attributes: attributes)) }
            for part in line {
                switch part {
                case .text(let string): text.append(NSAttributedString(string: string, attributes: attributes))
                case .control(let key):
                    let image = SearchDiscoveryPanel.keycap(label(key), dark: dark, highContrast: highContrast)
                    let attachment = NSTextAttachment()
                    attachment.attachmentCell = SearchDiscoveryKeycapCell(imageCell: image)
                    text.append(NSAttributedString(attachment: attachment))
                }
            }
        }
        return text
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
        setAccessibilityLabel(LocalizedInstruction(Self.message, [shortcut]).message(title: spokenLabel))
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
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        attributedStringValue = LocalizedInstruction(Self.message, [key]).keycaps(
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor],
            dark: dark, highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast) { $0 }
        alignment = .center
    }
}
