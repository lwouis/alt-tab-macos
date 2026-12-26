import Cocoa

extension CGWindowID {
    func title() -> String? {
        cgProperty("kCGSWindowTitle", String.self)
    }

    private func cgProperty<T>(_ key: String, _ type: T.Type) -> T? {
        var value: AnyObject?
        guard CGSCopyWindowProperty(CGS_CONNECTION, self, key as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
