import Cocoa
import Sparkle

final class FeedbackWindow: NSWindow {
    private(set) static var shared: FeedbackWindow?
    private let composer = FeedbackComposer()
    private lazy var bugCard = FeedbackKindCard(symbol: .ladybug, iconTint: .systemRed,
        title: FeedbackComposer.Kind.bug.title, target: self, action: #selector(selectBug))
    private lazy var enhancementCard = FeedbackKindCard(symbol: .lightbulb, iconTint: .systemOrange,
        title: FeedbackComposer.Kind.enhancement.title, target: self, action: #selector(selectEnhancement))
    private lazy var picker = makePicker()

    override var canBecomeKey: Bool { SecondaryWindows.canBecomeKey }

    convenience init() {
        self.init(contentRect: .zero, styleMask: [.titled, .miniaturizable, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        applySecondaryWindowChrome(NSLocalizedString("Send feedback", comment: ""))
        setFrameAutosaveNameSafely("FeedbackWindow")
        Self.shared = self
        reset()
    }

    func reset() {
        stopWaitingForUpdate()
        composer.chooseKind()
        display(picker)
    }

    private func display(_ view: NSView) {
        contentView = view
        setContentSize(view.fittingSize)
    }

    private func makePicker() -> NSView {
        let header = MascotMessageView(title: NSLocalizedString("Send feedback", comment: ""),
            message: NSLocalizedString("Help improve AltTab", comment: ""))

        let cards = NSStackView(views: [bugCard, enhancementCard])
        cards.translatesAutoresizingMaskIntoConstraints = false
        cards.spacing = GridView.interPadding
        cards.orientation = .horizontal
        cards.distribution = .fillEqually

        let discussionsLink = HyperlinkLabel(
            NSLocalizedString("View existing discussions", comment: "") + " →",
            App.repository + "/issues")

        let view = GridView([
            [header],
            [cards],
            [discussionsLink],
        ])
        view.cell(atColumnIndex: 0, rowIndex: 2).xPlacement = .center
        return view.wrappedWithTitlebarPadding()
    }

    @objc private func selectEnhancement() { showForm(.enhancement) }

    @objc private func selectBug() {
        guard let check = composer.checkForUpdate() else { return }
        guard let controller = App.updaterController, let delegate = App.sparkleDelegate else {
            finishCheck(check, .unavailable)
            return
        }
        if let result = delegate.cachedResult { finishCheck(check, result); return }
        controller.startUpdater()
        guard !controller.updater.sessionInProgress else { finishCheck(check, .unavailable); return }
        bugCard.setLoading(NSLocalizedString("Check for updates…", comment: ""))
        enhancementCard.isEnabled = false
        delegate.onNextCheckCompletion = { [weak self] result in
            DispatchQueue.main.async { self?.finishCheck(check, result) }
        }
        controller.updater.checkForUpdateInformation()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finishCheck(check, delegate.cachedResult ?? .unavailable, timedOut: true)
        }
    }

    private func finishCheck(_ check: UUID, _ result: SparkleDelegate.UpdateCheckResult, timedOut: Bool = false) {
        switch result {
        case .updateAvailable(let item):
            guard composer.finishCheck(check, available: true) else { return }
            stopWaitingForUpdate()
            showUpdateAvailableAlert(item: item, check: check)
        case .upToDate, .unavailable:
            guard composer.finishCheck(check, available: false) else { return }
            if timedOut, App.sparkleDelegate?.cachedResult == nil { App.sparkleDelegate?.cachedResult = .unavailable }
            stopWaitingForUpdate()
            showForm(.bug)
        }
    }

    private func stopWaitingForUpdate() {
        App.sparkleDelegate?.onNextCheckCompletion = nil
        bugCard.setNormal()
        enhancementCard.isEnabled = true
    }

    private func showUpdateAvailableAlert(item: SUAppcastItem, check: UUID) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("A new version of AltTab is available", comment: "")
        let format = NSLocalizedString(
            "You're running v%1$@. v%2$@ is available. The bug you're seeing may already be fixed — please update first and check before reporting.",
            comment: "")
        alert.informativeText = LocalizedInstruction(format, [App.version, item.displayVersionString]).message { $0 }
        alert.addButton(withTitle: NSLocalizedString("Update now", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Report on current version", comment: ""))
        alert.present(attachedTo: self) { [weak self] response in
            guard let self, composer.acceptUpdateChoice(check) else { return }
            guard response == .alertFirstButtonReturn else { showForm(.bug); return }
            close()
            DispatchQueue.main.async {
                App.updaterController?.checkForUpdates(nil)
            }
        }
    }

    private func showForm(_ kind: FeedbackComposer.Kind) {
        guard let editor = composer.edit(kind) else { return }
        let headerLeft = MascotMessageView(title: kind.title, message: kind == .bug
            ? NSLocalizedString("What happened, and what did you expect?", comment: "")
            : NSLocalizedString("What would make AltTab more useful for you?", comment: ""))

        let goBack = NSButton(title: "← " + NSLocalizedString("Go back", comment: ""), target: self, action: #selector(goBackToPicker))
        goBack.bezelStyle = .recessed
        goBack.setButtonType(.momentaryPushIn)

        let header = NSStackView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.orientation = .horizontal
        header.alignment = .centerY
        header.addView(headerLeft, in: .leading)
        header.addView(goBack, in: .trailing)

        let sendButton = editor.send
        sendButton.target = self
        sendButton.action = #selector(sendCallback)
        let buttons = StackView([sendButton])
        buttons.spacing = GridView.interPadding
        let issueTitle = editor.title
        let body = editor.body
        let view = GridView([
            [header],
            [NSView()],
            [issueTitle],
            [body],
            [buttons],
        ])
        view.cell(atColumnIndex: 0, rowIndex: 0).xPlacement = .fill
        view.cell(atColumnIndex: 0, rowIndex: 4).xPlacement = .trailing
        display(view.wrappedWithTitlebarPadding())
        // Automatic Tab navigation loops on the same field across these nested grids.
        issueTitle.nextKeyView = body
        body.nextKeyView = sendButton
        sendButton.nextKeyView = goBack
        goBack.nextKeyView = issueTitle
        makeFirstResponder(issueTitle)
    }

    @objc private func goBackToPicker() { reset() }
    @objc func cancel(_ sender: Any?) { close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              event.charactersIgnoringModifiers == "\r",
              let send = composer.editor?.send, send.isEnabled else { return super.performKeyEquivalent(with: event) }
        send.performClick(nil)
        return true
    }

    @objc private func sendCallback() {
        guard let proposal = composer.proposal() else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("Your feedback will be submitted as a public GitHub issue.", comment: "")
        alert.informativeText = NSLocalizedString("A debug profile (versions, settings, hardware) is attached to help diagnose the issue.", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Create GitHub issue", comment: ""))
        let cancelButton = alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        cancelButton.keyEquivalent = "\u{1b}"
        alert.present(attachedTo: self) { [weak self] in
            if $0 == .alertFirstButtonReturn { self?.submit(proposal) }
        }
    }

    private func submit(_ proposal: FeedbackComposer.Submission) {
        guard composer.begin(proposal) else { return }
        guard let endpoint = URL(string: Endpoints.feedbackUrl),
              let request = try? proposal.request(to: endpoint, debugProfile: DebugProfile.make()) else {
            finish(proposal, status: nil, transportFailed: true)
            return
        }
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            let failed = error != nil
            DispatchQueue.main.async { self?.finish(proposal, status: status, transportFailed: failed) }
        }.resume()
    }

    private func finish(_ submitted: FeedbackComposer.Submission, status: Int?, transportFailed: Bool) {
        switch composer.finish(submitted, status: status, transportFailed: transportFailed) {
        case .close: close()
        case .keepEditing: break
        case .showFailure:
            Logger.error { "feedback POST failed, status \(status.map(String.init) ?? "unavailable")" }
            showSubmitFailureAlert()
        }
    }

    private func showSubmitFailureAlert() {
        guard isVisible else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Couldn't submit feedback", comment: "")
        alert.informativeText = NSLocalizedString("The server didn't accept the submission. Check your internet connection and try again — your draft is preserved.", comment: "")
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.present(attachedTo: self) { _ in }
    }

    override func close() {
        composer.close()
        stopWaitingForUpdate()
        hideAppIfLastWindowIsClosed()
        super.close()
    }
}

private extension FeedbackComposer.Kind {
    var title: String {
        switch self {
        case .bug: return NSLocalizedString("Report a bug", comment: "")
        case .enhancement: return NSLocalizedString("Suggest a change", comment: "")
        }
    }
}

private final class FeedbackKindCard: NSButton {
    private let iconView: NSView
    private let spinner: NSProgressIndicator
    private let titleLabel: NSTextField
    private let normalTitle: String

    init(symbol: Symbols, iconTint: NSColor, title: String, target: AnyObject?, action: Selector) {
        iconView = Self.makeIcon(symbol: symbol, tint: iconTint)
        let sp = NSProgressIndicator()
        sp.style = .spinning
        sp.controlSize = .regular
        sp.translatesAutoresizingMaskIntoConstraints = false
        sp.isDisplayedWhenStopped = false
        sp.isHidden = true
        spinner = sp

        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        label.alignment = .center
        titleLabel = label
        normalTitle = title

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        self.target = target
        self.action = action
        bezelStyle = .regularSquare
        isBordered = true
        imagePosition = .noImage
        self.title = ""

        let iconSlot = NSView()
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        iconSlot.addSubview(iconView)
        iconSlot.addSubview(spinner)
        NSLayoutConstraint.activate([
            iconSlot.widthAnchor.constraint(equalToConstant: 36),
            iconSlot.heightAnchor.constraint(equalToConstant: 36),
            iconView.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
        ])

        let stack = NSStackView(views: [iconSlot, titleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            widthAnchor.constraint(equalToConstant: 220),
            heightAnchor.constraint(equalToConstant: 130),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func setLoading(_ text: String) {
        iconView.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        titleLabel.stringValue = text
        isEnabled = false
    }

    func setNormal() {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        iconView.isHidden = false
        titleLabel.stringValue = normalTitle
        isEnabled = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point), hit === self || hit.isDescendant(of: self) {
            return self
        }
        return nil
    }

    private static func makeIcon(symbol: Symbols, tint: NSColor) -> NSView {
        let image = NSImage.fromSymbol(symbol, pointSize: 28)
        let iv = NSImageView(image: image)
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.contentTintColor = tint
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.fit(36, 36)
        return iv
    }
}
