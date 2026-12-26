import Cocoa

enum ProcessCallScheduler {
    // Two concurrent inspections drained the startup burst in under a second.
    private static let queue = BackgroundWork.processQueue

    static func frontmostPid(_ thenMain: @escaping (pid_t?) -> Void) {
        queue.addOperation {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            DispatchQueue.main.async { thenMain(pid) }
        }
    }

    static func inspect(_ pid: pid_t, _ bundleId: String?, thenMain: @escaping (ApplicationKind) -> Void) {
        queue.addOperation {
            let verdict = ApplicationDiscriminator.inspect(pid, bundleId)
            DispatchQueue.main.async { thenMain(verdict) }
        }
    }
}
