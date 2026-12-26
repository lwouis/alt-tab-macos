import Cocoa

enum WindowElementAcquisition {
    static func published(_ wids: Set<CGWindowID>, pid: pid_t, batch: inout AxReadBatch,
                          inventory: Set<CGWindowID>? = nil) -> WindowAcquisitionPolicy.Published<AxReference> {
        guard !wids.isEmpty, let app = RemoteAXProcess(pid)?.application else { return .init() }
        guard let attributes = batch.read({ try app.attributes(PublishedWindows.attributes) }) else { return .init() }
        let windows = attributes.windows
        let focused = attributes.focusedRead
        let main = attributes.mainRead
        let elements = PublishedWindows.merge(windows: windows, focused: focused.value, main: main.value)
        let complete = windows != nil && focused.isKnown && main.isKnown
        return WindowAcquisitionPolicy.matchPublished(elements.map(AxReference.init), requested: wids,
            inventory: inventory, coverage: complete ? .complete : .partial) { element in
                batch.read { try element.value.cgWindowId() }
            }
    }

    // All missing windows share the traversal budget. Exhausting it or timing out never proves absence.
    static func elements(for rows: [WsRawWindow], pid: pid_t,
                         inventory: Set<CGWindowID>?) -> WindowAcquisitionPolicy.Published<AxReference> {
        let wids = Set(rows.map { $0.wid })
        guard RemoteAXProcess(pid) != nil, !wids.isEmpty else { return .init() }
        var batch = AxReadBatch()
        var result = published(wids, pid: pid, batch: &batch, inventory: inventory)
        guard !batch.timedOut, result.requested.count < wids.count else { return result }
        let missing = wids.subtracting(Set(result.requested.keys))
        result.requested.merge(AXUIElement.windowsByBruteForce(pid, missing).mapValues(AxReference.init)) { current, _ in current }
        let unresolved = rows.filter { result.requested[$0.wid] == nil }.sorted { $0.wid < $1.wid }
        if !unresolved.isEmpty {
            Logger.debug { "AX unavailable for physical surfaces (pid:\(pid) "
                + unresolved.map { "wid:\($0.wid) level:\($0.level) tags:0x\(String($0.tags, radix: 16))" }
                    .joined(separator: " ") + ")" }
        }
        return result
    }

    static func replacement(for generation: FocusGeneration) -> AXUIElement? {
        let wid = generation.target.wid
        let pid = generation.target.process.pid
        func needed() -> Bool { FocusIntents.shared.mayProceed(generation) }
        guard needed(), let app = RemoteAXProcess(pid)?.application else { return nil }
        var reads = AxReadBatch()
        let batch = reads.read { try app.attributes(PublishedWindows.attributes) }
        let published = PublishedWindows.lookup(wid, windows: batch?.windows, focused: batch?.focusedRead ?? .unknown,
                                               main: batch?.mainRead ?? .unknown, whileNeeded: { !reads.timedOut && needed() }) { element in
            reads.read { try .present(element.cgWindowId()) } ?? .unknown
        }
        if case .present(let element) = published { return element }
        guard !reads.timedOut, needed() else { return nil }
        return AXUIElement.windowsByBruteForce(pid, [wid], whileNeeded: needed)[wid]
    }
}
