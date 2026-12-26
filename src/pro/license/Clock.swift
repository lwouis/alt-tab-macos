import Foundation

protocol Clock {
    var now: Date { get }
}

struct SystemClock: Clock {
    var now: Date {
        #if DEBUG
        if let now = QaLifecycleEnvironment.visualNow { return now }
        if QaLifecycleEnvironment.enabled, let now = QaLifecycleEnvironment.now { return now }
        return Date(timeIntervalSinceNow: QaLifecycleEnvironment.menuClockOffset)
        #else
        return Date()
        #endif
    }
}

#if DEBUG
enum QaLifecycleEnvironment {
    struct Session {
        let id: String
        var namespace: String { "\(App.bundleIdentifier).qa.lifecycle.\(id)" }

        init?(_ value: String) {
            guard let uuid = UUID(uuidString: value) else { return nil }
            id = uuid.uuidString
        }
    }

    private static let option = "--qa-lifecycle-session="
    static let session = CommandLine.arguments.first { $0.hasPrefix(option) }
        .flatMap { Session(String($0.dropFirst(option.count))) }
    static var enabled: Bool { session != nil }
    static var now: Date?
    static var visualNow: Date?
    static var menuClockOffset: TimeInterval = 0
}
#endif
