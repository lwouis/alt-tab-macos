import Cocoa

class LightImageLayer: CALayer {
    override init() {
        super.init()
        contentsGravity = .resize
        magnificationFilter = .trilinear
        minificationFilter = .trilinear
        minificationFilterBias = 0.0
        shouldRasterize = false
        delegate = NoAnimationDelegate.shared
    }

    required init?(coder: NSCoder) { nil }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    func updateContents(_ image: CALayerContents?, _ size: NSSize) {
        switch image {
        case .cgImage(let cgImage): contents = cgImage
        case .surface(let surface): contents = surface.contents
        case nil: releaseImage()
        }
        if frame.size != size {
            frame.size = size
        }
    }

    func releaseImage() {
        contents = nil
    }
}
