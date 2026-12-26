import Cocoa

// Translated titles keep the last “Pro” spelling for the gradient attachment.
class ProPromptHeader: NSStackView {
    enum Size {
        case large, compact

        var iconSide: CGFloat { self == .large ? 48 : 32 }
        var titleFont: NSFont { .systemFont(ofSize: self == .large ? 22 : 16, weight: .bold) }
    }

    private let titleLabel = NSTextField()
    private let size: Size
    var title: String { didSet { applyTitle(title) } }

    init(title: String, size: Size) {
        self.title = title
        self.size = size
        super.init(frame: .zero)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(named: NSImage.applicationIconName)
        iconView.imageScaling = .scaleProportionallyUpOrDown

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isEditable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.isSelectable = false
        applyTitle(title)

        translatesAutoresizingMaskIntoConstraints = false
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        addArrangedSubview(iconView)
        addArrangedSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: size.iconSide),
            iconView.heightAnchor.constraint(equalToConstant: size.iconSide),
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func applyTitle(_ text: String) {
        let font = size.titleFont
        let attr = NSMutableAttributedString(string: text, attributes: [.font: font])
        if let range = text.range(of: "Pro", options: .backwards) {
            attr.replaceCharacters(in: NSRange(range, in: text),
                with: ProGradient.makeProTextAttachment(font: font))
        }
        titleLabel.attributedStringValue = attr
    }
}
