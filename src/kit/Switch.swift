import Cocoa

class Switch: NSButton {
    let switchButton = NSSwitch()

    override var state: NSControl.StateValue {
        didSet {
            switchButton.state = state
            sendAction(action, to: target)
        }
    }

    func setSilently(_ newState: NSControl.StateValue) {
        switchButton.state = newState
        super.state = newState
    }

    override var isEnabled: Bool {
        didSet { switchButton.isEnabled = isEnabled }
    }

    init(_ isOn: Bool = false) {
        super.init(frame: .zero)
        setupButton()
        state = isOn ? .on : .off
    }

    required init?(coder: NSCoder) { nil }

    private func setupButton() {
        bezelStyle = .regularSquare
        isBordered = false
        title = ""
        setButtonType(.toggle)
        switchButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(switchButton)
        switchButton.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        switchButton.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        switchButton.topAnchor.constraint(equalTo: topAnchor).isActive = true
        switchButton.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        switchButton.controlSize = .mini
        switchButton.target = self
        switchButton.action = #selector(switchToggled(_:))
    }

    override var acceptsFirstResponder: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        switchButton.draw(dirtyRect)
    }

    @objc private func switchToggled(_ sender: NSSwitch) {
        state = sender.state
    }
}
