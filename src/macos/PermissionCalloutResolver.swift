enum PermissionCalloutResolver {
    enum Features: CaseIterable {
        case thumbnails, previews, both

        init?(usesThumbnails: Bool, usesPreviews: Bool) {
            switch (usesThumbnails, usesPreviews) {
            case (true, true): self = .both
            case (true, false): self = .thumbnails
            case (false, true): self = .previews
            case (false, false): return nil
            }
        }
    }

    static func subject(_ status: RecordingStatus, using features: @autoclosure () -> Features?) -> Features? {
        status == .granted ? nil : features()
    }
}
