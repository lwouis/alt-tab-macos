import Cocoa
import Darwin
import Carbon.HIToolbox.TextInputSources

class DebugProfile {
    static let intraSeparator = ": "
    static let interSeparator = ", "
    static let bulletPoint = "* "
    static let nestedSeparator = "\n  " + bulletPoint

    // On macOS 26, resolving a default shortcut can call TIS and trap off the main queue.
    static func make() -> String {
        let tuples: [(String, String)] = [
            // The backend extracts the first three fields before the collapsible details.
            ("App", "\(App.name) v\(App.version)"),
            ("macOS", ProcessInfo.processInfo.operatingSystemVersionString),
            ("License", LicenseManager.shared.state.debugProfileLabel),
            ("App preferences", appPreferences()),
            ("Applications", String(Applications.list.count)),
            ("App icons", appIcons()),
            ("Windows", String(Windows.list.count)),
            ("OS architecture", Sysctl.run("hw.machine")),
            ("Locale", Locale.current.debugDescription),
            ("InputSource", inputSource()),
            ("Spaces", String(Spaces.idsAndIndexes.count)),
            ("Dark mode", UserDefaults.standard.string(forKey: "AppleInterfaceStyle") ?? "Light"),
            ("\"Displays have separate Spaces\"", NSScreen.screensHaveSeparateSpaces ? "checked" : "unchecked"),
            ("Hardware model", Sysctl.run("hw.model")),
            ("Screens", listLevel2(NSScreen.screens, screen)),
            ("CPU model", Sysctl.run("machdep.cpu.brand_string")),
            ("Memory size", ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .file)),
            ("Active CPU count", Sysctl.run("hw.activecpu", UInt.self).flatMap { (cpu: UInt) -> String in String(cpu) } ?? "nil"),
            ("Current CPU frequency", Sysctl.run("hw.cpufrequency", Int.self).map { (frequency: Int) -> String in String(format: "%.1f", Double(frequency) / Double(1_000_000_000)) + " Ghz" } ?? "nil"),
            ("Resource utilization", resourcesUtilization()),
        ]
        return listLevel1(tuples)
    }

    // Compare bitmap pixels with displayed points × scale to distinguish a small bitmap from a small source.
    private static func appIcons() -> String {
        let displayed = TilesView.layoutCache.geometry.iconSize.width
        let scale = NSScreen.preferred?.backingScaleFactor ?? 1
        let sources = Applications.list.lazy.compactMap { $0.iconSourcePixels }
        let sourceSizes: String
        if let smallest = sources.min(), let largest = sources.max() {
            sourceSizes = "min \(smallest)px, max \(largest)px"
        } else {
            sourceSizes = "none"
        }
        return listLevel3([
            ("bitmap", "\(Int(TilesPanel.appIconPixels))px"),
            ("displayed", "\(Int(displayed))pt @\(String(format: "%.2f", scale))x = \(Int(displayed * scale))px"),
            ("sources", sourceSizes),
        ])
    }

    private static func listLevel1(_ tuples: [(String, String)]) -> String {
        tuples.map { bulletPoint + $0.0 + intraSeparator + $0.1 }
            .joined(separator: "\n")
    }

    static func listLevel2<A>(_ array: [A], _ itemTransformationFn: (A) -> String) -> String {
        if array.count == 0 {
            return "0"
        }
        return String(array.count) + nestedSeparator + array
            .map { itemTransformationFn($0) }
            .joined(separator: nestedSeparator)
    }

    private static func listLevel3(_ attributes: [(String, String)]) -> String {
        return "{" + attributes
            .map { $0.0 + intraSeparator + $0.1 }
            .joined(separator: interSeparator)
            + "}"
    }

    private static func appPreferences() -> String {
        nestedSeparator + Preferences.all
            .sorted { $0.0 < $1.0 }
            .map { $0.key + intraSeparator + String(describing: $0.value) }
            .joined(separator: nestedSeparator)
    }

    private static func screen(_ screen: NSScreen) -> String {
        let frame = screen.frame
        return listLevel3([
            ("x", frame.origin.x.description),
            ("y", frame.origin.y.description),
            ("width", frame.size.width.description),
            ("height", frame.size.height.description),
            ("scale", String(format: "%.2f", screen.backingScaleFactor)),
            ("dpi", dpi(of: screen) ?? "unknown"),
        ])
    }

    private static func dpi(of screen: NSScreen) -> String? {
        guard let physicalMm = screen.measurements()?.physicalSize else { return nil }
        let pixelWidth = screen.frame.width * screen.backingScaleFactor
        let widthInches = physicalMm.width / 25.4
        return String(format: "%.0f", pixelWidth / widthInches)
    }

    private static func resourcesUtilization() -> String {
        let topOutput = Bash.command("top -pid " + String(ProcessInfo.processInfo.processIdentifier) + " -l 2 -stats \"cpu,mem,threads\" | tail -n 1") ?? ""
        let metrics = topOutput.split(separator: " ")
        if metrics.count >= 3 {
            return nestedSeparator + [
                "CPU\(intraSeparator)\(metrics[0])%",
                "Memory\(intraSeparator)\(metrics[1])",
                "Threads count\(intraSeparator)\(metrics[2])",
            ].joined(separator: nestedSeparator)
        }
        return ""
    }

    static func inputSource() -> String {
        return InputSourceEvents.currentInputSource()
    }
}
