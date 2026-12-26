import Cocoa

enum Tooltips {
    // AppKit can leave tooltips onscreen after their window disappears.
    static func hideAll() {
        let selector = NSSelectorFromString("abortAllToolTips")
        if NSApp.responds(to: selector) {
            NSApp.perform(selector)
        }
    }
}
