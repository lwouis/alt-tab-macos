struct AppIconRefresh {
    private(set) var generation: UInt64 = 0

    mutating func beginIfNeeded(appearanceChanged: Bool, sizeChanged: Bool) -> Bool {
        guard appearanceChanged || sizeChanged else { return false }
        generation += 1
        return true
    }

    func accepts(_ request: UInt64, hasImage: Bool) -> Bool {
        request == generation && hasImage
    }
}
