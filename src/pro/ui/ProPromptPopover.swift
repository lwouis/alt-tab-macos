import Cocoa

enum ProPromptPopover {
    static let padding = CGFloat(16)
    private static let popovers = NSHashTable<AnchoredPopover>.weakObjects()
    static var isShowing: Bool { isShowing(excluding: nil) }

    static func isShowing(excluding popover: AnchoredPopover?) -> Bool {
        popovers.allObjects.contains { $0 !== popover && ($0.isShown || $0.isWaitingForAnchor) }
    }

    static func closeAll() {
        popovers.allObjects.forEach { $0.close() }
    }

    static func dismissOnEscape() {
        for popover in popovers.allObjects where popover.dismissesOnEscapeAndOutsideClick && popover.isShown {
            popover.dismissByUser()
        }
    }

    static func cancelPendingPresentations() {
        popovers.allObjects.filter { $0.isWaitingForAnchor }.forEach { $0.cancelPresentation() }
    }

    enum RowWidth {
        case hugLeading
        case full
        case hugTrailing
    }

    struct Row {
        let view: NSView
        let gapAbove: CGFloat
        let width: RowWidth
    }

    static func make(contentSize: NSSize? = nil, popover: AnchoredPopover = AnchoredPopover()) -> AnchoredPopover {
        popovers.add(popover)
        popover.behavior = .transient
        if let contentSize { popover.contentSize = contentSize }
        return popover
    }

    static func present(_ popover: AnchoredPopover, content: NSView, userInitiated: Bool = false,
                        canPresent: ((AnchoredPopover?) -> Bool)? = nil, onShown: (() -> Void)? = nil) {
        popover.present(content, from: Menubar.statusItem, canPresent: { [weak popover] in
            canPresent?(popover) ?? ProPromptHost.canPresent(userInitiated: userInitiated, excluding: popover)
        }) {
            ProTransitionManager.shared.state.recordMessage()
            onShown?()
        }
    }

    static func makeContainer(width: CGFloat, _ rows: [Row]) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        var constraints = [container.widthAnchor.constraint(equalToConstant: width)]
        var previousBottom = container.topAnchor
        var topInset = padding
        for row in rows {
            container.addSubview(row.view)
            constraints.append(row.view.topAnchor.constraint(equalTo: previousBottom, constant: topInset + row.gapAbove))
            switch row.width {
                case .hugLeading:
                    constraints.append(row.view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: padding))
                    constraints.append(row.view.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -padding))
                case .full:
                    constraints.append(row.view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: padding))
                    constraints.append(row.view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -padding))
                case .hugTrailing:
                    constraints.append(row.view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -padding))
            }
            previousBottom = row.view.bottomAnchor
            topInset = 0
        }
        constraints.append(previousBottom.constraint(equalTo: container.bottomAnchor, constant: -padding))
        NSLayoutConstraint.activate(constraints)
        return container
    }

    static func makeTitle(_ text: String) -> NSTextField {
        let title = NSTextField(wrappingLabelWithString: text)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        title.isSelectable = false
        return title
    }

    static func makeBody(_ text: String, width: CGFloat) -> NSTextField {
        let body = NSTextField(wrappingLabelWithString: text)
        body.font = .systemFont(ofSize: 11)
        body.textColor = .secondaryLabelColor
        body.translatesAutoresizingMaskIntoConstraints = false
        body.isSelectable = false
        body.preferredMaxLayoutWidth = width - 2 * padding
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return body
    }

    static func makeButtonRow(closing popover: AnchoredPopover, origin: CheckoutOrigin,
                              openCheckout: @escaping (CheckoutOrigin) -> Void = ProTransitionManager.openCheckout) -> NSStackView {
        let later = NotAdvisedButton(NSLocalizedString("Maybe later", comment: ""))
        later.onAction = { [weak popover] _ in
            popover?.acknowledgePresentation()
            popover?.close()
        }
        let getPro = ProPromptButtons.makeGetPro { [weak popover] in
            popover?.acknowledgePresentation()
            popover?.close()
            openCheckout(origin)
        }
        let row = NSStackView(views: [later, getPro])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.spacing = 12
        return row
    }
}
