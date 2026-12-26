enum ApplicationDiscriminator {
    // A service like com.apple.dock.etci can appear as an accessory. Activation policy can also change after launch.
    static func inspect(_ pid: pid_t, _ bundleId: String?) -> ApplicationKind {
        if bundleId == ApplicationKind.windowManagerBundleId { return .windowManager }
        guard pid.mayBeRunning else { return .exited }
        guard var psn = ProcessSerialNumber(pid: pid) else { return pid.isAlive() ? .unclassified : .exited }
        var info = ProcessInfoRec()
        info.processInfoLength = UInt32(MemoryLayout<ProcessInfoRec>.stride)
        guard GetProcessInformation(&psn, &info) == noErr else { return pid.isAlive() ? .unclassified : .exited }
        guard String(info.processType) == "XPC!" else { return .application }
        return isPasswords(bundleId) || isAndroidEmulator(bundleId, pid) ? .interactiveService : .backgroundService
    }

    private static func isPasswords(_ bundleIdentifier: String?) -> Bool {
        return bundleIdentifier == "com.apple.Passwords"
    }

    static func isAndroidEmulator(_ bundleIdentifier: String?, _ processIdentifier: pid_t) -> Bool {
        // NSRunningApplication exposes no bundle identifier for the Android emulator.
        if bundleIdentifier == nil,
           let executablePath = Sysctl.run([CTL_KERN, KERN_PROCARGS, processIdentifier]) {
            return executablePath.range(of: "qemu-system[^/]*$", options: .regularExpression, range: nil, locale: nil) != nil
        }
        return false
    }
}
