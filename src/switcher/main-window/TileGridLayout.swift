import Foundation
import CoreGraphics

enum TileGridLayout {
    static func searchBar(visible: Bool, measure: () -> CGFloat) -> (height: CGFloat, reserved: CGFloat) {
        guard visible else { return (0, 0) }
        let height = measure()
        return (height, height + 10)
    }

    struct Source: Equatable {
        let size: CGSize?
        let isIcon: Bool
    }

    struct Metrics: Equatable {
        let thumbnailLimit: CGSize
        let minTileWidth: CGFloat
        let fixedContentWidth: CGFloat?
        let horizontalInsets: CGFloat
        let tileHeight: CGFloat
        let widthMax: CGFloat
        let padding: CGFloat
        let isLeftToRight: Bool
        var searchVisible = false
    }

    struct Plan {
        let sources: [Source]
        let metrics: Metrics
        let thumbnailSizes: [CGSize]
        let widths: [CGFloat]
        let layout: Result
        let viewportWidth: CGFloat

        init(_ sources: [Source], _ metrics: Metrics) {
            self.sources = sources
            self.metrics = metrics
            let sizes = sources.map { TileGridLayout.thumbnailSize($0, limit: metrics.thumbnailLimit) }
            thumbnailSizes = sizes
            let tileWidths = sizes.map {
                max(((metrics.fixedContentWidth ?? $0.width) + metrics.horizontalInsets).rounded(), metrics.minTileWidth).rounded()
            }
            widths = tileWidths
            var grid = compute(Input(widths: tileWidths, tileHeight: metrics.tileHeight, widthMax: metrics.widthMax,
                padding: metrics.padding, isLeftToRight: metrics.isLeftToRight))
            let minimum = (metrics.searchVisible || widths.isEmpty) ? min(metrics.widthMax, 320) : 0
            viewportWidth = max(min(grid.maxX, metrics.widthMax), minimum)
            let crop = metrics.isLeftToRight ? 0 : rightToLeftCropOffset(layoutWidth: metrics.widthMax, viewportWidth: viewportWidth)
            for row in grid.rows {
                let offset = centeringOffset(row.lazy.map { tileWidths[$0] }, padding: metrics.padding, within: viewportWidth)
                let shift = metrics.isLeftToRight ? offset : -crop - offset
                for index in row { grid.origins[index].x += shift }
            }
            layout = grid
        }

        func frame(at index: Int) -> CGRect {
            CGRect(origin: layout.origins[index], size: CGSize(width: widths[index], height: metrics.tileHeight))
        }

        func tiles(around viewport: CGRect) -> Range<Int> {
            guard !layout.origins.isEmpty, !viewport.isEmpty, viewport.minY.isFinite, viewport.maxY.isFinite else { return 0..<0 }
            let margin = metrics.tileHeight + metrics.padding
            let lower = firstOrigin(after: viewport.minY - margin - metrics.tileHeight)
            let upper = firstOrigin(after: viewport.maxY + margin)
            return lower..<upper
        }

        func tile(at point: CGPoint) -> Int? {
            guard point.x.isFinite, point.y.isFinite else { return nil }
            let bottom = metrics.tileHeight + 1
            guard point.y < layout.maxY + 1 else { return nil }
            let start = point.y < metrics.padding + bottom ? 0 : firstOrigin(after: point.y - bottom)
            for index in start..<layout.origins.count {
                let origin = layout.origins[index]
                guard origin.y <= point.y else { break }
                let leading = origin.x - (metrics.isLeftToRight ? 0 : 1)
                if point.x >= leading, point.x < leading + widths[index] + 1 { return index }
            }
            return nil
        }

        private func firstOrigin(after y: CGFloat) -> Int {
            var low = 0, high = layout.origins.count
            while low < high {
                let middle = low + (high - low) / 2
                if layout.origins[middle].y <= y { low = middle + 1 }
                else { high = middle }
            }
            return low
        }

        func matches(_ sources: [Source], _ metrics: Metrics) -> Bool {
            self.metrics == metrics && self.sources == sources
        }
    }

    static func thumbnailSize(_ source: Source, limit: CGSize) -> CGSize {
        guard let size = source.size, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              limit.width.isFinite, limit.height.isFinite, limit.width > 0, limit.height > 0 else { return .zero }
        if !source.isIcon, size.width < limit.width, size.height < limit.height { return size }
        let width, height: CGFloat
        if size.width / size.height > limit.width / limit.height {
            width = limit.width
            height = size.height * width / size.width
        } else {
            height = limit.height
            width = size.width * height / size.height
        }
        guard width.isFinite, height.isFinite else { return .zero }
        return CGSize(width: width.rounded(), height: height.rounded())
    }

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
        var origins: [CGPoint]
        var rows: [[Int]]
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

    static func centeringOffset<Widths: Collection>(_ widths: Widths, padding: CGFloat, within: CGFloat) -> CGFloat where Widths.Element == CGFloat {
        guard !widths.isEmpty else { return 0 }
        let rowWidth = widths.reduce(padding) { $0 + $1 + padding }
        return max(0, ((within - rowWidth) / 2).rounded())
    }

    static func rightToLeftCropOffset(layoutWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        max(0, layoutWidth - viewportWidth)
    }

    static func firstSizeThatFits<Size>(_ candidates: [Size], heightMax: CGFloat, measure: (Size) -> CGFloat) -> Size? {
        for (position, candidate) in candidates.enumerated() {
            if measure(candidate) <= heightMax || position == candidates.count - 1 { return candidate }
        }
        return nil
    }

}
