import Foundation

struct DisplayMeasurements: Equatable {
    let size: CGSize
    let physicalSize: CGSize?

    init?(size: CGSize, millimeters: CGSize?) {
        guard let ratio = Self.aspectRatio(size) else { return nil }
        self.size = size
        // Some VMs, mirrored displays and rotated monitors report zero or unrelated physical dimensions.
        if let millimeters, let physicalRatio = Self.aspectRatio(millimeters), abs(ratio - physicalRatio) < 0.2 {
            physicalSize = millimeters
        } else {
            physicalSize = nil
        }
    }

    private static func aspectRatio(_ size: CGSize) -> CGFloat? {
        guard size.width > 0, size.height > 0 else { return nil }
        let ratio = size.width / size.height
        return ratio.isFinite && ratio > 0 ? ratio : nil
    }
}

struct AppearanceLayout: Equatable {
    enum Size {
        case small, medium, large

        init(_ preference: AppearanceSizePreference) {
            switch preference {
            case .small: self = .small
            case .medium: self = .medium
            case .large, .auto: self = .large
            }
        }

        func choose(_ small: CGFloat, _ medium: CGFloat, _ large: CGFloat) -> CGFloat {
            switch self {
            case .small: small
            case .medium: medium
            case .large: large
            }
        }
    }

    static let automaticSizes: [Size] = [.large, .medium, .small]

    struct Selection: Hashable {
        let style: AppearanceStylePreference
        let size: AppearanceSizePreference

        func iconPixels(on display: DisplayMeasurements, scale: CGFloat, modern: Bool) -> CGFloat {
            let sizes = size == .auto ? automaticSizes : [Size(size)]
            return sizes.reduce(0) { pixels, size in
                let layout = AppearanceLayout(style: style, size: size, display: display, modern: modern)
                return max(pixels, TileGeometry(layout, screen: display.size).iconPixels(at: scale))
            }
        }
    }

    static let maxHeightOnScreen: CGFloat = 0.8
    let style: AppearanceStylePreference
    let resolvedSize: Size
    let windowPadding: CGFloat
    let windowCornerRadius: CGFloat
    let cellCornerRadius: CGFloat
    let edgeInsetsSize: CGFloat
    let maxWidthOnScreen: CGFloat
    let rowsCount: CGFloat
    let iconSize: CGFloat
    let fontHeight: CGFloat
    let columnWidth: ClosedRange<CGFloat>
    var hideThumbnails: Bool { style != .thumbnails }
    var highlightBorderWidth: CGFloat { style == .titles ? 2 : 3 }

    init(style: AppearanceStylePreference, size: Size, display: DisplayMeasurements?, modern: Bool) {
        self.style = style
        resolvedSize = size
        maxWidthOnScreen = Self.comfortableWidth(display?.physicalSize?.width)
        fontHeight = size.choose(13, 14, 16)
        switch style {
        case .appIcons:
            windowPadding = size == .large ? 28 : 25
            windowCornerRadius = modern ? size.choose(50, 55, 75) : 23
            cellCornerRadius = modern ? size.choose(24, 35, 45) : 10
            edgeInsetsSize = modern ? 6 : 5
            iconSize = size.choose(70, 110, 150)
            columnWidth = 0.04...0.3
            rowsCount = 1
        case .titles:
            windowPadding = 18
            windowCornerRadius = 23
            cellCornerRadius = 10
            edgeInsetsSize = 7
            iconSize = size.choose(18, 24, 30)
            columnWidth = 0.6...0.9
            rowsCount = 1
        case .thumbnails:
            windowPadding = modern ? 28 : 18
            windowCornerRadius = modern ? 43 : 23
            cellCornerRadius = modern ? 18 : 10
            edgeInsetsSize = 12
            iconSize = size.choose(16, 26, 28)
            let landscape = display.map { $0.size.width >= $0.size.height } ?? true
            rowsCount = landscape ? size.choose(5, 4, 3) : size.choose(8, 7, 6)
            let fraction = maxWidthOnScreen / Self.maxHeightOnScreen
            let panelAspect = display.map { $0.size.width / $0.size.height * fraction } ?? 1
            let (lo, hi) = Self.thumbnailWidthTargets(panelAspect, rowsCount)
            columnWidth = min(lo, 0.30)...max(hi, 0.09)
        }
    }

    static func comfortableWidth(_ millimeters: CGFloat?) -> CGFloat {
        guard let millimeters, millimeters.isFinite, millimeters > 0 else { return 0.9 }
        let readableWidthInMillimeters: CGFloat = 600
        return min(0.9, max(0.45, readableWidthInMillimeters / millimeters))
    }

    // Leave room for a readable title without clipping a full-screen window vertically.
    static func thumbnailWidthTargets(_ aspectRatio: CGFloat, _ rowsCount: CGFloat) -> (CGFloat, CGFloat) {
        if aspectRatio >= 1 {
            let ratio = aspectRatio * rowsCount
            return (max(0.09, 0.7 / ratio), min(0.30, 1.5 / ratio))
        }
        return (max(0.09, 1.3 / rowsCount), min(0.30, 2.1 / rowsCount))
    }
}

struct TileGeometry {
    static let interCellPadding: CGFloat = 1
    static let intraCellPadding: CGFloat = 5
    static let appIconLabelSpacing: CGFloat = 2

    let panelSize: CGSize
    let minTileWidth: CGFloat
    let maxTileSize: CGSize
    let thumbnailLimit: CGSize
    let iconSize: CGSize
    private let iconSide: CGFloat

    init(_ layout: AppearanceLayout, screen: CGSize, readableWidth: CGFloat? = nil) {
        var width = screen.width * layout.maxWidthOnScreen
        if layout.style == .titles, let readableWidth {
            width = min(width, readableWidth + Self.intraCellPadding * 2 + Self.appIconLabelSpacing + layout.iconSize)
        }
        panelSize = CGSize(width: max(0, width - layout.windowPadding * 2).rounded(),
            height: max(0, screen.height * AppearanceLayout.maxHeightOnScreen - layout.windowPadding * 2).rounded())
        let gap = Self.interCellPadding
        minTileWidth = max(0, panelSize.width * layout.columnWidth.lowerBound - gap * 2)
        maxTileSize = CGSize(width: max(0, panelSize.width * layout.columnWidth.upperBound - gap * 2),
            height: max(0, ((panelSize.height - gap) / layout.rowsCount - gap).rounded()))
        let insets = layout.edgeInsetsSize * 2
        thumbnailLimit = CGSize(width: maxTileSize.width - insets,
            height: maxTileSize.height - insets - Self.intraCellPadding - layout.iconSize)
        let side = layout.style == .appIcons && minTileWidth > layout.iconSize + insets
            ? minTileWidth.rounded() - insets : layout.iconSize
        iconSize = CGSize(width: side, height: side)
        let placeholder = layout.hideThumbnails ? 0 : min(thumbnailLimit.width, thumbnailLimit.height).rounded()
        iconSide = max(side, placeholder)
    }

    func iconPixels(at scale: CGFloat) -> CGFloat {
        let pixels = (iconSide * scale).rounded(.up)
        return pixels.isFinite && pixels > 0 ? pixels : 0
    }
}

enum ThumbnailPlaceholderLayout {
    static func reservesWindowGeometry(_ windowSize: CGSize?, screenRecordingGranted: Bool) -> Bool {
        guard screenRecordingGranted, let windowSize else { return false }
        return windowSize.width.isFinite && windowSize.width > 0 && windowSize.height.isFinite && windowSize.height > 0
    }
}
