import Cocoa

// No attributed strings from the wire. Retain only text and the two supported Markdown intents.
final class AnnouncementBody: NSView {
    override var isFlipped: Bool { true }
    private var y: CGFloat = 0
    private let open: (Announcement.Destination) -> Void

    init(page: Announcement.Page, width: CGFloat, compact: Bool, header: Announcement.Header = .leading,
         mascot: NSImage? = nil, media: NSView? = nil, navigation: NSView? = nil,
         open: @escaping (Announcement.Destination) -> Void) {
        self.open = open
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        let items = page.blocks?.items
        let count = items?.count ?? 1
        let firstIsText: Bool
        if case .text = items?.first { firstIsText = true } else { firstIsText = items == nil }
        let position = min(count, max(0, page.mediaAfter ?? (firstIsText ? 1 : 0)))
        let leading = !compact && header == .leading
        let offset: CGFloat = leading ? 76 : 0
        let alignment: Announcement.Alignment = leading ? .left : .center
        let rabbit = NSImageView()
        if !compact {
            rabbit.image = mascot ?? NSImage(named: NSImage.applicationIconName)
            rabbit.imageScaling = .scaleProportionallyUpOrDown
            rabbit.setAccessibilityElement(false)
            let size: CGFloat = leading ? 61 : 57
            rabbit.frame = NSRect(x: leading ? 0 : floor((width - size) / 2), y: 0, width: size, height: size)
            rabbit.wantsLayer = true
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 4
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            rabbit.shadow = shadow
            addSubview(rabbit)
            if !leading { y += size + 4 }
        }
        let title = Self.font(.system, CGFloat(page.headingSize ?? (compact ? 19 : leading ? 26 : 25)), bold: true)
        let heading = label(NSAttributedString(string: page.title, attributes: [.font: title]),
                            width: width - offset, alignment: compact ? page.headingAlign ?? .center : alignment)
        append(heading, x: offset)
        func finishHeading(_ subtitle: NSTextField? = nil) {
            guard leading else { return }
            if y < rabbit.frame.height {
                let shift = floor((rabbit.frame.height - y) / 2)
                heading.frame.origin.y += shift
                subtitle?.frame.origin.y += shift
                y = rabbit.frame.height
            } else {
                rabbit.frame.origin.y = floor((y - rabbit.frame.height) / 2)
            }
        }
        if !firstIsText || position == 0 { finishHeading() }
        func insertMedia() {
            if let navigation { y += 5; append(navigation) }
            if let media { y += navigation == nil ? 15 : 7; append(media) }
        }
        if position == 0 { insertMedia() }
        if let blocks = items {
            for (index, block) in blocks.enumerated() {
                let subtitle = index == 0 && firstIsText && position != 0
                y += subtitle ? (compact ? 7 : leading ? 5 : 3) : 14
                switch block {
                case let .text(value, size, face, alignment):
                    let text = Self.rich(value, size: CGFloat(size ?? (compact ? 14 : 16)), face: face ?? .system)
                    if subtitle && !compact {
                        let field = label(text, width: width - offset, alignment: leading ? .left : .center)
                        append(field, x: offset)
                        finishHeading(field)
                    } else {
                        append(label(text, width: width, alignment: alignment ?? .left))
                    }
                case let .bullets(items, size):
                    for (i, item) in items.enumerated() {
                        if i > 0 { y += 7 }
                        let pointSize = CGFloat(size ?? (compact ? 14 : 15))
                        let dot = label(Self.rich("•", size: pointSize), width: 18, alignment: .center)
                        dot.textColor = .controlAccentColor
                        dot.frame.origin.y = y
                        addSubview(dot)
                        append(label(Self.rich(item, size: pointSize), width: width - 22, alignment: .left), x: 22)
                    }
                case let .table(columns, rows):
                    table(columns, rows: rows)
                case let .buttons(items, alignment):
                    buttons(items, alignment: alignment ?? .right)
                }
                if position == index + 1 { insertMedia() }
            }
        } else {
            let size: CGFloat = compact ? 13 : 14
            let body = NSMutableAttributedString(string: page.body, attributes: [.font: NSFont.systemFont(ofSize: size)])
            if let emphasis = page.emphasis {
                let range = (page.body as NSString).range(of: emphasis)
                if range.location != NSNotFound { body.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: size), range: range) }
            }
            y += compact || position == 0 ? 8 : leading ? 5 : 3
            let field = label(body, width: width - (position == 0 ? 0 : offset),
                              alignment: position == 0 ? .center : alignment)
            append(field, x: position == 0 ? 0 : offset)
            if position != 0 { finishHeading(field) }
            if position == 1 { insertMedia() }
        }
        frame.size.height = y
    }

    required init?(coder: NSCoder) { nil }

    private static func font(_ face: Announcement.Face, _ size: CGFloat, bold: Bool, italic: Bool = false) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        let design: NSFontDescriptor.SystemDesign
        switch face {
        case .system: design = .default
        case .rounded: design = .rounded
        case .mono: design = .monospaced
        case .serif: design = .serif
        case .georgia, .avenir:
            let family = face == .georgia ? "Georgia" : "Avenir Next"
            var traits: NSFontTraitMask = bold ? .boldFontMask : []
            if italic { traits.insert(.italicFontMask) }
            if let local = NSFontManager.shared.font(withFamily: family, traits: traits, weight: bold ? 9 : 5, size: size) {
                return local
            }
            design = .default
        }
        let font = base.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? base
        return italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }

    static func rich(_ source: String, size: CGFloat, face: Announcement.Face = .system) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = try? AttributedString(markdown: source, options: options)
        let result = NSMutableAttributedString()
        if let parsed {
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent
                let italic = intent?.contains(.emphasized) == true
                let font = font(face, size, bold: intent?.contains(.stronglyEmphasized) == true, italic: italic)
                var attributes: [NSAttributedString.Key: Any] = [.font: font]
                if italic && !font.fontDescriptor.symbolicTraits.contains(.italic) { attributes[.obliqueness] = 0.18 }
                result.append(NSAttributedString(string: String(parsed.characters[run.range]), attributes: attributes))
            }
        }
        return result.length == 0 ? NSAttributedString(string: source, attributes: [.font: font(face, size, bold: false)]) : result
    }

    private func label(_ value: NSAttributedString, width: CGFloat, alignment: Announcement.Alignment) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        let style = NSMutableParagraphStyle()
        switch alignment {
        case .left: style.alignment = .left
        case .center: style.alignment = .center
        case .right: style.alignment = .right
        }
        let text = NSMutableAttributedString(attributedString: value)
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        field.attributedStringValue = text
        field.textColor = .labelColor
        field.preferredMaxLayoutWidth = width
        let rect = NSRect(x: 0, y: 0, width: width, height: 100000)
        field.frame.size = NSSize(width: width, height: ceil(field.cell?.cellSize(forBounds: rect).height ?? 0))
        return field
    }

    private func append(_ view: NSView, x: CGFloat = 0) {
        view.frame.origin = NSPoint(x: x, y: y)
        addSubview(view)
        y += view.frame.height
    }

    private func table(_ columns: [String], rows: [[String]]) {
        let first = floor(bounds.width * 0.44)
        let other = (bounds.width - first) / CGFloat(columns.count - 1)
        for (i, row) in ([columns] + rows).enumerated() {
            let fields = row.enumerated().map { j, value -> NSTextField in
                let check = value == "✓"
                let font = Self.font(.system, check ? 16 : 13, bold: i == 0 || check)
                let field = label(NSAttributedString(string: value, attributes: [.font: font]),
                                  width: (j == 0 ? first : other) - 16, alignment: j == 0 ? .left : .center)
                if check { field.textColor = .systemGreen }
                if value == "—" { field.textColor = .secondaryLabelColor }
                return field
            }
            let height = max(34, (fields.map { $0.frame.height }.max() ?? 0) + 12)
            if i.isMultiple(of: 2) {
                let stripe = NSBox(frame: NSRect(x: 0, y: y, width: bounds.width, height: height))
                stripe.boxType = .custom
                stripe.borderWidth = 0
                stripe.cornerRadius = 6
                stripe.fillColor = i == 0 ? NSColor.controlAccentColor.withAlphaComponent(0.1) : .quaternaryLabelColor.withAlphaComponent(0.05)
                addSubview(stripe)
            }
            for (j, field) in fields.enumerated() {
                field.frame.origin = NSPoint(x: (j == 0 ? 0 : first + CGFloat(j - 1) * other) + 8,
                                             y: y + floor((height - field.frame.height) / 2))
                field.setAccessibilityLabel(i == 0 || j == 0 ? field.stringValue : "\(row[0]), \(columns[j]), \(field.stringValue)")
                addSubview(field)
            }
            y += height
        }
    }

    static func actionButton(_ title: String, width: CGFloat, target: AnyObject, action: Selector, primary: Bool = false) -> NSButton {
        let button = NSButton(title: title + " ↗", target: target, action: action)
        button.bezelStyle = .rounded
        if primary { button.controlSize = .large }
        button.sizeToFit()
        if button.frame.width + 12 <= width {
            button.frame.size.width += 12
        } else {
            button.bezelStyle = .regularSquare
            button.cell?.wraps = true
            button.cell?.lineBreakMode = .byCharWrapping
            let size = button.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 24, height: 1000))
            button.frame.size = NSSize(width: width, height: max(48, ceil(size?.height ?? 48) + 10))
        }
        return button
    }

    private func buttons(_ items: [Announcement.Action], alignment: Announcement.Alignment) {
        let controls = items.map { item -> NSButton in
            let button = Self.actionButton(item.label, width: bounds.width, target: self, action: #selector(selected(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(item.destination.rawValue)
            button.toolTip = "https://alt-tab.app" + item.destination.path
            return button
        }
        let total = controls.reduce(CGFloat(-6)) { $0 + $1.frame.width + 6 }
        let stacked = total > bounds.width
        func start(_ width: CGFloat) -> CGFloat {
            switch alignment {
            case .left: return 0
            case .center: return floor((bounds.width - width) / 2)
            case .right: return bounds.width - width
            }
        }
        var x = start(total)
        for button in controls {
            button.frame.origin = NSPoint(x: stacked ? start(button.frame.width) : x, y: y)
            addSubview(button)
            x += button.frame.width + 6
            if stacked { y += button.frame.height + 4 }
        }
        if !stacked { y += controls.first?.frame.height ?? 0 }
    }

    @objc private func selected(_ sender: NSButton) {
        guard let id = sender.identifier, let destination = Announcement.Destination(rawValue: id.rawValue) else { return }
        open(destination)
    }
}
