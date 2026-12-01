import Foundation

/// The switcher's grid, as arithmetic. Tiles of a fixed height and their own widths are laid left to right
/// (or right to left) until the next one would cross `widthMax`, then a new row starts. `TilesView` owns the
/// AppKit half — measuring a tile, assigning a frame, sizing the panel — and this owns the placement, so the
/// wrapping, the totals the panel is sized from, and the row centering can be pinned by unit tests at any
/// width, any tile size and either writing direction.
///
/// Coordinates are the document view's: y grows downward (`FlippedView`), origin at the top-left in LTR and
/// at the top-right in RTL.
enum TileGridLayout {
    struct Input {
        var widths: [CGFloat]
        var tileHeight: CGFloat
        var widthMax: CGFloat
        var padding: CGFloat
        var isLeftToRight: Bool

        init(widths: [CGFloat], tileHeight: CGFloat, widthMax: CGFloat, padding: CGFloat, isLeftToRight: Bool = true) {
            self.widths = widths
            self.tileHeight = tileHeight
            self.widthMax = widthMax
            self.padding = padding
            self.isLeftToRight = isLeftToRight
        }
    }

    struct Result: Equatable {
        /// One per input width, in the same order.
        var origins: [CGPoint]
        /// Input indexes, grouped by row. Always holds at least one row, empty input included.
        var rows: [[Int]]
        /// What the panel is sized from: the far edge of the widest run of tiles, and the bottom of the
        /// last row. Both include the padding that follows the tile.
        var maxX: CGFloat
        var maxY: CGFloat

        func forEachPosition(leftToRight: Bool, _ apply: (Int, Int, RowPosition) -> Void) {
            for (rowIndex, row) in rows.enumerated() {
                for (column, index) in row.enumerated() {
                    apply(index, rowIndex, RowPosition(column: column, count: row.count, leftToRight: leftToRight))
                }
            }
        }
    }

    struct RowPosition {
        let columnFromLeft: Int
        let count: Int

        init(column: Int, count: Int, leftToRight: Bool) {
            self.count = count
            columnFromLeft = leftToRight ? column : count - 1 - column
        }

        /// The label may extend into a neighbouring icon's space, up to twice its own tile width.
        /// At a physical edge it grows inward, including when the reading direction is RTL.
        func labelBounds(tileWidth: CGFloat, titleWidth: CGFloat, viewportWidth: CGFloat,
                         inset: CGFloat, edgePadding: CGFloat) -> (x: CGFloat, width: CGFloat) {
            let atLeft = columnFromLeft == 0
            let atRight = columnFromLeft == count - 1
            let edges = (atLeft ? 1 : 0) + (atRight ? 1 : 0)
            let padding = CGFloat(edges) * edgePadding
            let maximum = min(tileWidth * CGFloat(min(count, 2)), viewportWidth) - inset * 2
            var width = max(min(titleWidth, maximum), tileWidth) - padding
            if edges == 1 && titleWidth <= width - padding { width -= padding }
            if atLeft { return (edgePadding, width) }
            if atRight { return (tileWidth - width - edgePadding, width) }
            return (-max(0, (width - tileWidth) / 2), width)
        }
    }

    static func compute(_ input: Input) -> Result {
        var advance = input.padding
        var y = input.padding
        var maxX = CGFloat(0)
        var origins = [CGPoint]()
        var rows = [[Int]()]
        for (index, width) in input.widths.enumerated() {
            if !rows[rows.count - 1].isEmpty && (advance + width + input.padding).rounded(.down) > input.widthMax {
                rows.append([])
                advance = input.padding
                y = (y + input.tileHeight + input.padding).rounded(.down)
            }
            origins.append(CGPoint(x: advance, y: y))
            rows[rows.count - 1].append(index)
            advance = (advance + width + input.padding).rounded(.down)
            maxX = max(maxX, advance)
        }
        if !input.isLeftToRight {
            let rightEdge = max(input.widthMax, maxX)
            for i in origins.indices { origins[i].x = rightEdge - origins[i].x - input.widths[i] }
        }
        return Result(origins: origins, rows: rows, maxX: maxX, maxY: y + input.tileHeight + input.padding)
    }

    /// How far each row has to move along the writing direction to sit centered in `within`. Zero for a row
    /// that is already at least that wide, so a full row is never pulled backwards off the edge.
    static func centeringOffsets(rowWidths: [[CGFloat]], padding: CGFloat, within: CGFloat) -> [CGFloat] {
        rowWidths.map { row in
            guard !row.isEmpty else { return 0 }
            let rowWidth = padding + row.reduce(CGFloat(0)) { $0 + $1 + padding }
            return max(0, ((within - rowWidth) / 2).rounded())
        }
    }

    /// RTL origins start at the maximum layout width, before the panel shrinks to its content.
    static func rightToLeftCropOffset(layoutWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        max(0, layoutWidth - viewportWidth)
    }

    /// The auto size: the first candidate whose grid fits in `heightMax`, and the last candidate when none
    /// do. `measure` is called once for every candidate up to and including the chosen one, in order — the
    /// production caller applies the size to `Appearance` inside it before laying the grid out, so the
    /// appearance is left on the size this returns.
    static func firstSizeThatFits<Size>(_ candidates: [Size], heightMax: CGFloat, measure: (Size) -> CGFloat) -> Size? {
        for (position, candidate) in candidates.enumerated() {
            if measure(candidate) <= heightMax || position == candidates.count - 1 { return candidate }
        }
        return nil
    }

}
