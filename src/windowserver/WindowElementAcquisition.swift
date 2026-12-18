import Cocoa

/// Impure executor for `WindowAcquisitionPolicy`: resolve an `AXUIElement` for a WindowServer-discovered wid.
/// There is no wid->element API (RE-confirmed: the AX↔wid bridge is one-directional), so this enumerates the
/// owning app's window elements and matches by wid — one batched attribute read
/// (`windowsIncludingKeyAndMain`) covers the current Space plus the app's key/main window whatever Space that
/// is on, and the remote-token brute-force covers the rest. Physical events share the published list within each
/// process. Only the full inventory shares both reads. Mach IPC; call off the main thread. No
/// Specs/Tests triad (impure — verified at runtime). See README.md.
enum WindowElementAcquisition {
    /// **"Not found" and "could not ask" are different answers**, and one caller condemns a window on the
    /// first (`Applications.removeIfClosedAfterOrderOut`). Collapsing them into `nil` meant a busy app that
    /// failed to answer `kAXWindows` looked exactly like an app reporting the window gone, so a live window
    /// was removed from the switcher — the same mistake as reading a failed attribute read as "no role".
    enum Outcome: Equatable {
        /// the app listed its windows and this wid is among them
        case found(AXUIElement)
        /// the app answered, and this wid is NOT one of its windows: real evidence the window is gone
        case absent
        /// the app did not answer at all. No evidence either way; the caller must retry, never condemn.
        case noAnswer
    }

    static func published(_ wids: Set<CGWindowID>, pid: pid_t,
                          inventory: Set<CGWindowID>? = nil) -> WindowAcquisitionPolicy.Published<AXUIElement> {
        guard pid != AXUIElement.currentProcessPid, !wids.isEmpty else { return .init() }
        let app = AXUIElementCreateApplication(pid)
        let elements = (try? app.windowsIncludingKeyAndMain()) ?? []
        return WindowAcquisitionPolicy.matchPublished(elements, requested: wids,
            inventory: inventory) { try? $0.cgWindowId() }
    }

    /// Resolve one inventory pass's complete wid set for a process. The app's published windows are read
    /// once, then every wid they did not cover shares one remote-token traversal and one 250ms budget. Missing
    /// entries are not an absence verdict: the traversal is time-bounded, so the caller retains its existing
    /// retry policy.
    /// Takes the WindowServer rows rather than bare wids so the unresolved log can name each surface's level
    /// and tags: a repeatedly-unresolved surface is triaged by what it IS, and those two fields separate
    /// desktop furniture from a window the sweep is failing to reach.
    static func elements(for rows: [WsRawWindow], pid: pid_t,
                         inventory: Set<CGWindowID>?) -> WindowAcquisitionPolicy.Published<AXUIElement> {
        let wids = Set(rows.map { $0.wid })
        guard pid != AXUIElement.currentProcessPid, !wids.isEmpty else { return .init() }
        var result = published(wids, pid: pid, inventory: inventory)
        guard result.requested.count < wids.count else { return result }
        let missing = wids.subtracting(Set(result.requested.keys))
        result.requested.merge(AXUIElement.windowsByBruteForce(pid, missing)) { current, _ in current }
        let unresolved = rows.filter { result.requested[$0.wid] == nil }.sorted { $0.wid < $1.wid }
        if !unresolved.isEmpty {
            Logger.debug { "AX unavailable for physical surfaces (pid:\(pid) "
                + unresolved.map { "wid:\($0.wid) level:\($0.level) tags:0x\(String($0.tags, radix: 16))" }
                    .joined(separator: " ") + ")" }
        }
        return result
    }

    static func element(for wid: CGWindowID, pid: pid_t, route: WindowAcquisitionPolicy.Route) -> AXUIElement? {
        if case let .found(element) = outcome(for: wid, pid: pid, route: route) { return element }
        return nil
    }

    static func outcome(for wid: CGWindowID, pid: pid_t, route: WindowAcquisitionPolicy.Route) -> Outcome {
        guard pid != AXUIElement.currentProcessPid else { return .noAnswer }
        let app = AXUIElementCreateApplication(pid)
        // A failed read and an answered, empty list give different liveness verdicts.
        let published = try? app.windowsIncludingKeyAndMain()
        if let found = published?.first(where: { (try? $0.cgWindowId()) == wid }) {
            return .found(found)
        }
        guard route == .otherSpaceViaBruteForce else {
            return published == nil ? .noAnswer : .absent
        }
        if let result = AXUIElement.windowByBruteForce(pid, wid) { return .found(result) }
        Logger.debug { "AX unavailable for physical surface (pid:\(pid) wid:\(wid))" }
        // The sweep is time-budgeted, so exhausting it is not proof the window is gone either.
        return .noAnswer
    }
}
