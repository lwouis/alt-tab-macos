import Foundation

// macOS 27 re-registers the stapled ticket three times per screenshot. Moving it after
// launch reduced a 43-window refresh from 5.5 to 2.9 seconds on M5 (#6067).
// The signature excludes both CodeResources and Resources/*.lproj/locversion.plist.
// A quarantined copy made while the ticket is parked can require network access at first launch.
enum StapledTicket {
    enum Outcome: Equatable {
        case moved
        case nothingToDo
        case failed(Int32)
    }

    private static let queue = DispatchQueue(label: "stapled-ticket")

    static func parkInBackground() {
        queue.async { log("parked", park(Bundle.main.bundleURL)) }
    }

    // Drain in-flight captures before the synchronous restore to avoid overlapping permission checks.
    static func restoreBeforeExit() {
        queue.sync { log("restored", restore(Bundle.main.bundleURL)) }
    }

    static func park(_ bundle: URL) -> Outcome {
        move(stapledUrl(bundle), parkedUrl(bundle))
    }

    static func restore(_ bundle: URL) -> Outcome {
        move(parkedUrl(bundle), stapledUrl(bundle))
    }

    static func stapledUrl(_ bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/CodeResources")
    }

    static func parkedUrl(_ bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Resources/en.lproj/locversion.plist")
    }

    // RENAME_EXCL preserves any real localization file. Creating en.lproj would add a language.
    private static func move(_ from: URL, _ to: URL) -> Outcome {
        guard isTicket(from) else { return .nothingToDo }
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) != 0 else { return .moved }
        let error = errno
        return error == EEXIST || error == ENOENT ? .nothingToDo : .failed(error)
    }

    private static func isTicket(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("s8ch".utf8)
    }

    private static func log(_ verb: String, _ outcome: Outcome) {
        switch outcome {
            case .moved: Logger.info { "\(verb) the stapled notarization ticket" }
            case .nothingToDo: break
            case .failed(let error): Logger.info { "could not move the stapled notarization ticket: \(String(cString: strerror(error)))" }
        }
    }
}
