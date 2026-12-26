import Cocoa

enum AboutTab {
    static func makeContentView() -> NSView {
        let appIcon = LightImageView()
        appIcon.translatesAutoresizingMaskIntoConstraints = false
        let appIconSize = NSSize(width: 128, height: 128)
        appIcon.updateContents(.cgImage(App.appIcon), appIconSize)
        appIcon.fit(128, 128)
        let appText = StackView([
            BoldLabel(App.name),
            NSTextField(labelWithString: NSLocalizedString("Version", comment: "") + " " + App.version),
            NSTextField(labelWithString: App.licence),
            HyperlinkLabel(NSLocalizedString("Website", comment: ""), Endpoints.website),
            HyperlinkLabel(NSLocalizedString("Source code", comment: ""), App.repository),
        ], .vertical)
        appText.spacing = GridView.interPadding / 2
        let rowToSeparate = 3
        appText.views[rowToSeparate].topAnchor.constraint(equalTo: appText.views[rowToSeparate - 1].bottomAnchor, constant: GridView.interPadding).isActive = true
        let appInfo = NSStackView(views: [appIcon, appText])
        appInfo.spacing = GridView.interPadding
        appInfo.alignment = .centerY
        let grid = GridView([[appInfo], [makeSupportProjectButton()]], 0)
        for row in 0..<grid.numberOfRows {
            grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .center
        }
        return grid
    }

    private static func makeSupportProjectButton() -> NSButton {
        let button = makeButtonWithIcon(NSLocalizedString("Support this project", comment: ""), App.supportProjectAction, "heart.fill", .red, App.self)
        styleSupportProjectButton(button)
        return button
    }

    private static func styleSupportProjectButton(_ button: NSButton) {
        button.bezelStyle = .rounded
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private static func makeButtonWithIcon(_ title: String, _ selector: Selector, _ symbolName: String?, _ color: NSColor? = nil, _ target: AnyObject? = nil) -> NSButton {
        let button = NSButton(title: title, target: target, action: selector)
        if #available(macOS 26.0, *), let symbolName {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            if let color {
                button.image = button.image?.withSymbolConfiguration(.init(paletteColors: [color]))
            }
        }
        return button
    }
}

class AboutWindow: NSPanel {
    private static let contentPadding = CGFloat(24)
    static var shared: AboutWindow?
    private var columnWidth: CGFloat { frame.width - 2 * Self.contentPadding }
    private lazy var usageTextView = NSTextView.makeReadOnlyMarkdownView(columnWidth)
    private var usageRequest: UUID?

    override var canBecomeKey: Bool { SecondaryWindows.canBecomeKey }

    convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 450), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        setupWindow()
        setupView()
        setFrameAutosaveNameSafely("AboutWindow2")
        Self.shared = self
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        updateUsageStats()
        super.makeKeyAndOrderFront(sender)
    }

    private func setupWindow() {
        applySecondaryWindowChrome(String(format: NSLocalizedString("About %@", comment: ""), App.name))
    }

    private func setupView() {
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        let documentView = FlippedView(frame: .zero)
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 30
        stack.translatesAutoresizingMaskIntoConstraints = false
        let aboutView = AboutTab.makeContentView()
        let acknowledgmentsView = AcknowledgmentsTab.makeContentView(columnWidth: columnWidth)
        acknowledgmentsView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(aboutView)
        stack.addArrangedSubview(usageTextView)
        stack.addArrangedSubview(acknowledgmentsView)
        stack.setCustomSpacing(15, after: usageTextView)
        documentView.addSubview(stack)
        contentView = scrollView
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: Self.contentPadding),
            stack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: Self.contentPadding),
            stack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -Self.contentPadding),
            stack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -Self.contentPadding),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            aboutView.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            aboutView.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            usageTextView.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            usageTextView.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            acknowledgmentsView.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            acknowledgmentsView.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    private func updateUsageStats() {
        let request = UUID()
        usageRequest = request
        UsageStats.loadSummary { [weak self] summary in
            guard let self, usageRequest == request else { return }
            usageRequest = nil
            display(summary)
        }
    }

    private func display(_ summary: UsageHistory.Summary) {
        let weekCount = summary.week.map(String.init) ?? "—"
        let monthCount = summary.month.map(String.init) ?? "—"
        let yearCount = summary.year.map(String.init) ?? "—"
        let markdown = "## \(NSLocalizedString("Usage", comment: ""))\n\nYou have used AltTab:\n\u{2022} **\(weekCount)** times in the past week\n\u{2022} **\(monthCount)** times in the past month\n\u{2022} **\(yearCount)** times in the past year"
        usageTextView.displayMarkdown(markdown)
    }

    override func close() {
        usageRequest = nil
        hideAppIfLastWindowIsClosed()
        super.close()
    }
}
