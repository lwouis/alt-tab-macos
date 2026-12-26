import Cocoa
import CoreText

final class IllustrationDrawer {
    struct Archive: Decodable {
        let version: Int
        let nodes: [Node]
        let paths: [[[CGFloat]]]
        let gradients: [Gradient]
        let scenes: [String: Scene]
    }
    struct Scene: Decodable {
        let root: Int
        let size: CGSize
    }

    struct Color: Decodable {
        let value: CGColor?

        init(from decoder: Decoder) throws {
            let rgba = try [CGFloat](from: decoder)
            guard !rgba.isEmpty else { value = nil; return }
            guard rgba.count == 4, rgba.allSatisfy(\.isFinite),
                  let color = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: rgba) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            value = color
        }
    }

    struct Shape: Decodable {
        let path: Int?
        let rect: [CGFloat]?
        let ellipse: [CGFloat]?

        func makePath(_ paths: [CGPath]) throws -> CGPath {
            switch (path, rect, ellipse) {
            case (let index?, nil, nil) where paths.indices.contains(index):
                return paths[index]
            case (nil, nil, let r?) where r.count == 4 && r.allSatisfy(\.isFinite):
                return CGPath(ellipseIn: CGRect(x: r[0], y: r[1], width: r[2], height: r[3]), transform: nil)
            case (nil, let r?, nil) where r.count == 6 && r.allSatisfy(\.isFinite):
                let bounds = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
                return CGPath(roundedRect: bounds, cornerWidth: min(r[4], r[2] / 2), cornerHeight: min(r[5], r[3] / 2), transform: nil)
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    struct Placement: Decodable {
        let transform: CGAffineTransform

        init(from decoder: Decoder) throws {
            let t = try [CGFloat](from: decoder)
            guard t.count == 6, t.allSatisfy(\.isFinite) else { throw CocoaError(.fileReadCorruptFile) }
            transform = CGAffineTransform(a: t[0], b: t[1], c: t[2], d: t[3], tx: t[4], ty: t[5])
        }
    }

    struct Node: Decodable {
        let transforms: [Placement]?
        let rtlTransforms: [Placement]?
        let clip: Shape?
        let opacity: CGFloat?
        let children: [Int]?
        let path: Int?
        let rect: [CGFloat]?
        let ellipse: [CGFloat]?
        let image: String?
        let text: String?
        let x: CGFloat?
        let y: CGFloat?
        let fontSize: CGFloat?
        let bold: Bool?
        let anchor: String?
        let localization: String?
        let darkFill: Color?
        let maxWidth: CGFloat?
        let minimumSize: CGFloat?
        let highlightQuery: String?
        let highlightLocalization: String?
        let highlightFill: Color?
        let highlightTextFill: Color?
        let highlightLayout: [CGFloat]?
        let fill: Color?
        let gradient: Int?
        let fillAlpha: CGFloat?
        let stroke: Color?
        let strokeWidth: CGFloat?
        let roundCap: Bool?
        let roundJoin: Bool?
    }
    struct Gradient: Decodable {
        enum Axis {
            case radial(CGPoint, CGFloat)
            case linear(CGPoint, CGPoint)
        }

        let axis: Axis
        let gradient: CGGradient

        init(from decoder: Decoder) throws {
            struct Source: Decodable {
                let stops: [[CGFloat]]
                let radial: Bool
                let points: [CGFloat]
            }
            let source = try Source(from: decoder)
            let p = source.points
            guard p.count == (source.radial ? 3 : 4), p.allSatisfy(\.isFinite), !source.stops.isEmpty,
                  source.stops.allSatisfy({ $0.count == 5 && $0.allSatisfy(\.isFinite) }) else { throw CocoaError(.fileReadCorruptFile) }
            let start = CGPoint(x: p[0], y: p[1])
            axis = source.radial ? .radial(start, p[2]) : .linear(start, CGPoint(x: p[2], y: p[3]))
            let rgba = source.stops.flatMap { $0.dropFirst() }
            let locations = source.stops.map { $0[0] }
            guard let gradient = CGGradient(colorSpace: CGColorSpaceCreateDeviceRGB(), colorComponents: rgba,
                                                   locations: locations, count: locations.count) else { throw CocoaError(.fileReadCorruptFile) }
            self.gradient = gradient
        }
    }

    private enum Drawing {
        case group([Int])
        case bitmap(CGImage, CGRect)
        case text(String, CGPoint, CGFloat)
        case vector(CGPath, Gradient?)
    }

    let archive: Archive
    private let drawings: [Drawing]
    private let clips: [CGPath?]

    init(directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("scenes.plist"))
        let archive = try PropertyListDecoder().decode(Archive.self, from: data)
        guard archive.version == 1, archive.scenes.values.allSatisfy({
            archive.nodes.indices.contains($0.root) && $0.size.width.isFinite && $0.size.height.isFinite && $0.size.width > 0 && $0.size.height > 0
        }) else { throw CocoaError(.fileReadCorruptFile) }
        self.archive = archive
        let paths: [CGPath] = try archive.paths.map { commands in
            let path = CGMutablePath()
            for c in commands {
                guard c.allSatisfy(\.isFinite) else { throw CocoaError(.fileReadCorruptFile) }
                switch (c.first, c.count) {
                case (0, 3): path.move(to: CGPoint(x: c[1], y: c[2]))
                case (1, 3): path.addLine(to: CGPoint(x: c[1], y: c[2]))
                case (2, 7): path.addCurve(to: CGPoint(x: c[5], y: c[6]), control1: CGPoint(x: c[1], y: c[2]), control2: CGPoint(x: c[3], y: c[4]))
                case (3, 1): path.closeSubpath()
                default: throw CocoaError(.fileReadCorruptFile)
                }
            }
            return path
        }
        clips = try archive.nodes.map { try $0.clip?.makePath(paths) }
        var bitmaps = [String: CGImage]()
        drawings = try archive.nodes.enumerated().map { index, node in
            switch (node.children, node.image, node.text) {
            case (let children?, nil, nil):
                guard children.allSatisfy({ (0..<index).contains($0) }) else { throw CocoaError(.fileReadCorruptFile) }
                return .group(children)
            case (nil, let name?, nil):
                guard let r = node.rect, r.count == 4, r.allSatisfy(\.isFinite), name.hasSuffix(".jpg"),
                      !name.contains("/") else { throw CocoaError(.fileReadCorruptFile) }
                let rect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
                if let bitmap = bitmaps[name] { return .bitmap(bitmap, rect) }
                let data = try Data(contentsOf: directory.appendingPathComponent(name))
                guard let provider = CGDataProvider(data: data as CFData),
                      let bitmap = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                else { throw CocoaError(.fileReadCorruptFile) }
                bitmaps[name] = bitmap
                return .bitmap(bitmap, rect)
            case (nil, nil, let text?):
                guard let size = node.fontSize, size.isFinite, size > 0, let x = node.x, x.isFinite, let y = node.y, y.isFinite,
                      node.highlightQuery == nil || node.highlightLocalization != nil,
                      node.highlightLayout.map({ $0.count == 4 && $0.allSatisfy(\.isFinite) }) ?? true else { throw CocoaError(.fileReadCorruptFile) }
                return .text(text, CGPoint(x: x, y: y), size)
            case (nil, nil, nil):
                let path = try Shape(path: node.path, rect: node.rect, ellipse: node.ellipse).makePath(paths)
                guard let index = node.gradient else { return .vector(path, nil) }
                guard archive.gradients.indices.contains(index) else { throw CocoaError(.fileReadCorruptFile) }
                return .vector(path, archive.gradients[index])
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    private struct PreparedText {
        let line: CTLine
        let position: CGPoint
        let highlights: [CGRect]
        let highlightFill: CGColor?
        let highlightRadius: CGFloat
    }

    func image(_ name: String, dark: Bool = false, rightToLeft: Bool = false,
               localize: (String, String) -> String = { _, english in english }) -> NSImage? {
        guard let scene = archive.scenes[name] else { return nil }
        let size = scene.size
        var text = [Int: PreparedText]()
        var pending = [scene.root]
        var visited = Set<Int>()
        while let index = pending.popLast() {
            guard visited.insert(index).inserted else { continue }
            let node = archive.nodes[index]
            pending.append(contentsOf: node.children ?? [])
            guard case .text(let english, let position, let fontSize) = drawings[index] else { continue }
            let value = node.localization.map { localize($0, english) } ?? english
            let query = node.highlightQuery.flatMap { english in node.highlightLocalization.map { localize($0, english) } }
            text[index] = prepareText(node, position, fontSize, value: value, query: query, dark: dark)
        }
        let prepared = text
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / size.width, y: rect.height / size.height)
            self.draw(scene.root, in: context, rtl: rightToLeft, text: prepared)
            context.restoreGState()
            return true
        }
        return image
    }

    private func draw(_ index: Int, in context: CGContext, rtl: Bool, text: [Int: PreparedText]) {
        let node = archive.nodes[index]
        context.saveGState()
        for t in (rtl ? node.rtlTransforms ?? node.transforms : node.transforms) ?? [] {
            context.concatenate(t.transform)
        }
        if let clip = clips[index] { context.addPath(clip); context.clip() }
        if let alpha = node.opacity { context.setAlpha(alpha); context.beginTransparencyLayer(auxiliaryInfo: nil) }
        switch drawings[index] {
        case .group(let children):
            for child in children { draw(child, in: context, rtl: rtl, text: text) }
        case .bitmap(let bitmap, let rect):
            context.translateBy(x: rect.origin.x, y: rect.origin.y + rect.height)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(bitmap, in: CGRect(origin: .zero, size: rect.size))
        case .text:
            guard let prepared = text[index] else { break }
            context.translateBy(x: prepared.position.x, y: prepared.position.y)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = .zero
            if let fill = prepared.highlightFill {
                context.setFillColor(fill)
                for rect in prepared.highlights {
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: prepared.highlightRadius,
                        cornerHeight: prepared.highlightRadius, transform: nil))
                    context.fillPath()
                }
            }
            CTLineDraw(prepared.line, context)
        case .vector(let path, let gradient):
            if let gradient {
                context.saveGState()
                context.addPath(path)
                context.clip()
                let bounds = path.boundingBoxOfPath
                context.translateBy(x: bounds.minX, y: bounds.minY)
                context.scaleBy(x: bounds.width, y: bounds.height)
                context.setAlpha(node.fillAlpha ?? 1)
                switch gradient.axis {
                case .radial(let center, let radius):
                    context.drawRadialGradient(gradient.gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                case .linear(let start, let end):
                    context.drawLinearGradient(gradient.gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                }
                context.restoreGState()
            } else if let fill = node.fill?.value {
                context.setFillColor(fill)
                context.addPath(path)
                context.fillPath()
            }
            if let stroke = node.stroke?.value {
                context.setStrokeColor(stroke)
                context.setLineWidth(node.strokeWidth ?? 1)
                context.setLineCap(node.roundCap == true ? .round : .butt)
                context.setLineJoin(node.roundJoin == true ? .round : .miter)
                context.addPath(path)
                context.strokePath()
            }
        }
        if node.opacity != nil { context.endTransparencyLayer() }
        context.restoreGState()
    }

    private func prepareText(_ node: Node, _ position: CGPoint, _ fontSize: CGFloat, value: String, query: String?, dark: Bool) -> PreparedText {
        let fitted = Self.fit(value, size: fontSize, minimum: node.minimumSize,
            maximum: node.maxWidth, bold: node.bold == true)
        let fill = dark ? node.darkFill?.value ?? node.fill?.value : node.fill?.value
        let color = fill.flatMap(NSColor.init(cgColor:)) ?? .black
        let attributed = NSMutableAttributedString(string: fitted.text,
            attributes: [.font: Self.font(fitted.size, bold: node.bold == true), .kern: 0, .foregroundColor: color])
        let range = query.map { (fitted.text as NSString).range(of: $0) } ?? NSRange(location: NSNotFound, length: 0)
        if range.location != NSNotFound, let highlight = node.highlightTextFill?.value, let color = NSColor(cgColor: highlight) {
            attributed.addAttribute(.foregroundColor, value: color, range: range)
        }
        let line = CTLineCreateWithAttributedString(attributed)
        // Match the approved SVG captures: no kerning, and glyph-outline anchor offsets
        // truncated to whole scene units. Typographic advances shift centered labels.
        let width = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds]).width
        let offset = node.anchor == "middle" ? floor(width / 2) : node.anchor == "end" ? floor(width) : 0
        let scale = fitted.size / fontSize
        let layout = node.highlightLayout ?? [0, 0, 0, 0]
        let highlights = Self.highlightBounds(line, range: range).map {
            CGRect(x: $0.minX - layout[2] * scale, y: -(layout[0] + layout[1]) * scale,
                width: $0.width + 2 * layout[2] * scale, height: layout[1] * scale)
        }
        return PreparedText(line: line, position: CGPoint(x: position.x - offset, y: position.y), highlights: highlights,
            highlightFill: node.highlightFill?.value, highlightRadius: layout[3] * scale)
    }

    static func highlightBounds(_ line: CTLine, range: NSRange) -> [CGRect] {
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        var bounds = [CGRect]()
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return [] }
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            var rect = CGRect.null
            for index in indices.indices where NSLocationInRange(indices[index], range) {
                rect = rect.union(CTRunGetImageBounds(run, nil, CFRange(location: index, length: 1)))
            }
            if !rect.isNull { bounds.append(rect) }
        }
        return bounds
    }

    static func font(_ size: CGFloat, bold: Bool) -> NSFont {
        let regular = NSFont(name: "Helvetica Neue", size: size) ?? .systemFont(ofSize: size)
        return bold ? NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask) : regular
    }

    static func fit(_ value: String, size: CGFloat, minimum: CGFloat?, maximum: CGFloat?, bold: Bool) -> (text: String, size: CGFloat) {
        guard let maximum else { return (value, size) }
        let available = max(1, maximum - 2)
        func measure(_ text: String, _ size: CGFloat) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font(size, bold: bold)]).width
        }
        var fittedSize = max(minimum ?? size, min(size, size * available / max(1, measure(value, size))))
        // Small fonts can have rounded metrics; proportional scaling alone can still overflow.
        if let minimum, measure(value, fittedSize) > available, measure(value, minimum) <= available {
            var lower = minimum
            var upper = fittedSize
            for _ in 0..<10 {
                let middle = (lower + upper) / 2
                if measure(value, middle) <= available { lower = middle } else { upper = middle }
            }
            fittedSize = lower
        }
        guard measure(value, fittedSize) > available else { return (value, fittedSize) }
        var text = value
        while !text.isEmpty && measure(text + "…", fittedSize) > available { text.removeLast() }
        return (text + "…", fittedSize)
    }
}
