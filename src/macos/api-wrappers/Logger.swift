import Foundation

enum LogLevel: Int, Comparable, CaseIterable {
    case debug = 0
    case info
    case warning
    case error

    static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }

    var word: String {
        switch self {
            case .debug: return "DEBG"
            case .info: return "INFO"
            case .warning: return "WARN"
            case .error: return "ERRO"
        }
    }

    var ansiColorStart: String {
        switch self {
            case .debug: return "\u{001B}[38;5;35m"
            case .info: return "\u{001B}[38;5;38m"
            case .warning: return "\u{001B}[38;5;178m"
            case .error: return "\u{001B}[38;5;197m"
        }
    }
}

class Logger {
    static let flag = "--logs="
    private static let threshold = Locked<LogLevel>(.error)
    static var minLevel: LogLevel {
        get { threshold.snapshot }
        set { threshold.snapshot = newValue }
    }
    // LaunchServices drops additional open --args when the app is already running. A separate log switch can silently leave a report incomplete.
    static var debugEnabled: Bool { minLevel <= .debug }
    typealias Listener = (LogLevel, String, Date) -> Void
    private static let tap = Locked<Listener?>(nil)
    private static let ansiReset = "\u{001B}[0m"
    private static let writeQueue = DispatchQueue(label: "Logger.writeQueue", qos: .utility)
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func initialize() {
        minLevel = decideLevel()
    }

    static func decideLevel() -> LogLevel {
        guard let arg = CommandLine.arguments.first(where: { $0.hasPrefix(flag) }) else { return .error }
        switch String(arg.dropFirst(flag.count)) {
            case "debug", "verbose": return .debug
            case "info": return .info
            case "warning": return .warning
            case "error": return .error
            default: return .error
        }
    }

    static func setTap(_ tap: Listener?) { self.tap.snapshot = tap }

    static func debug(_ message: () -> Any?, file: String = #fileID, function: String = #function, line: Int = #line) {
        emit(.debug, message, file, function, line)
    }

    static func info(_ message: () -> Any?, file: String = #fileID, function: String = #function, line: Int = #line) {
        emit(.info, message, file, function, line)
    }

    static func warning(_ message: () -> Any?, file: String = #fileID, function: String = #function, line: Int = #line) {
        emit(.warning, message, file, function, line)
    }

    static func error(_ message: () -> Any?, file: String = #fileID, function: String = #function, line: Int = #line) {
        emit(.error, message, file, function, line)
    }

    @inline(__always)
    private static func emit(_ level: LogLevel, _ message: () -> Any?, _ file: String, _ function: String, _ line: Int) {
        // Keep message parameters nonescaping: captured closures can otherwise be allocated before
        // this inline guard, even when the message is suppressed.
        guard level >= minLevel else { return }
        emitEnabled(level, message, file, function, line)
    }

    @inline(never)
    private static func emitEnabled(_ level: LogLevel, _ message: () -> Any?, _ file: String, _ function: String, _ line: Int) {
        let rendered = "\(message() ?? "nil")"
        let now = Date()
        let thread = threadName()
        // Move formatting + IO off the calling thread (typically main on the hot path).
        writeQueue.async {
            let fileName = (file as NSString).lastPathComponent
            // SwiftyBeaver console.format was: "$C$D{HH:mm:ss.SSS}$d $L$c $N.swift:$l $F $M"
            // with $M wrapped as "[\(threadName())] \(message())".
            let timestamp = dateFormatter.string(from: now)
            let head = "\(timestamp) \(level.word)"
            let body = "\(fileName):\(line) \(cleanFunctionName(function)) [\(thread)] \(rendered)"
            // Always emit ANSI colors — matches SwiftyBeaver's useTerminalColors=true behavior.
            // Modern terminals (Terminal.app, iTerm2, VS Code, etc.) all render them; logs piped
            // to files keep the codes harmlessly inline.
            print("\(level.ansiColorStart)\(head)\(ansiReset) \(body)")
            if let tap = tap.snapshot {
                // DebugLogsWindow already does its own per-level coloring; pass the uncolored line.
                tap(level, "\(head) \(body)", now)
            }
        }
    }

    private static func cleanFunctionName(_ s: String) -> String {
        guard let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")"), open < close else { return s }
        let args = s[s.index(after: open)..<close]
        if args.isEmpty || args.allSatisfy({ $0 == "_" || $0 == ":" }) {
            return "\(s[..<open])()"
        }
        return s
    }

    private static func threadName() -> String {
        if Thread.isMainThread { return "main" }
        if let name = Thread.current.name, !name.isEmpty { return name }
        let label = __dispatch_queue_get_label(nil)
        return String(cString: label, encoding: .utf8) ?? Thread.current.description
    }
}
