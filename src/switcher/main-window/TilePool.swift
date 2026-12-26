import AppKit

enum TilePool {
    static let minimumSize = 20

    static func tilesToAdd(poolSize: Int, windowCount: Int, uiIsBuilt: Bool) -> Int {
        guard uiIsBuilt else { return 0 }
        return max(0, max(minimumSize, windowCount) - poolSize)
    }

    static func displayedTile<T: NSView>(in pool: [T], document: NSView?, at index: Int? = nil, matching: (T) -> Bool) -> T? {
        guard let document else { return nil }
        func isDisplayedMatch(_ tile: T) -> Bool { matching(tile) && tile.superview === document }
        if let index, pool.indices.contains(index), isDisplayedMatch(pool[index]) { return pool[index] }
        return pool.first(where: isDisplayedMatch)
    }
}
