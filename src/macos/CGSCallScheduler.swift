import Cocoa

enum CGSCallScheduler {
    // A blocked WindowServer query must not starve AX focus reads.
    private static let queue = BackgroundWork.windowServerQueue

    static var pendingCallCount: Int { queue.operationCount }

    static func run(_ block: @escaping () -> Void) {
        queue.addOperation(block)
    }

    static func read(_ block: @escaping (inout WindowServerQuery) -> Void) {
        queue.addOperation { withWindowServer(block) }
    }

    // On macOS 26, both CG and SLS still described closed windows after 260 s while their owner lived. Only CG reports a failed query separately.
    static func existingWindowIds(among wids: [CGWindowID], thenMain: @escaping (Set<CGWindowID>?) -> Void) {
        queue.addOperation {
            let alive = rawExistingWindowIds(wids)
            DispatchQueue.main.async { thenMain(alive) }
        }
    }

    static func windowsInSpaces(_ spaceIds: [CGSSpaceID], thenMain: @escaping ([CGWindowID]) -> Void) {
        queue.addOperation {
            guard let wids = rawWindowsInSpaces(spaceIds, true) else { return }
            DispatchQueue.main.async { thenMain(wids) }
        }
    }
}

extension AXCallScheduler {
    func scheduleWindowRead(key: AxQuery, file: String = #file, function: String = #function, line: Int = #line,
                            context: String, pid: pid_t, onGiveUp: (() -> Void)? = nil,
                            _ block: @escaping (inout WindowServerQuery) throws -> Void) {
        schedule(key: key, file: file, function: function, line: line, context: context, pid: pid, onGiveUp: onGiveUp) {
            try withWindowServer(block)
        }
    }
}

extension WindowThumbnails {
    static func prepareScreenshot(_ key: CaptureDiscoveryKey, priority: Operation.QueuePriority,
                                  _ block: @escaping (inout WindowServerQuery) -> Void) {
        screenshotThrottler.throttleOrProceed(key: key, queue: BackgroundWork.screenshotsQueue, priority: priority) {
            withWindowServer(block)
        }
    }
}

// An inout borrow cannot escape the job. A noncopyable reader also prevents saving an alias for later.
private func withWindowServer(_ block: (inout WindowServerQuery) throws -> Void) rethrows {
    dispatchPrecondition(condition: .notOnQueue(.main))
    var reader = WindowServerQuery()
    try block(&reader)
}

struct WindowServerQuery: ~Copyable {
    fileprivate init() {}

    // The per-Space enumeration can miss a window that this direct lookup still locates (#5791).
    func windowSpaces(_ wid: CGWindowID) -> [CGSSpaceID]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return rawWindowSpaces(wid)
    }

    func windowsInSpaces(_ spaceIds: [CGSSpaceID], _ includeInvisible: Bool = true) -> [CGWindowID]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return rawWindowsInSpaces(spaceIds, includeInvisible)
    }

    func spacesByWindow(_ spaces: [CGSSpaceID]) -> [CGWindowID: [CGSSpaceID]]? {
        var map = [CGWindowID: [CGSSpaceID]]()
        for id in spaces {
            guard let windows = windowsInSpaces([id]) else { return nil }
            for wid in windows { map[wid, default: []].append(id) }
        }
        return map
    }
}

// On macOS 26, an empty array can mean a missing window or no Space. A NULL answer means the call failed.
fileprivate func rawWindowSpaces(_ wid: CGWindowID) -> [CGSSpaceID]? {
    return CGSCopySpacesForWindows(CGS_CONNECTION, CGSSpaceMask.all.rawValue, [wid] as CFArray) as? [CGSSpaceID]
}

fileprivate func rawExistingWindowIds(_ wids: [CGWindowID]) -> Set<CGWindowID>? {
    guard !wids.isEmpty else { return [] }
    guard wids.allSatisfy(WindowNumber.isValid) else { return nil }
    // This API takes pointer-sized integer IDs. Null callbacks keep CF from treating them as objects.
    let pointers = wids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
    guard let rawIds = pointers.withUnsafeBufferPointer({ buffer in
        CFArrayCreate(nil, UnsafeMutablePointer(mutating: buffer.baseAddress), buffer.count, nil)
    }) else { return nil }
    guard let descriptions = CGWindowListCreateDescriptionFromArray(rawIds) as? [[CFString: Any]] else { return nil }
    let ids = descriptions.compactMap { $0[kCGWindowNumber] as? CGWindowID }
    guard ids.count == descriptions.count, ids.allSatisfy(WindowNumber.isValid) else { return nil }
    return Set(ids)
}

fileprivate func rawWindowsInSpaces(_ spaceIds: [CGSSpaceID], _ includeInvisible: Bool) -> [CGWindowID]? {
    var setTags = 0
    var clearTags = 0
    var options = [.screenSaverLevel1000] as CGSCopyWindowsOptions
    if includeInvisible {
        options = [options, .invisible1, .invisible2]
    }
    return CGSCopyWindowsWithOptionsAndTags(CGS_CONNECTION, 0, spaceIds as CFArray, options.rawValue, &setTags, &clearTags) as? [CGWindowID]
}
