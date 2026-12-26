import Cocoa

typealias ActionClosure = (NSControl) -> Void

private final class ControlAction {
    let closure: ActionClosure

    init(_ closure: @escaping ActionClosure) { self.closure = closure }

    @objc func performAction(_ sender: NSControl) { closure(sender) }
}

private var handle: UInt8 = 0

extension NSControl {
    var onAction: ActionClosure? {
        get {
            return (objc_getAssociatedObject(self, &handle) as? ControlAction)?.closure
        }
        set {
            if let newValue {
                let handler = ControlAction(newValue)
                objc_setAssociatedObject(self, &handle, handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                action = #selector(ControlAction.performAction(_:))
                target = handler
            } else {
                objc_setAssociatedObject(self, &handle, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                action = nil
                target = nil
            }
        }
    }
}

extension NSWindow {
    // AppKit immediately applies the saved window and screen frames. A non-finite edge or one outside Int32 raises NSInternalInconsistencyException.
    static func isValidPersistedFrame(_ string: String) -> Bool {
        let fields = string.split(separator: " ")
        guard fields.count == 4 || fields.count == 8 else { return false }
        let bounds = Double(Int32.min)...Double(Int32.max)
        for i in stride(from: 0, to: fields.count, by: 4) {
            guard let x = Double(fields[i]), let y = Double(fields[i + 1]),
                  let w = Double(fields[i + 2]), let h = Double(fields[i + 3]),
                  bounds.contains(x), bounds.contains(y), bounds.contains(w), bounds.contains(h),
                  w >= 0, h >= 0, bounds.contains(x + w), bounds.contains(y + h) else { return false }
        }
        return true
    }
}

enum ProcessStatus { case running, zombie }

extension pid_t {
    // NSRunningApplication.isTerminated can lag a removal by 1–3 s on macOS 27. A reported PID of -1 would signal every accessible process.
    func isAlive() -> Bool {
        guard self > 0 else { return false }
        return kill(self, 0) == 0 || errno == EPERM
    }

    var mayBeRunning: Bool {
        switch processStatus {
        case .absent, .present(.zombie): false
        case .present(.running): true
        case .unknown: isAlive()
        }
    }

    var processStatus: Lookup<ProcessStatus> {
        guard self > 0 else { return .absent }
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, self]
        guard sysctl(&mib, u_int(mib.count), &kinfo, &size, nil, 0) == 0 else {
            return errno == ESRCH ? .absent : .unknown
        }
        guard size > 0 else { return .absent }
        guard size == MemoryLayout<kinfo_proc>.stride, kinfo.kp_proc.p_pid == self else { return .unknown }
        return kinfo.kp_proc.p_stat == SZOMB ? .present(.zombie) : .present(.running)
    }
}

extension NSView {
    // Dynamic colors outside draw or updateLayer resolve against NSAppearance.current, which can differ from this view’s appearance.
    func withDrawingAppearance(_ block: () -> Void) {
        effectiveAppearance.performAsCurrentDrawingAppearance(block)
    }
}

extension NSView {
    func fit() {
        addOrUpdateConstraint(widthAnchor, fittingSize.width)
        addOrUpdateConstraint(heightAnchor, fittingSize.height)
    }

    func fit(_ width: CGFloat, _ height: CGFloat) {
        addOrUpdateConstraint(widthAnchor, width)
        addOrUpdateConstraint(heightAnchor, height)
    }

    func addOrUpdateConstraint(_ anchor: NSLayoutDimension, _ constant: CGFloat) {
        if let constraint = (constraints.first { $0.firstAnchor == anchor && $0.secondAnchor == nil }) {
            constraint.constant = constant
        } else {
            anchor.constraint(equalToConstant: constant).isActive = true
        }
    }

    func observeWindowKeyChanges(replacing previous: [NSObjectProtocol], _ onChange: @escaping () -> Void) -> [NSObjectProtocol] {
        previous.forEach { NotificationCenter.default.removeObserver($0) }
        guard let window = window else { return [] }
        return [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.observeOnMain(name, object: window, onChange)
        }
    }
}

func deliverOnMain(_ action: @escaping () -> Void) {
    if Thread.isMainThread { action() }
    else { DispatchQueue.main.async(execute: action) }
}

func deliverOnMain(retaining owner: AnyObject, _ action: @escaping () -> Void) {
    deliverOnMain { withExtendedLifetime(owner, action) }
}

extension NotificationCenter {
    func observeOnMain(_ name: Notification.Name, object: Any? = nil,
                       _ action: @escaping () -> Void) -> NSObjectProtocol {
        addObserver(forName: name, object: object, queue: nil) { _ in deliverOnMain(action) }
    }
}

func observeUI<Source: NSObject, Value>(_ source: Source, _ key: KeyPath<Source, Value>,
                                        initial: Bool = false,
                                        change: @escaping (Source) -> Void) -> NSKeyValueObservation {
    let notify: () -> Void = { [weak source] in
        if let source { change(source) }
    }
    return source.observe(key, options: initial ? [.initial, .new] : [.new]) { _, _ in deliverOnMain(notify) }
}

enum SystemString: String {
    case prompt = "kAXTrustedCheckOptionPrompt"
    case target = "kAXTrustedCheckOptionTargetBundleIdentifier"
    case all = "kAXTrustedCheckTargetAllApplications"
    case loginItems = "kLSSharedFileListSessionLoginItems"

    var value: CFString? {
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        return dlsym(handle, rawValue)?.load(as: Unmanaged<CFString>?.self)?.takeUnretainedValue()
    }
}

enum Lookup<Value> {
    case unknown, absent, present(Value)

    init(_ known: Value?) {
        self = known.map(Self.present) ?? .absent
    }

    var value: Value? {
        if case .present(let value) = self { return value }
        return nil
    }

    var isKnown: Bool {
        if case .unknown = self { return false }
        return true
    }

    func preserving(_ previous: @autoclosure () -> Value?) -> Value? {
        isKnown ? value : previous()
    }

    mutating func resolve(_ read: () -> Self) -> Self {
        if case .unknown = self { self = read() }
        return self
    }
}

extension Lookup: Equatable where Value: Equatable {}
// The Hebrew OK label can also begin the Allow label. Both visual and spoken instructions use the argument positions.
struct LocalizedInstruction<Control> {
    enum Part {
        case text(String)
        case control(Control)
    }

    let lines: [[Part]]

    init(_ template: String, _ controls: [Control]) {
        var next = 0
        lines = template.components(separatedBy: "\n").map { line in
            var parts = [Part]()
            var rest = line[...]
            while let marker = rest.firstIndex(of: "%") {
                if marker > rest.startIndex { parts.append(.text(String(rest[..<marker]))) }
                rest = rest[marker...]
                let index: Int
                if rest.hasPrefix("%1$@") { index = 0; rest = rest.dropFirst(4) }
                else if rest.hasPrefix("%2$@") { index = 1; rest = rest.dropFirst(4) }
                else if rest.hasPrefix("%@") { index = next; next += 1; rest = rest.dropFirst(2) }
                else {
                    parts.append(.text("%"))
                    rest = rest.dropFirst(rest.hasPrefix("%%") ? 2 : 1)
                    continue
                }
                if controls.indices.contains(index) { parts.append(.control(controls[index])) }
            }
            if !rest.isEmpty { parts.append(.text(String(rest))) }
            return parts
        }
    }

    func message(title: (Control) -> String) -> String {
        lines.map { line in
            line.map { part in
                switch part {
                case .text(let string): string
                case .control(let item): title(item)
                }
            }.joined()
        }.joined(separator: "\n")
    }
}
