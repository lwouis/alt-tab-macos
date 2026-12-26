import Cocoa

final class OnboardingPresentation {
    final class Page {
        enum Step { case shortcut, completion }
        let step: Step
        let announcesTrial: Bool
        let popover = AnchoredPopover()
        private var monitors = [Any]()

        fileprivate init(_ step: Step, announcesTrial: Bool) {
            self.step = step
            self.announcesTrial = announcesTrial
        }

        func observeShortcut(_ feedback: @escaping (NSEvent) -> Void) {
            guard step == .shortcut, monitors.isEmpty else { return }
            // Global monitors do not receive events delivered to AltTab.
            let events: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
            monitors = [
                NSEvent.addGlobalMonitorForEvents(matching: events) { feedback($0) },
                NSEvent.addLocalMonitorForEvents(matching: events) { feedback($0); return $0 },
            ].compactMap { $0 }
        }

        fileprivate func retire(afterFrame: Bool) {
            monitors.forEach { NSEvent.removeMonitor($0) }
            monitors.removeAll()
            if afterFrame {
                // A synchronous window-server round trip here would delay the switcher's first frame.
                popover.cancelPresentation()
                DispatchQueue.main.async { [popover] in popover.close() }
            } else {
                popover.close()
            }
        }
    }

    private enum Phase {
        case closed
        case showing(Page)
        case switching(announcesTrial: Bool)
        case settling(announcesTrial: Bool, MainQueueAction)
    }

    private var phase = Phase.closed
    private let schedule: (MainQueueAction) -> Void
    private let present: (Page) -> Void

    init(schedule: @escaping (MainQueueAction) -> Void = { $0.schedule(at: .now() + 1) },
         present: @escaping (Page) -> Void) {
        self.schedule = schedule
        self.present = present
    }

    var current: Page? {
        guard case .showing(let page) = phase else { return nil }
        return page
    }

    func begin(_ step: Page.Step, announcesTrial: Bool) {
        let page = Page(step, announcesTrial: announcesTrial)
        let previous = phase
        phase = .showing(page)
        retire(previous)
        if current === page { present(page) }
    }

    func switcherWasSummoned() {
        switch phase {
        case .closed, .switching: return
        case .settling(let trial, let pending):
            phase = .switching(announcesTrial: trial)
            pending.cancel()
        case .showing(let page):
            phase = .switching(announcesTrial: page.announcesTrial)
            page.retire(afterFrame: true)
        }
    }

    func switcherWasDismissed() {
        guard case .switching(let trial) = phase else { return }
        let pending = MainQueueAction { [weak self] in
            self?.begin(.completion, announcesTrial: trial)
        }
        phase = .settling(announcesTrial: trial, pending)
        schedule(pending)
    }

    func accept(_ page: Page) -> Bool {
        guard current === page, page.step == .completion else { return false }
        close()
        return true
    }

    func close() {
        let previous = phase
        phase = .closed
        retire(previous)
    }

    private func retire(_ previous: Phase) {
        switch previous {
        case .closed, .switching: break
        case .showing(let page): page.retire(afterFrame: false)
        case .settling(_, let pending): pending.cancel()
        }
    }
}
