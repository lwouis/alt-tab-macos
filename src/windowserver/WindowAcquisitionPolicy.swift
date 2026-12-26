import Cocoa

enum WindowAcquisitionPolicy {
    struct Published<Element> {
        var requested = [CGWindowID: Element]()
        var unlisted = [CGWindowID: Element]()
        fileprivate(set) var coverage = SurfaceAcquisitionPolicy.Coverage.partial
    }

    // Finder can publish every minimized tab through AX while WindowServer lists only the selected window.
    static func matchPublished<Element>(_ elements: [Element], requested: Set<CGWindowID>,
                                        inventory: Set<CGWindowID>? = nil,
                                        coverage: SurfaceAcquisitionPolicy.Coverage = .complete,
                                        readID: (Element) -> CGWindowID?) -> Published<Element> {
        var result = Published<Element>(coverage: coverage)
        for element in elements {
            guard inventory != nil || result.requested.count < requested.count else { break }
            guard let id = readID(element), WindowNumber.isValid(id) else {
                result.coverage = .partial
                continue
            }
            if requested.contains(id) {
                if result.requested[id] == nil { result.requested[id] = element }
            } else if let inventory, !inventory.contains(id), result.unlisted[id] == nil {
                result.unlisted[id] = element
            }
        }
        return result
    }

    // On macOS 27.3 Finder publishes inactive minimized tabs as AXDialog.
    static func isMinimizedTab(_ row: WsRawWindow, pid: pid_t, role: String?, subrole: String?, spaces: [UInt64]?) -> Bool {
        row.pid == pid && row.parentWid == 0 && role == kAXWindowRole &&
            (subrole == kAXDialogSubrole || subrole == kAXStandardWindowSubrole) &&
            WsWindowState.isMinimized(row) && !WsWindowState.isVisible(row) && spaces?.isEmpty == true
    }
}

// AX publishes a list for the process. A burst of creations during one read needs only one further pass.
final class WindowDiscoveryQueue {
    typealias Read = ([Attempt], @escaping () -> Void) -> Void
    private let enqueue: (@escaping () -> Void) -> Void
    private let read: Read
    private lazy var batches = BatchCoalescer<CGWindowID>(enqueue: enqueue) { [weak self] ids, finish in
        guard let self else { return finish() }
        self.read(ids.map { self.begin($0) }, finish)
    }

    init(enqueue: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         read: @escaping Read) {
        self.enqueue = enqueue
        self.read = read
    }

    func request(_ ids: Set<CGWindowID>) {
        batches.request(ids)
    }

    final class Attempt {
        let wid: CGWindowID
        fileprivate let index: Int
        var delay: TimeInterval { Double(index) * 0.25 }

        fileprivate init(_ wid: CGWindowID, _ index: Int) {
            self.wid = wid
            self.index = index
        }
    }

    private var active = [CGWindowID: Attempt]()

    private func begin(_ wid: CGWindowID) -> Attempt {
        let attempt = Attempt(wid, active[wid]?.index ?? 0)
        active[wid] = attempt
        return attempt
    }

    func isCurrent(_ attempt: Attempt) -> Bool { active[attempt.wid] === attempt }

    func abandon(_ attempts: [Attempt]) {
        for attempt in attempts where isCurrent(attempt) { active[attempt.wid] = nil }
    }

    func failed(_ attempt: Attempt) -> Attempt? {
        guard isCurrent(attempt) else { return nil }
        guard attempt.index < 3 else { cancel(attempt.wid); return nil }
        let next = Attempt(attempt.wid, attempt.index + 1)
        active[attempt.wid] = next
        return next
    }

    func cancel(_ wid: CGWindowID) {
        batches.cancel(wid)
        active[wid] = nil
    }

    func listed(_ all: Set<CGWindowID>) {
        batches.retain(all)
        if !active.isEmpty { active = active.filter { all.contains($0.key) } }
    }
}
