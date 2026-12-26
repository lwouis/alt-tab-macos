import Cocoa
import ApplicationServices.HIServices.AXUIElement
import ApplicationServices.HIServices.AXValue
import ApplicationServices.HIServices.AXError
import ApplicationServices.HIServices.AXRoleConstants
import ApplicationServices.HIServices.AXAttributeConstants
import ApplicationServices.HIServices.AXActionConstants

extension AXUIElement {
    // The default AX messaging timeout is six seconds per call.
    private static let globalMessagingTimeoutInSeconds = Float(1)
    static func setGlobalTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), globalMessagingTimeoutInSeconds)
    }

    private func throwIfNotSuccess(_ result: AXError) throws -> Void {
        if result == .success { return }
        throw result == .cannotComplete ? AxError.appUnresponsive : AxError.noAnswer
    }
}

extension RemoteAXProcess {
    var application: AXUIElement { AXUIElementCreateApplication(pid) }
}

extension AXUIElement {
    private typealias CopyRemoteToken = @convention(c) (AXUIElement) -> Unmanaged<CFData>?
    private static let copyRemoteToken: CopyRemoteToken? = {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementRemoteTokenCreate") else { return nil }
        return unsafeBitCast(address, to: CopyRemoteToken.self)
    }()

    func id() -> AXUIElementID? {
        guard let data = Self.copyRemoteToken?(self)?.takeRetainedValue() else { return nil }
        return RemoteWindowToken.identifier(in: data)
    }

    private func windowNumberReply() -> (CGWindowID, AXError) {
        var id = CGWindowID(0)
        let result = _AXUIElementGetWindow(self, &id)
        return (id, result)
    }

    func cgWindowId() throws -> CGWindowID {
        let (id, result) = windowNumberReply()
        try throwIfNotSuccess(result)
        guard WindowNumber.isValid(id) else { throw AxError.noAnswer }
        return id
    }

    func publishedWindowID(isFinder: Bool) throws -> Lookup<CGWindowID> {
        let (id, result) = windowNumberReply()
        return try PublishedWindows.windowID(id, result: result, isFinder: isFinder) {
            let role = roleReply()
            try throwIfNotSuccess(role.status)
            return role.value as? String
        }
    }

    // AXRole remains readable for a live window even after it orders out. A timeout does not imply destruction.
    func liveness() -> AXError { roleReply().status }

    private func roleReply() -> (status: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, kAXRoleAttribute as CFString, &value)
        return (status, value)
    }

    func attributes(_ keys: [String]) throws -> AXAttributes {
        var values: CFArray?
        try throwIfNotSuccess(AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, [], &values))
        guard let array = values as? [CFTypeRef] else { throw AxError.noAnswer }
        return AXAttributes(keys, array)
    }

    private func walkChildren(pageSize: Int, mayRead: () -> Bool, visit: (AXUIElement) -> Bool?) -> AxChildrenTraversal.Result {
        AxChildrenTraversal.walk(pageSize: pageSize, mayRead: mayRead, count: {
            var count: CFIndex = 0
            guard AXUIElementGetAttributeValueCount(self, kAXChildrenAttribute as CFString, &count) == .success,
                  count >= 0 else { return nil }
            return Int(count)
        }, page: { offset, amount in
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(self, kAXChildrenAttribute as CFString, offset, amount, &values) == .success,
                  let elements = values as? [CFTypeRef], elements.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() })
                else { return nil }
            return elements as? [AXUIElement]
        }, visit: visit)
    }

    // Long-running apps have sparse, increasing element IDs. The deadline bounds the scan, including gaps.
    @discardableResult
    private static func bruteForceElements(_ pid: pid_t, from startId: AXUIElementID = 0, preferred: [AXUIElementID] = [],
                                           budgetMs: Double = AxTraversalPolicy.budgetMs, whileNeeded: @escaping () -> Bool = { true },
                                           _ inspect: (AXUIElement, () -> Bool) -> Bool) -> AXUIElementID {
        guard RemoteAXProcess(pid) != nil, whileNeeded(), pid.mayBeRunning, let token = RemoteWindowToken(pid) else { return startId }
        let timer = LightweightTimer()
        return AxTraversalPolicy.scan(from: startId, preferred: preferred, budget: budgetMs, elapsedMs: { timer.elapsedMilliseconds },
                                      whileNeeded: whileNeeded, candidate: { id in
            token.withIdentifier(id) { _AXUIElementCreateWithRemoteToken($0)?.takeRetainedValue() }
        }, inspect: inspect)
    }

    static func windowsByBruteForce(_ pid: pid_t, _ wids: Set<CGWindowID>,
                                    whileNeeded: @escaping () -> Bool = { true }) -> [CGWindowID: AXUIElement] {
        guard !wids.isEmpty else { return [:] }
        var remaining = wids
        var found = [CGWindowID: AXUIElement]()
        found.reserveCapacity(wids.count)
        bruteForceElements(pid, whileNeeded: whileNeeded) { candidate, mayStartIpc in
            guard mayStartIpc(), let wid = try? candidate.cgWindowId(), remaining.contains(wid), mayStartIpc()
                else { return false }
            let role = (try? candidate.attributes([kAXRoleAttribute]))?.role
            guard BruteForceWindowMatch.isTargetWindowRoot(candidateWid: wid, candidateRole: role, targetWid: wid) else { return false }
            found[wid] = candidate
            remaining.remove(wid)
            return remaining.isEmpty
        }
        return found
    }

    static func discoverInactiveTabs(_ pid: pid_t, reader: inout WindowServerQuery, published: [CGWindowID: AxReference],
                                     excluding: Set<CGWindowID>, titles: [String], from startId: AXUIElementID,
                                     preferred: [AXUIElementID], budgetMs: Double, adopt: (WsRawWindow, AXUIElement, String) -> Bool)
                                     -> (adopted: Int, nextId: AXUIElementID) {
        let timer = LightweightTimer()
        var seen = Set<CGWindowID>()
        var missing = MissingTabTitles(titles)
        func candidate(_ element: AXUIElement, _ mayStartIpc: () -> Bool) -> (CGWindowID, AXUIElement, String)? {
            guard let wid = InactiveTabScanPolicy.read(mayStartIpc, { try element.cgWindowId() }),
                  WindowNumber.isValid(wid), !excluding.contains(wid), !seen.contains(wid),
                  let a = InactiveTabScanPolicy.read(mayStartIpc, { try element.attributes([kAXSubroleAttribute, kAXTitleAttribute]) }),
                  a.subrole == kAXStandardWindowSubrole, let title = a.title, missing.needs(title) else { return nil }
            seen.insert(wid)
            return (wid, element, title)
        }
        func canRead() -> Bool { timer.elapsedMilliseconds < budgetMs }
        if !published.isEmpty && canRead() {
            let ids = published.keys.filter { !excluding.contains($0) }
            for raw in reader.query(ids) {
                guard canRead() else { return (missing.adopted, startId) }
                guard let element = published[raw.wid]?.value,
                      InactiveTabScanPolicy.read(canRead, { try element.cgWindowId() }) == raw.wid,
                      let a = InactiveTabScanPolicy.read(canRead, { try element.attributes([kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute]) }),
                      let title = a.title, missing.needs(title), canRead(),
                      WindowAcquisitionPolicy.isMinimizedTab(raw, pid: pid, role: a.role, subrole: a.subrole,
                          spaces: reader.windowSpaces(raw.wid)) else { continue }
                seen.insert(raw.wid)
                if missing.consider(title, adopt: { adopt(raw, element, title) }) { return (missing.adopted, startId) }
            }
        }
        if !preferred.isEmpty {
            var hints = [(CGWindowID, AXUIElement, String)]()
            var requested = missing
            _ = bruteForceElements(pid, from: .max, preferred: preferred, budgetMs: budgetMs - timer.elapsedMilliseconds) { element, mayStartIpc in
                guard let hint = candidate(element, mayStartIpc) else { return false }
                hints.append(hint)
                return requested.consider(hint.2) { true }
            }
            if missing.confirmHints(hints, mayStart: { timer.elapsedMilliseconds < budgetMs }, query: { ids in
                Dictionary(reader.query(ids).map { ($0.wid, $0) }, uniquingKeysWith: { first, _ in first })
            }, adopt: adopt) { return (missing.adopted, startId) }
            guard timer.elapsedMilliseconds < budgetMs else { return (missing.adopted, startId) }
        }
        let nextId = bruteForceElements(pid, from: startId, budgetMs: budgetMs - timer.elapsedMilliseconds) { element, mayStartIpc in
            guard let (wid, _, title) = candidate(element, mayStartIpc) else { return false }
            return missing.consider(title) {
                guard mayStartIpc(), let raw = reader.query([wid]).first else { return false }
                return adopt(raw, element, title)
            }
        }
        return (missing.adopted, nextId)
    }
}

extension AXUIElement {
    // Some apps silently rebuild their AX nodes. invalidUIElement can mean the same window needs a new node (#5586).
    @discardableResult
    func raiseWindow() -> AXError {
        return AXUIElementPerformAction(self, kAXRaiseAction as CFString)
    }

    func setAttribute(_ key: String, _ value: Any) throws {
        try throwIfNotSuccess(AXUIElementSetAttributeValue(self, key as CFString, value as CFTypeRef))
    }

    func performAction(_ action: String) throws {
        try throwIfNotSuccess(AXUIElementPerformAction(self, action as CFString))
    }

    private static let tabGroupDirectChildPageSize = 64
    private static let tabButtonPageSize = 128
    private static let tabGroupTraversalBudgetMs: Double = 250

    // Only direct children identify windowed tabs reliably. Fullscreen tab bars can live in another window (Terminal, TextEdit). Descending into groups only in apps that expose them can steal windowed tabs with a matching title. Finder rebuilds buttons on Cmd+T and they all report the selected window’s ID.
    func tabGroupObservation() -> TabGroupObservation {
        let timer = LightweightTimer()
        let mayRead = { !timer.hasElapsed(milliseconds: Self.tabGroupTraversalBudgetMs) }
        var observation = TabGroupObservation.unknown
        var complete = true
        let result = walkChildren(pageSize: Self.tabGroupDirectChildPageSize, mayRead: mayRead) { child in
            guard let role = try? child.attributes([kAXRoleAttribute]).role else {
                complete = false
                return false
            }
            guard role == "AXTabGroup" else { return false }
            var titles = [String]()
            let tabs = child.walkChildren(pageSize: Self.tabButtonPageSize, mayRead: mayRead) { tab in
                guard let attributes = try? tab.attributes([kAXSubroleAttribute, kAXTitleAttribute])
                    else { return nil }
                let subrole = attributes.subroleRead
                guard subrole.isKnown else { return nil }
                if subrole.value == "AXTabButton" {
                    let title = attributes.titleRead
                    guard title.isKnown else { return nil }
                    titles.append(title.value ?? "")
                }
                return false
            }
            if tabs == .complete {
                observation = titles.count >= 2 ? .group(titles: titles, token: child.id()) : .standalone
            }
            return true
        }
        return result == .complete && complete ? .standalone : observation
    }
}

typealias AXUIElementID = UInt64
