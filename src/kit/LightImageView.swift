import Cocoa

class LightImageView: NSView {
    let imageLayer: LightImageLayer

    required init?(coder: NSCoder) { nil }

    override init(frame frameRect: NSRect = .zero) {
        imageLayer = LightImageLayer()
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(imageLayer)
        layerContentsRedrawPolicy = .never
    }

    override func layout() {
        super.layout()
        imageLayer.frame = bounds
    }

    func updateContents(_ caLayerContents: CALayerContents, _ size: NSSize) {
        imageLayer.updateContents(caLayerContents, size)
        if frame.size != size {
            frame.size = size
        }
    }

    func releaseImage() {
        imageLayer.releaseImage()
    }
}
