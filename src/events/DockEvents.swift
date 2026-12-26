import Foundation

enum DockEvents {
    private static let current = Locked<AxSubscription?>(nil)

    static func observe(_ dockPid: pid_t) {
        guard let remote = RemoteAXProcess(dockPid) else { return }
        var observer: AXObserver?
        let result = AXObserverCreate(dockPid, handleEvent, &observer)
        guard result == .success, let observer else {
            Logger.debug { "Dock observer unavailable: \(result.rawValue)" }
            return
        }
        let subscription = AxSubscription(observer: observer, element: remote.application)
        guard let loop = BackgroundWork.missionControlThread?.runLoop else { return }
        if let previous = current.snapshot {
            CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(previous.observer), .commonModes)
        }
        current.snapshot = subscription
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(observer), .commonModes)
        for notification in MissionControlState.allCases {
            AXCallScheduler.shared.schedule(key: .dock(notification), context: "dock", pid: dockPid) {
                guard current.snapshot?.observer === subscription.observer else { return }
                switch subscription.subscribe(to: notification.rawValue) {
                case .success, .notificationAlreadyRegistered, .notificationUnsupported, .notImplemented: break
                default: throw AxError.appUnresponsive
                }
            }
        }
    }

    private static let handleEvent: AXObserverCallback = { observer, _, name, _ in
        guard let thread = BackgroundWork.missionControlThread else { return }
        thread.preconditionIsCurrent()
        guard current.snapshot?.observer === observer,
              let state = MissionControlState(rawValue: name as String) else { return }
        MissionControl.setState(state)
    }
}
