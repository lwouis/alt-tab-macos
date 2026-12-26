import Cocoa

class RunningApplicationsEvents {
    private static var appsObserver: NSKeyValueObservation?
    // Many helpers such as CompileAppleScript exit within 80 ms. A window event can still admit its owner immediately.
    private static let newAppDebounce = DispatchTimeInterval.milliseconds(250)

    static func observe() {
        guard appsObserver == nil else { return }
        // Workspace launch and termination notifications omit processes that can own windows.
        appsObserver = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new], changeHandler: { _, change in
            let launched = change.newValue
            let quit = change.oldValue
            deliverOnMain { handleEvent(launched: launched, quit: quit) }
        })
    }

    private static func handleEvent(launched: [NSRunningApplication]?, quit: [NSRunningApplication]?) {
        if let launched {
            Logger.debug { "launched:\(launched.map { $0.debugId() })" }
            debounceThenAddRunningApplications(launched)
        }
        if let quit {
            Logger.debug { "quit:\(quit.map { $0.debugId() })" }
            Applications.removeRunningApplications(quit)
        }
    }

    private static func debounceThenAddRunningApplications(_ launched: [NSRunningApplication]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + newAppDebounce) {
            let stillAlive = launched.filter { $0.processIdentifier.isAlive() }
            guard !stillAlive.isEmpty else { return }
            Applications.addRunningApplications(stillAlive)
        }
    }
}
