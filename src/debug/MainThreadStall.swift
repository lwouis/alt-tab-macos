import Foundation

// Durations run until the next marker or the end of the run-loop turn. A nested marker ends its caller’s interval.
enum MainThreadStall {
    static let thresholdInMs = 16.0
    private struct Marker {
        let file: String
        let function: String
        let time: TimeInterval
    }

    private static var current: Marker?
    private static var observer: CFRunLoopObserver?

    static func step(file: String = #fileID, function: String = #function) {
        let now = ProcessInfo.processInfo.systemUptime
        closeOpenStep(now)
        current = Marker(file: file, function: function, time: now)
    }

    static func observe() {
        guard observer == nil else { return }
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
            closeOpenStep(ProcessInfo.processInfo.systemUptime)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func closeOpenStep(_ now: Double) {
        guard let marker = current else { return }
        current = nil
        let elapsedInMs = (now - marker.time) * 1000
        guard elapsedInMs >= thresholdInMs else { return }
        let name = "\((marker.file as NSString).lastPathComponent) \(marker.function)"
        Logger.warning { "\(name) blocked main for \(Int(elapsedInMs.rounded()))ms" }
    }
}
