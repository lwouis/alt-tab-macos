import AppKit
import Darwin

if CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--license") }) {
    LicenseCLI.start()
}

#if DEBUG
if let cleanup = CommandLine.arguments.first(where: { $0.hasPrefix("--qa-lifecycle-cleanup=") }) {
    exit(QaLifecycle.cleanup(String(cleanup.dropFirst("--qa-lifecycle-cleanup=".count))))
}
#endif

if #available(macOS 27.3, *), CommandLine.arguments.dropFirst() == [AccessibilityPermission.Access.checkArgument] {
    exit(AccessibilityPermission.checkControlAccess().rawValue)
}

if let command = CliClient.detectCommand() {
    CliClient.sendCommandAndProcessResponse(command)
}

// SIGTRAP stops the thread at the trapping instruction. Returning to it would trap again.
signal(SIGTRAP) { s in
    emergencyExit("Exiting after receiving signal", s)
}
// TERM, INT and HUP bypass applicationWillTerminate. Draining pending captures avoids repeated consent prompts.
// A direct signal handler re-entered the runtime lock during logging on 1 of 76 quits. Ignore before installing each source.
let queuedSignals = [SIGTERM, SIGINT, SIGHUP]
// The main thread may be blocked when the application is asked to quit.
let signalQueue = DispatchQueue(label: "signals")
let signalSources = queuedSignals.map { s -> DispatchSourceSignal in
    signal(s, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: s, queue: signalQueue)
    let terminate: () -> Void = { emergencyExit("Exiting after receiving signal", s) }
    source.setEventHandler(handler: terminate)
    source.resume()
    return source
}
// posix_spawn can inherit a blocked signal mask. The same process then ignored TERM until the mask was cleared.
var handledMask = sigset_t()
sigemptyset(&handledMask)
(queuedSignals + [SIGTRAP]).forEach { sigaddset(&handledMask, $0) }
pthread_sigmask(SIG_UNBLOCK, &handledMask, nil)

NSSetUncaughtExceptionHandler { exception in
    emergencyExit("Exiting after receiving uncaught NSException", exception)
}

LicenseCLI.enterApplication()
App.shared.run()

func printStackTrace() {
    let stackSymbols = Thread.callStackSymbols
    for symbol in stackSymbols {
        print(symbol)
    }
}

// exit runs destructors while AppKit still uses the affected mutexes, causing “mutex lock failed”.
fileprivate func emergencyExit(_ logs: Any?...) {
    setNativeCommandTabEnabled(true)
    print(logs)
    printStackTrace()
    makeSureAllCapturesAreFinished()
    StapledTicket.restoreBeforeExit()
    fflush(nil)
    _exit(0)
}

func makeSureAllCapturesAreFinished() {
    if ActiveWindowCaptures.terminateAndWait(until: .now() + 5) == .timedOut {
        Logger.warning { "Window captures still outstanding after 5s at quit" }
    }
}
