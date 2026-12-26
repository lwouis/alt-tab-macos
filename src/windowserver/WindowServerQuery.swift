import Cocoa

// The batch query costs ~84 µs idle but up to 27 ms during a Space transition.
// All fields are then read from the local snapshot.
extension WindowServerQuery {
    func query(_ wids: [CGWindowID]) -> [WsRawWindow] {
        snapshot(wids) ?? []
    }

    func snapshot(_ wids: [CGWindowID]) -> [WsRawWindow]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard !wids.isEmpty else { return [] }
        var guardrail = WindowQueryGuard(wids)
        guard !guardrail.ids.isEmpty,
              let result = SLSWindowQueryWindows(CGS_CONNECTION, guardrail.ids as CFArray, SLSWindowQueryOptions.titles)?.takeRetainedValue(),
              let iterator = SLSWindowQueryResultCopyWindows(result)?.takeRetainedValue() else { return nil }
        var out = [WsRawWindow]()
        out.reserveCapacity(guardrail.count)
        while guardrail.canReadAnotherRow && SLSWindowIteratorAdvance(iterator) {
            guard guardrail.beginRow() else { return nil }
            let wid = SLSWindowIteratorGetWindowID(iterator)
            guard guardrail.accepts(wid) else { return nil }
            out.append(WsRawWindow(
                wid: wid,
                pid: SLSWindowIteratorGetPID(iterator),
                attributes: SLSWindowIteratorGetAttributes(iterator),
                level: SLSWindowIteratorGetLevel(iterator),
                spaceTypeMask: SLSWindowIteratorGetSpaceTypeMask(iterator),
                title: SLSWindowIteratorCopyTitle(iterator)?.takeRetainedValue() as String? ?? "",
                parentWid: SLSWindowIteratorGetParentID(iterator),
                alpha: SLSWindowIteratorGetAlpha(iterator),
                bounds: SLSWindowIteratorGetBounds(iterator),
                tags: SLSWindowIteratorGetTags(iterator)
            ))
        }
        return out
    }
}
