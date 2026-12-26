import Cocoa

enum StartupRecovery {
    private static var policy = StartupRecoveryPolicy()
    private static var window: StartupRecoveryWindow?

    static var started: Bool { policy.started }
    static var isRecovering: Bool { policy.failed }
    static var hasAllInputs: Bool { policy.hasAllInputs }

    static func beginInstallation() -> Bool { policy.beginInstallation() }
    static func installed(_ input: RequiredInput) -> Bool { policy.installed(input) }

    private static func store() throws -> StartupRecoveryStore {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        var root = support.appendingPathComponent(App.bundleIdentifier)
        #if DEBUG
        if let session = QaLifecycle.session { root.appendPathComponent("qa/" + session.id) }
        #endif
        return StartupRecoveryStore(directory: root)
    }

    static func failed(_ reason: String) {
        precondition(Thread.isMainThread)
        guard policy.beginFailure() else { return }
        Logger.error { "Mandatory input unavailable: \(reason)" }
        ProTransitionManager.shared.suspendForRecovery()
        App.hideUi()
        KeyboardEvents.stopForRecovery()
        CursorEvents.stopForRecovery()
        TrackpadEvents.stopForRecovery()
        ScrollwheelEvents.stopForRecovery()
        BackgroundWork.recoveryQueue.addOperation {
            let record: StartupRecoveryRecord?
            do {
                record = try store().recordFailure()
            } catch {
                Logger.error { "Cannot persist recovery budget: \(error)" }
                record = nil
            }
            DispatchQueue.main.async { resume(after: record) }
        }
    }

    private static func resume(after record: StartupRecoveryRecord?) {
        assert(Thread.isMainThread)
        guard !App.isTerminating, let action = policy.recorded(record) else { return }
        switch action {
        case .showWindow: showWindow()
        case .restart(let delay):
            Logger.warning { "Input recovery attempt \(record?.failures)/3; restart in \(delay)s" }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !App.isTerminating, policy.beginScheduledRestart() else { return }
                App.restart()
            }
        }
    }

    static func becameReady() {
        precondition(Thread.isMainThread)
        guard policy.becameReady(at: ProcessInfo.processInfo.systemUptime) else { return }
        BackgroundWork.recoveryQueue.addOperation {
            guard let storage = try? store(), let record = try? storage.read() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + StartupRecoveryPolicy.stableInterval) {
                guard !App.isTerminating, policy.canClear(at: ProcessInfo.processInfo.systemUptime) else { return }
                BackgroundWork.recoveryQueue.addOperation {
                    do { try storage.clear(ifUnchanged: record.generation) }
                    catch { Logger.warning { "Cannot clear recovery budget: \(error)" } }
                }
            }
        }
    }

    static func retryManually() {
        precondition(Thread.isMainThread)
        guard !App.isTerminating, policy.beginManualRetry() else { return }
        BackgroundWork.recoveryQueue.addOperation {
            let result = Result { try store().retryManually() }
            DispatchQueue.main.async {
                guard !App.isTerminating else { return }
                if case .failure(let error) = result {
                    Logger.error { "Cannot reset recovery budget: \(error)" }
                    _ = policy.didReset(false)
                    return showWindow()
                }
                guard policy.didReset(true) else { return }
                window?.close()
                App.restart()
            }
        }
    }

    private static func showWindow() {
        guard !App.isTerminating else { return }
        if window == nil { window = StartupRecoveryWindow() }
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    #if DEBUG
    static var ready: Bool { policy.ready }
    static var observation: StartupRecoveryPolicy.Observation? {
        policy.observation(readFailures: recordedFailuresForQa)
    }

    private static func recordedFailuresForQa() throws -> Int {
        try store().read()?.failures ?? 0
    }

    static func configureForQa(control: String, recoverAfter: Int?) throws {
        guard let session = QaLifecycle.session else { return }
        try store().retryManually()
        guard let defaults = UserDefaults(suiteName: session.namespace) else { throw CocoaError(.fileWriteUnknown) }
        defaults.set(control, forKey: "qa.inputFailure")
        defaults.set(recoverAfter, forKey: "qa.inputRecoveryAfter")
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
    }

    static func shouldFail(_ control: RequiredInput) -> Bool {
        guard let session = QaLifecycle.session, let defaults = UserDefaults(suiteName: session.namespace),
              defaults.string(forKey: "qa.inputFailure") == control.rawValue else { return false }
        guard let count = try? recordedFailuresForQa() else { return true }
        let recoverAfter = defaults.object(forKey: "qa.inputRecoveryAfter") as? Int
        return recoverAfter.map { count < $0 } ?? true
    }
    #endif
}

final class StartupRecoveryWindow: NSWindow {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = "AltTab"
        let title = NSTextField(wrappingLabelWithString: NSLocalizedString("AltTab couldn’t start.", comment: ""))
        title.font = .boldSystemFont(ofSize: 15)
        let message = NSTextField(wrappingLabelWithString: NSLocalizedString("AltTab couldn’t access the keyboard or mouse. You can try again or quit AltTab.", comment: ""))
        let retry = NSButton(title: NSLocalizedString("Try again", comment: ""), target: self, action: #selector(retryClicked))
        retry.bezelStyle = .rounded
        retry.keyEquivalent = "\r"
        let quit = NSButton(title: String(format: NSLocalizedString("Quit %@", comment: ""), "AltTab"), target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quit.bezelStyle = .rounded
        quit.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [quit, retry])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [title, message, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let contentView else { return }
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -24),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    @objc private func retryClicked() { StartupRecovery.retryManually() }
}
