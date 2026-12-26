import Cocoa

final class PermissionView: NSView {
    enum Request {
        case accessibility(title: String, explanation: String)
        case screenRecording(grantAfterSkip: () -> Void)
    }

    private static let horizontalInset = CGFloat(15)
    private static let liveVerticalInset = CGFloat(13)
    private static let collapsedVerticalInset = CGFloat(11)
    private static let badgeSize = CGFloat(20)
    private static let detailIndent = badgeSize + 9

    private let step: PermissionFlow.Step
    private let badge: PermissionStepBadge
    private let title = BoldLabel("")
    private let status = NSTextField(labelWithString: "")
    private let justification = NSTextField(wrappingLabelWithString: "")
    private let illustration: PermissionIllustrationView
    private let grantAfterSkip: Button?
    private let trailingRow: NSStackView
    private lazy var collapsed = bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: Self.collapsedVerticalInset)
    private lazy var expanded = bottomAnchor.constraint(equalTo: illustration.bottomAnchor, constant: Self.liveVerticalInset)
    private var state: PermissionFlow.StepState

    init(_ request: Request, showing flow: PermissionFlow) {
        let title: String
        let explanation: String
        switch request {
        case .accessibility(let name, let message):
            step = .accessibility
            title = name
            explanation = message
            grantAfterSkip = nil
        case .screenRecording:
            step = .screenRecording
            title = NSLocalizedString("Screen Recording", comment: "")
            explanation = NSLocalizedString("AltTab requires this permission to show you pictures of each window.", comment: "Permissions window")
            grantAfterSkip = Self.grantButton()
        }
        state = flow.state(of: step)
        badge = PermissionStepBadge(step)
        illustration = PermissionIllustrationView(step)
        trailingRow = NSStackView(views: [status, grantAfterSkip].compactMap { $0 })
        super.init(frame: .zero)
        if case .screenRecording(let grant) = request {
            grantAfterSkip?.onAction = { [weak self] _ in
                guard self?.state.offersGrantAfterSkip == true else { return }
                grant()
            }
        }
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        self.title.stringValue = title
        self.title.font = .systemFont(ofSize: 13, weight: .semibold)
        self.justification.stringValue = explanation
        self.justification.font = .systemFont(ofSize: 12)
        self.justification.textColor = .secondaryLabelColor
        self.justification.isSelectable = false
        status.font = .systemFont(ofSize: 11.5, weight: .medium)
        trailingRow.spacing = 10
        trailingRow.alignment = .centerY
        setupConstraints()
        applyState()
    }

    private static func grantButton() -> Button {
        let button = Button(NSLocalizedString("Grant permission", comment: "Permissions window button"), nil)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .foregroundColor: NSColor.linkColor,
            .font: NSFont.systemFont(ofSize: 11.5),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        return button
    }

    required init?(coder: NSCoder) { nil }

    private func setupConstraints() {
        [badge, title, trailingRow, justification, illustration].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        let inset = Self.horizontalInset
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            badge.topAnchor.constraint(equalTo: topAnchor, constant: Self.liveVerticalInset),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset + Self.detailIndent),
            title.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            trailingRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            trailingRow.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            trailingRow.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            justification.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            justification.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            justification.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 6),
            illustration.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            illustration.topAnchor.constraint(equalTo: justification.bottomAnchor, constant: 11),
        ])
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    func update(_ flow: PermissionFlow) {
        let next = flow.state(of: step)
        guard next != state else { return }
        state = next
        applyState()
    }

    private func applyState() {
        grantAfterSkip?.isHidden = !state.offersGrantAfterSkip
        badge.update(state)
        let isLive = state == .live
        justification.isHidden = !isLive
        illustration.isHidden = !isLive
        (isLive ? collapsed : expanded).isActive = false
        (isLive ? expanded : collapsed).isActive = true
        title.textColor = state == .upcoming ? .tertiaryLabelColor : .labelColor
        updateStatusLabel(state)
        needsDisplay = true
    }

    private func updateStatusLabel(_ state: PermissionFlow.StepState) {
        switch state {
            case .live:
                status.stringValue = ""
            case .upcoming:
                status.stringValue = NSLocalizedString("Next", comment: "Permissions window: a step the user hasn't reached yet")
                status.textColor = .tertiaryLabelColor
            case .allowed, .skipped:
                let skipped = state != .allowed
                status.stringValue = skipped
                    ? NSLocalizedString("Skipped", comment: "")
                    : NSLocalizedString("Allowed", comment: "")
                status.textColor = skipped ? .systemOrange : .systemGreen
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        withDrawingAppearance {
            let isLive = state == .live
            layer?.backgroundColor = (isLive ? NSColor.controlBackgroundColor : NSColor.underPageBackgroundColor).cgColor
            layer?.borderWidth = isLive ? 1.5 : 1
            layer?.borderColor = (isLive ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
        }
    }
}

private final class PermissionStepBadge: NSView {
    private let label = NSTextField(labelWithString: "")
    private let stepNumber: Int
    private var state = PermissionFlow.StepState.upcoming

    init(_ step: PermissionFlow.Step) {
        stepNumber = switch step {
        case .accessibility: 1
        case .screenRecording: 2
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        label.stringValue = String(stepNumber)
        label.font = .systemFont(ofSize: 11, weight: .bold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(_ state: PermissionFlow.StepState) {
        self.state = state
        label.stringValue = state.isDone ? "✓" : String(stepNumber)
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        withDrawingAppearance {
            let color: NSColor = switch state {
            case .allowed: .systemGreen
            case .skipped: .systemOrange
            case .live: .controlAccentColor
            case .upcoming: .tertiaryLabelColor
            }
            layer?.backgroundColor = color.cgColor
        }
    }
}
