import CoreGraphics

enum WindowFocusEvent {
    // WindowServer on macOS 14.7.4+ can read beyond the declared length (karinushka/paneru#123).
    private static let declaredLength: UInt8 = 0xF8
    static let bufferSize = 0x100
    private static let template: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: bufferSize)
        bytes[0x04] = declaredLength
        bytes[0x3A] = 0x10
        let offContentCoordinate = Double(300_000).bitPattern
        for offset in [0x10, 0x18, 0x20, 0x28] {
            store(offContentCoordinate, in: &bytes, at: offset)
        }
        return bytes
    }()

    private static func store<Value: UnsignedInteger & FixedWidthInteger>(_ value: Value, in bytes: inout [UInt8], at offset: Int) {
        for index in 0..<MemoryLayout<Value>.size {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
        }
    }

    static func post(windowId: CGWindowID, leftButtonDown: Bool, send: (UnsafeMutablePointer<UInt8>) -> Void) {
        var bytes = template
        store(windowId, in: &bytes, at: 0x3C)
        // A zero mask on the synthetic up makes CoreDrag end a file drag in the receiving app (#6214).
        bytes[0xC4] = leftButtonDown ? 1 : 0
        bytes[0x08] = 0x01
        send(&bytes)
        bytes[0x08] = 0x02
        send(&bytes)
    }
}
