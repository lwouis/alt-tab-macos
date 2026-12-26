import Cocoa
import Carbon.HIToolbox.Events

enum ProPromptButtons {
    static func makeGetPro(_ onClick: @escaping () -> Void) -> NSButton {
        makePrimary(NSLocalizedString("Get Pro", comment: ""), onClick)
    }

    static func makePrimary(_ title: String, _ onClick: @escaping () -> Void) -> NSButton {
        let button = ProPrimaryButton(title: title, target: nil, action: nil)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .rounded
        button.bezelColor = .controlAccentColor
        button.controlSize = .large
        button.keyEquivalent = ""
        button.onAction = { _ in onClick() }
        return button
    }
}

class ProPromptWindow: NSWindow {
    convenience init(size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        title = NSLocalizedString("AltTab Pro", comment: "")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    func present(onShown: () -> Void) {
        App.showSecondaryWindow(self)
        guard isVisible else { return }
        onShown()
    }

    func fitContentHeight() {
        guard let view = contentView else { return }
        view.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: view.frame.width, height: view.fittingSize.height))
    }

    override func cancelOperation(_: Any?) {}
}

final class ProPrimaryButton: NSButton {
    override func keyDown(with event: NSEvent) {
        guard event.keyCode != kVK_Return && event.keyCode != kVK_ANSI_KeypadEnter else { return }
        super.keyDown(with: event)
    }
}
