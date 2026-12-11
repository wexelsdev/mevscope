import AppKit
import CoreText
import Luau
import Metal

/// Vertex for overlay shapes. Layout matches `OVert` in the shaders (float2 + float4, 32 bytes).
struct OverlayVertex {
    var pos: SIMD2<Float>      // points, top-left origin
    var color: SIMD4<Float>    // straight (not premultiplied) RGBA
}

/// Text already rasterized (on the plugin thread), ready to draw: texture + rect in points.
struct OverlayTextQuad {
    let texture: MTLTexture
    let rect: CGRect
}

struct OverlayText {
    var x: Float
    var y: Float
    var size: Float
    var color: UInt32
    var align: Int32
    var text: String
}

/// One finished overlay picture from all plugins: shapes (one vertex buffer) and text.
/// Shapes are drawn first, then text on top.
final class OverlayFrame: @unchecked Sendable {
    let vertexBuffer: MTLBuffer?
    let vertexCount: Int
    let texts: [OverlayTextQuad]
    let version: Int

    init(vertexBuffer: MTLBuffer?, vertexCount: Int, texts: [OverlayTextQuad], version: Int) {
        self.vertexBuffer = vertexBuffer
        self.vertexCount = vertexCount
        self.texts = texts
        self.version = version
    }
}

/// Turns plugin draw commands into triangles and text items.
enum OverlayBuilder {
    static func color(_ c: UInt32) -> SIMD4<Float> {
        SIMD4<Float>(Float((c >> 24) & 0xFF) / 255, Float((c >> 16) & 0xFF) / 255,
                     Float((c >> 8) & 0xFF) / 255, Float(c & 0xFF) / 255)
    }

    static func append(_ commands: UnsafePointer<MSDrawCommand>, count: Int,
                       vertices v: inout [OverlayVertex], texts: inout [OverlayText]) {
        for i in 0..<count {
            let c = commands[i]
            let col = color(c.color)
            switch Int(c.kind) {
            case Int(MS_CMD_RECT):
                rect(&v, c.x, c.y, c.w, c.h, col)
            case Int(MS_CMD_OUTLINE):
                let t = max(c.thickness, 0.5)
                rect(&v, c.x, c.y, c.w, t, col)
                rect(&v, c.x, c.y + c.h - t, c.w, t, col)
                rect(&v, c.x, c.y + t, t, c.h - 2 * t, col)
                rect(&v, c.x + c.w - t, c.y + t, t, c.h - 2 * t, col)
            case Int(MS_CMD_LINE):
                line(&v, SIMD2(c.x, c.y), SIMD2(c.w, c.h), max(c.thickness, 0.5), col)
            case Int(MS_CMD_POLYLINE):
                guard let pts = c.points, c.pointCount >= 2 else { continue }
                let t = max(c.thickness, 0.5)
                for k in 0..<(Int(c.pointCount) - 1) {
                    line(&v, SIMD2(pts[2 * k], pts[2 * k + 1]), SIMD2(pts[2 * k + 2], pts[2 * k + 3]), t, col)
                }
            case Int(MS_CMD_TEXT):
                guard let s = c.text else { continue }
                texts.append(OverlayText(x: c.x, y: c.y, size: c.size, color: c.color, align: c.align,
                                         text: String(cString: s)))
            default:
                continue
            }
        }
    }

    private static func rect(_ v: inout [OverlayVertex], _ x: Float, _ y: Float, _ w: Float, _ h: Float,
                             _ col: SIMD4<Float>) {
        guard w > 0, h > 0 else { return }
        quad(&v, SIMD2(x, y), SIMD2(x + w, y), SIMD2(x, y + h), SIMD2(x + w, y + h), col)
    }

    private static func line(_ v: inout [OverlayVertex], _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ t: Float,
                             _ col: SIMD4<Float>) {
        let d = b - a
        let len = (d * d).sum().squareRoot()
        guard len > 0.0001 else { return }
        let n = SIMD2(-d.y, d.x) / len * (t / 2)
        quad(&v, a + n, a - n, b + n, b - n, col)
    }

    /// p0 p1 / p2 p3 → two triangles.
    private static func quad(_ v: inout [OverlayVertex], _ p0: SIMD2<Float>, _ p1: SIMD2<Float>,
                             _ p2: SIMD2<Float>, _ p3: SIMD2<Float>, _ col: SIMD4<Float>) {
        v.append(OverlayVertex(pos: p0, color: col))
        v.append(OverlayVertex(pos: p1, color: col))
        v.append(OverlayVertex(pos: p2, color: col))
        v.append(OverlayVertex(pos: p2, color: col))
        v.append(OverlayVertex(pos: p1, color: col))
        v.append(OverlayVertex(pos: p3, color: col))
    }
}

/// Rasterizes text with CoreText into textures (same font the plugin side measures with),
/// cached per (text, size, color, scale). Used on the render thread only.
final class TextCache {
    private struct Entry {
        let texture: MTLTexture
        let sizeInPoints: CGSize
        var lastUsed: Int
    }
    private let device: MTLDevice
    private var entries: [String: Entry] = [:]
    private var tick = 0
    private var fonts: [Int: CTFont] = [:]
    static let fontName = "Menlo-Bold" as CFString

    init(device: MTLDevice) {
        self.device = device
    }

    /// Call once per rendered frame.
    func beginFrame() {
        tick += 1
        if entries.count > 512 {
            entries = entries.filter { tick - $0.value.lastUsed < 120 }
        }
    }

    func texture(for t: OverlayText, scale: CGFloat) -> (MTLTexture, CGSize)? {
        let key = "\(t.size)|\(t.color)|\(scale)|\(t.text)"
        if var e = entries[key] {
            e.lastUsed = tick
            entries[key] = e
            return (e.texture, e.sizeInPoints)
        }
        guard let made = rasterize(t, scale: scale) else { return nil }
        entries[key] = Entry(texture: made.0, sizeInPoints: made.1, lastUsed: tick)
        return made
    }

    private func font(_ size: Float) -> CTFont {
        let key = Int((size * 10).rounded())
        if let f = fonts[key] { return f }
        let f = CTFontCreateWithName(Self.fontName, CGFloat(size), nil)
        fonts[key] = f
        return f
    }

    private func rasterize(_ t: OverlayText, scale: CGFloat) -> (MTLTexture, CGSize)? {
        guard !t.text.isEmpty else { return nil }
        let c = OverlayBuilder.color(t.color)
        let cgColor = CGColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w))
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(t.size),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: t.text, attributes: attrs) as CFAttributedString)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pw = max(1, Int((width * scale).rounded(.up)))
        let ph = max(1, Int(((ascent + descent) * scale).rounded(.up)))

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(false)
        ctx.scaleBy(x: scale, y: scale)
        ctx.textPosition = CGPoint(x: 0, y: descent)
        CTLineDraw(line, ctx)
        guard let data = ctx.data else { return nil }

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: pw, height: ph, mipmapped: false)
        td.usage = .shaderRead
        td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, pw, ph), mipmapLevel: 0, withBytes: data, bytesPerRow: pw * 4)
        return (tex, CGSize(width: CGFloat(pw) / scale, height: CGFloat(ph) / scale))
    }
}
