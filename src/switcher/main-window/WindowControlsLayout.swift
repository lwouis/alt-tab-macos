import CoreGraphics

enum WindowControlsLayout {
    static let leadingInset = CGFloat(3)
    static let topInset = CGFloat(2)

    struct Placement: Equatable {
        let isHidden: Bool
        let origin: CGPoint?
    }

    static func placements(
        canBeQuit: Bool,
        canBeClosed: Bool,
        canBeMinDeminOrFullscreened: Bool,
        thumbnailOrigin: CGPoint,
        thumbnailWidth: CGFloat,
        buttonSize: CGFloat,
        spacing: CGFloat
    ) -> [Placement] {
        let visibility = [canBeQuit, canBeClosed, canBeMinDeminOrFullscreened, canBeMinDeminOrFullscreened]
        var xOffset = leadingInset
        var yOffset = topInset
        let step = buttonSize + spacing
        return visibility.map { isVisible in
            guard isVisible else { return Placement(isHidden: true, origin: nil) }
            let origin = CGPoint(x: thumbnailOrigin.x + xOffset, y: thumbnailOrigin.y + yOffset)
            xOffset += step
            if xOffset + buttonSize > thumbnailWidth {
                xOffset = leadingInset
                yOffset += step
            }
            return Placement(isHidden: false, origin: origin)
        }
    }
}
