#if DEBUG
import Cocoa
import ObjectiveC.runtime

// On macOS 27, beginSheet and endSheet blocked for 275 ms and 270 ms even with animationBehavior set to .none.
// Disabling animation on the sheet itself before presentation reduced these to 12 ms and 3 ms with identical pixels.
enum QaSheetAnimation {
    private static let selector = NSSelectorFromString("_setDisableSheetAnimation:")

    static func disable(on sheet: NSWindow?) {
        guard Preferences.qaPristine, let sheet, sheet.responds(to: selector),
              let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(sheet, selector, true)
    }
}
#endif
