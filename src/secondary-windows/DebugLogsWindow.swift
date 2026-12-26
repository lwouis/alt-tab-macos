import Cocoa

class DebugLogsWindow: NSPanel {
    static var shared: DebugLogsWindow?
    override var canBecomeKey: Bool { SecondaryWindows.canBecomeKey }
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let copyLogsButton = NSButton(title: "Copy all", target: nil, action: nil)
    private var copyFeedbackTimer: Timer?
    private let filterControl = NSSegmentedControl(labels: LogLevel.allCases.map { String(describing: $0).capitalized },
                                                  trackingMode: .selectOne, target: nil, action: nil)
    private var selectedMinLevel: LogLevel = .debug
    private var isAutoScrolling = true
    private var isPerformingAutoScroll = false
    private var entries = [(LogLevel, String)]()
    private var captureStartedAt = Date()
    private var isListening = false
    private let windowAdmissionCheckbox = NSButton(checkboxWithTitle: "Accepted/Rejected windows", target: nil, action: nil)
    private var filterWindowAdmission = false
    private static let logFont = NSFont.userFixedPitchFont(ofSize: 11) ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let defaultAttrs: [NSAttributedString.Key: Any] = [.font: logFont, .foregroundColor: NSColor.labelColor]

    convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 750),
                  styleMask: [.titled, .utilityWindow, .closable, .miniaturizable, .resizable],
                  backing: .buffered, defer: false)
        setupWindow()
        setupView()
        // Keep the persisted frame key stable to preserve the user's window placement.
        setFrameAutosaveNameSafely("DebugWindow")
        Self.shared = self
    }

    private func setupWindow() {
        applySecondaryWindowChrome(NSLocalizedString("Debug Logs", comment: ""), hiddenTitlebar: false)
        minSize = NSSize(width: 400, height: 300)
    }

    private static func colorForLevel(_ level: LogLevel) -> NSColor {
        switch level {
            case .debug: return NSColor(calibratedRed: 0.0, green: 0.7, blue: 0.0, alpha: 1.0)
            case .info: return NSColor(calibratedRed: 0.0, green: 0.5, blue: 0.85, alpha: 1.0)
            case .warning: return NSColor(calibratedRed: 0.82, green: 0.62, blue: 0.0, alpha: 1.0)
            case .error: return NSColor(calibratedRed: 0.85, green: 0.15, blue: 0.3, alpha: 1.0)
        }
    }

    private static func colorDot(_ color: NSColor) -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).fill()
        image.unlockFocus()
        return image
    }

    private func setupView() {
        let filterLabel = NSTextField(labelWithString: "Log Level:")
        filterLabel.translatesAutoresizingMaskIntoConstraints = false
        filterControl.translatesAutoresizingMaskIntoConstraints = false
        filterControl.selectedSegment = 0
        filterControl.onAction = { [weak self] _ in self?.filterChanged() }
        for (i, level) in LogLevel.allCases.enumerated() {
            filterControl.setImage(Self.colorDot(Self.colorForLevel(level)), forSegment: i)
            filterControl.setImageScaling(.scaleProportionallyDown, forSegment: i)
        }
        windowAdmissionCheckbox.translatesAutoresizingMaskIntoConstraints = false
        windowAdmissionCheckbox.onAction = { [weak self] _ in self?.windowAdmissionFilterChanged() }
        let filterRow = NSStackView(views: [filterLabel, filterControl, windowAdmissionCheckbox])
        filterRow.translatesAutoresizingMaskIntoConstraints = false
        filterRow.orientation = .horizontal
        filterRow.spacing = 8
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.font = Self.logFont
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrollViewDidScroll),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        copyLogsButton.translatesAutoresizingMaskIntoConstraints = false
        copyLogsButton.bezelStyle = .rounded
        copyLogsButton.controlSize = .small
        copyLogsButton.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        copyLogsButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyLogsButton.imagePosition = .imageLeading
        copyLogsButton.onAction = { [weak self] _ in self?.copyAllLogs() }
        let clearLogsButton = NSButton(title: "Clear logs", target: nil, action: nil)
        clearLogsButton.translatesAutoresizingMaskIntoConstraints = false
        clearLogsButton.bezelStyle = .rounded
        clearLogsButton.controlSize = .small
        clearLogsButton.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        clearLogsButton.onAction = { [weak self] _ in self?.clearLogs() }
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(filterRow)
        container.addSubview(scrollView)
        container.addSubview(copyLogsButton)
        container.addSubview(clearLogsButton)
        contentView = container
        let padding: CGFloat = 12
        NSLayoutConstraint.activate([
            filterRow.topAnchor.constraint(equalTo: container.topAnchor, constant: padding),
            filterRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: padding),
            scrollView.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: padding),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -padding),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -padding),
            copyLogsButton.centerYAnchor.constraint(equalTo: filterRow.centerYAnchor),
            clearLogsButton.centerYAnchor.constraint(equalTo: filterRow.centerYAnchor),
            clearLogsButton.leadingAnchor.constraint(greaterThanOrEqualTo: filterRow.trailingAnchor, constant: 16),
            copyLogsButton.leadingAnchor.constraint(equalTo: clearLogsButton.trailingAnchor, constant: 24),
            copyLogsButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -padding),
        ])
    }

    private func startListening() {
        guard !isListening else { return }
        captureStartedAt = Date()
        Logger.setTap { [weak self] level, message, emittedAt in
            DispatchQueue.main.async { self?.appendEntry(level, message, emittedAt) }
        }
        // Capture every level, including tab-detection decisions, regardless of the CLI log level.
        Logger.minLevel = .debug
        isListening = true
    }

    private func stopListening() {
        guard isListening else { return }
        Logger.setTap(nil)
        Logger.minLevel = Logger.decideLevel()
        isListening = false
    }

    private func filterChanged() {
        guard let level = LogLevel(rawValue: filterControl.selectedSegment) else { return }
        selectedMinLevel = level
        rebuildText()
    }

    private func windowAdmissionFilterChanged() {
        filterWindowAdmission = windowAdmissionCheckbox.state == .on
        rebuildText()
    }

    private func shouldShowEntry(_ level: LogLevel, _ message: String) -> Bool {
        level.rawValue >= selectedMinLevel.rawValue &&
            (!filterWindowAdmission || message.contains("surface accepted") || message.contains("surface not admitted"))
    }

    private func attributedLine(_ text: String, _ level: LogLevel) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: Self.defaultAttrs)
        guard let range = text.range(of: level.word) else { return result }
        result.addAttribute(.foregroundColor, value: Self.colorForLevel(level),
                            range: NSRange(range, in: text))
        return result
    }

    private func rebuildText() {
        let result = NSMutableAttributedString()
        for (level, message) in entries where shouldShowEntry(level, message) {
            if result.length > 0 { result.append(NSAttributedString(string: "\n", attributes: Self.defaultAttrs)) }
            result.append(attributedLine(message, level))
        }
        textView.textStorage?.setAttributedString(result)
        textView.needsDisplay = true
        if isAutoScrolling {
            scrollToBottom()
        }
    }

    private func appendEntry(_ level: LogLevel, _ message: String, _ emittedAt: Date) {
        // Formatting and delivery are asynchronous; clearing must also discard pending older entries.
        guard isListening, emittedAt >= captureStartedAt else { return }
        entries.append((level, message))
        guard shouldShowEntry(level, message) else { return }
        let prefix = textView.string.isEmpty ? "" : "\n"
        textView.textStorage?.append(attributedLine(prefix + message, level))
        if isAutoScrolling {
            scrollToBottom()
        }
    }

    private func copyAllLogs() {
        // copy the full unfiltered buffer, so a shared log isn't missing lines hidden by the level filter
        let text = entries.map { $0.1 }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copyLogsButton.title = "Copied!"
        copyLogsButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        copyFeedbackTimer?.invalidate()
        copyFeedbackTimer = Timer.onMain(after: 1.2, mode: .default) { [weak self] in
            guard let self else { return }
            self.copyLogsButton.title = "Copy all"
            self.copyLogsButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        }
    }

    private func clearLogs() {
        captureStartedAt = Date()
        entries.removeAll()
        textView.textStorage?.setAttributedString(NSAttributedString())
        scrollView.contentView.setBoundsOrigin(.zero)
        isAutoScrolling = true
        resetCopyFeedback()
    }

    private func resetCopyFeedback() {
        copyFeedbackTimer?.invalidate()
        copyFeedbackTimer = nil
        copyLogsButton.title = "Copy all"
        copyLogsButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
    }

    private func scrollToBottom() {
        if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
        guard let documentView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let maxY = documentView.frame.height - clipView.bounds.height
        guard maxY > 0 else { return }
        isPerformingAutoScroll = true
        clipView.setBoundsOrigin(NSPoint(x: clipView.bounds.origin.x, y: maxY))
        isPerformingAutoScroll = false
    }

    // periphery:ignore:parameters notification - NotificationCenter selector signature
    @objc private func scrollViewDidScroll(_ notification: Notification) {
        guard !isPerformingAutoScroll,
              let documentView = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let contentHeight = documentView.frame.height
        let scrollOffset = clipView.bounds.origin.y + clipView.bounds.height
        isAutoScrolling = scrollOffset >= contentHeight - 1
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        startListening()
        super.makeKeyAndOrderFront(sender)
    }

    override func close() {
        stopListening()
        clearLogs()
        selectedMinLevel = .debug
        filterControl.selectedSegment = 0
        filterWindowAdmission = false
        windowAdmissionCheckbox.state = .off
        hideAppIfLastWindowIsClosed()
        super.close()
    }
}
