import AppKit
import SystemConfiguration

enum LicenseCLI {
    // All GUI processes (including a restarting pair) hold a shared lock until
    // exit. A writer must exclude both another command and a concurrent launch.
    private static func openLock() -> Int32 {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return -1 }
        let path = String(cString: home) + "/Library/.com.lwouis.alt-tab-macos.license.lock"
        return open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    }

    static func enterApplication() {
        let fd = openLock()
        guard fd >= 0 else { return }
        while flock(fd, LOCK_SH) != 0 && errno == EINTR {}
    }

    private static func lock(_ op: LicenseOperation) throws {
        let fd = openLock()
        guard fd >= 0 else { throw LicenseOutcome.busy }
        if op == .status {
            guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw LicenseOutcome.busy }
            return
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            throw flock(fd, LOCK_SH | LOCK_NB) == 0 ? LicenseOutcome.appRunning : LicenseOutcome.busy
        }
        // Also recognize an older copy still running after an in-place update.
        if NSRunningApplication.runningApplications(withBundleIdentifier: App.bundleIdentifier)
            .contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            throw LicenseOutcome.appRunning
        }
    }

    private static func checkSession() throws {
        var console: uid_t = 0
        guard getuid() != 0, getuid() == geteuid(),
              SCDynamicStoreCopyConsoleUser(nil, &console, nil) != nil, console == getuid(),
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey] as? Bool == true,
              session[kCGSessionLoginDoneKey] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { throw LicenseOutcome.noSession }
    }

    private static func readKeys(_ op: LicenseOperation) throws -> [String] {
        guard op.keyCount > 0 else { return [] }
        guard isatty(STDIN_FILENO) == 0 else { throw LicenseOutcome.usage }
        var input = Data()
        var bytes = [UInt8](repeating: 0, count: 81)
        while input.count <= 80 {
            let count = read(STDIN_FILENO, &bytes, bytes.count)
            if count == 0 { return try op.parse(input) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw LicenseOutcome.usage }
            input.append(contentsOf: bytes.prefix(count))
        }
        throw LicenseOutcome.usage
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    @MainActor
    private static func command(_ op: LicenseOperation) throws -> LicenseCommand {
        guard prepareUnattendedKeychain() else { throw LicenseOutcome.keychain }
        guard let defaults = UserDefaults(suiteName: LicenseManager.defaultsSuiteName) else { throw LicenseOutcome.preferences }
        let store = SystemKeychain(service: LicenseManager.keychainService)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        let hardware = MachineFingerprint.platformUUID()
        let machine = { try MachineFingerprint.get(keychain: store, create: op != .status, hardware: { hardware }) }
        let api = RemoteLicenseClient(baseUrl: Endpoints.licenseApiBaseUrl, keychain: store, session: session,
                                      fingerprint: machine, trialStartDate: { nil })
        let manager = LicenseManager(clock: SystemClock(), keychain: store, api: api, defaults: defaults)
        return LicenseCommand(manager: manager, api: api, machine: machine)
    }

    private static var output: Int32 = -1

    static func start() -> Never {
        output = dup(STDOUT_FILENO)
        let sink = open("/dev/null", O_WRONLY)
        guard output >= 0, sink >= 0, dup2(sink, STDOUT_FILENO) >= 0, dup2(sink, STDERR_FILENO) >= 0 else { _exit(2) }
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limit) == 0 else { finish(.usage) }
        let args = CommandLine.arguments.dropFirst()
        guard args.count == 2, args.first == "--license", let op = LicenseOperation(rawValue: args.last ?? "") else { finish(.usage) }
        if op == .help { finish(.help) }
        if op == .version { finish(.version) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 35) { finish(.timeout) }
        Task { @MainActor in
            var command: LicenseCommand?
            do {
                try checkSession()
                let keys = try readKeys(op)
                try checkSession()
                try lock(op)
                let runner = try self.command(op)
                command = runner
                let outcome = try await runner.run(op, keys: keys)
                finish(outcome, binding: op == .status ? runner.binding : nil)
            } catch {
                finish(.failure(error), phase: command?.journal.phase)
            }
        }
        // Native license completions are delivered on the main queue.
        RunLoop.main.run()
        finish(.service)
    }

    private static func finish(_ result: LicenseOutcome, phase: String? = nil, binding: String? = nil) -> Never {
        var reply: [String: Any] = ["schema": 1, "code": result.code, "result": result.rawValue]
        if let phase { reply["phase"] = phase }
        if let binding {
            reply["binding"] = binding
            reply["identity"] = MachineFingerprint.platformUUID()?.isEmpty == false ? "hardware" : "local"
        }
        if result == .version || result == .help {
            reply["version"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            reply["operations"] = LicenseOperation.allCases.map(\.rawValue)
        }
        if result == .help {
            reply["usage"] = "AltTab --license OPERATION. help/version/status need no input. Otherwise pipe one expected key (rotate: old then new, resume: target), one per line, then EOF."
        }
        if var data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) {
            data.append(10)
            _ = data.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
        }
        _exit(result.code)
    }
}
