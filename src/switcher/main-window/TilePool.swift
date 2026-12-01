import AppKit

/// A tile bakes the switcher's appearance (title font,
/// image shadows) in when it is built, and `Appearance` holds placeholder values (a 3pt font, red shadows)
/// until launch applies the real ones right before building the switcher UI. Windows start arriving earlier:
/// the WindowServer tap is installed ahead of the permission gate, which resumes launch asynchronously. So
/// no tile is built before the UI, and the UI's first pool covers every window already known.
enum TilePool {
    static let minimumSize = 20

    static func tilesToAdd(poolSize: Int, windowCount: Int, uiIsBuilt: Bool) -> Int {
        guard uiIsBuilt else { return 0 }
        return max(0, max(minimumSize, windowCount) - poolSize)
    }

    /// A filtered slot can stay bound to the same window that another slot now displays.
    static func displayedTile<T: NSView>(in pool: [T], document: NSView?, at index: Int? = nil, matching: (T) -> Bool) -> T? {
        guard let document else { return nil }
        func isDisplayedMatch(_ tile: T) -> Bool { matching(tile) && tile.superview === document }
        if let index, pool.indices.contains(index), isDisplayedMatch(pool[index]) { return pool[index] }
        return pool.first(where: isDisplayedMatch)
    }
}
