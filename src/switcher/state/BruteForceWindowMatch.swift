import Cocoa

// The remote token carries a pid, a reserved word, the 'coco' tag and an unaligned 64-bit identifier.
// HIServices copies the token for each element. Reusing the buffer avoids allocations per candidate.
final class RemoteWindowToken {
    private static let offset = 12
    private static let length = offset + MemoryLayout<UInt64>.size
    private static let tag = Array("ococ".utf8)
    private let data: CFMutableData

    init?(_ pid: pid_t) {
        guard pid > 0, let data = CFDataCreateMutable(nil, Self.length) else { return nil }
        CFDataSetLength(data, Self.length)
        guard let base = CFDataGetMutableBytePtr(data) else { return nil }
        let bytes = UnsafeMutableRawBufferPointer(start: base, count: Self.length)
        bytes.storeBytes(of: pid, as: pid_t.self)
        bytes.storeBytes(of: UInt32.zero, toByteOffset: 4, as: UInt32.self)
        for (index, byte) in Self.tag.enumerated() { bytes[8 + index] = byte }
        self.data = data
    }

    static func identifier(in data: CFData) -> UInt64? {
        guard CFDataGetLength(data) == length else { return nil }
        let bytes = data as Data
        guard bytes[8..<offset].elementsEqual(tag) else { return nil }
        return bytes.suffix(MemoryLayout<UInt64>.size).reversed().reduce(0) { ($0 << 8) | UInt64($1) }
    }

    func withIdentifier<Value>(_ id: UInt64, _ read: (CFData) -> Value?) -> Value? {
        guard let base = CFDataGetMutableBytePtr(data) else { return nil }
        let bytes = UnsafeMutableRawBufferPointer(start: base, count: Self.length)
        bytes.storeBytes(of: id, toByteOffset: Self.offset, as: UInt64.self)
        return read(data)
    }
}

enum BruteForceWindowMatch {
    // _AXUIElementGetWindow also returns the parent’s ID on descendants. A Finder outline may precede its root.
    // Finder on macOS 27.3 publishes some minimized tab roots as AXDialog.
    static func isTargetWindowRoot(candidateWid: CGWindowID?, candidateRole: String?, targetWid: CGWindowID) -> Bool {
        candidateWid == targetWid && candidateRole == kAXWindowRole
    }

    // Merge All Windows freezes the old origins of absorbed tabs. Their own WindowServer rows can still report visible.
    // The tab bar changes window height, so size does not distinguish parents.
    static func isPlausibleInactiveTab(candidateWid: CGWindowID, candidate: CGRect, requester: CGRect?,
                                       otherWindowsOfApp: [(wid: CGWindowID, frame: CGRect)]) -> Bool {
        guard let requester else { return true }
        if samePosition(candidate, requester) { return true }
        return !otherWindowsOfApp.contains { $0.wid != candidateWid && samePosition(candidate, $0.frame) }
    }

    private static func samePosition(_ a: CGRect, _ b: CGRect) -> Bool {
        TabWindowOrigin.same(a.origin, b.origin)
    }
}
