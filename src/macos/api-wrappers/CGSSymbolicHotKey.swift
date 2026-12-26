import Foundation

// The Dock intercepts both shortcuts before Carbon. AppKit handles Command–Backtick after Carbon, so it must remain available when AltTab is inactive.
enum CGSSymbolicHotKey: Int, CaseIterable {
    case commandTab = 1
    case commandShiftTab = 2
}
