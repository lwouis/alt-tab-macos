import Foundation

struct PreferencesPersistenceProbe {
    enum FileState: Equatable {
        case writable, symbolicLink, unwritable
    }

    private(set) var symlinkedPaths = [String]()
    private(set) var unwritablePaths = [String]()

    init?(_ paths: [String], inspect: (String) -> Lookup<FileState> = inspect) {
        for path in paths {
            switch inspect(path) {
            case .absent, .unknown, .present(.writable): continue
            case .present(.symbolicLink): symlinkedPaths.append(path)
            case .present(.unwritable): unwritablePaths.append(path)
            }
        }
        guard !symlinkedPaths.isEmpty || !unwritablePaths.isEmpty else { return nil }
    }

    // cfprefsd can serve a cached write even when it cannot persist it through a symlink.
    static func inspect(_ path: String) -> Lookup<FileState> {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard let type = attributes[.type] as? FileAttributeType else { return .unknown }
            if type == .typeSymbolicLink { return .present(.symbolicLink) }
            guard type == .typeRegular else { return .unknown }
            if access(path, W_OK) == 0 { return .present(.writable) }
            switch errno {
            case ENOENT: return .absent
            case EPERM, EACCES, EROFS: return .present(.unwritable)
            default: return .unknown
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .absent
        } catch {
            return .unknown
        }
    }
}
