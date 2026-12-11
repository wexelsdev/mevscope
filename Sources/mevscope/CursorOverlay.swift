import AppKit
import Metal
import MetalKit

/// What the renderer needs to draw the cursor this frame.
struct CursorDraw {
    let texture: MTLTexture
    /// Cursor image rect in the output view, in points, top-left origin.
    let rectInView: CGRect
}

/// Keeps a texture of the current system cursor (whatever shape the game sets),
/// so the cursor can be drawn on top of the picture at display refresh rate instead of
/// arriving late inside the captured frames.
@MainActor
final class CursorOverlay {
    private let loader: MTKTextureLoader
    private(set) var texture: MTLTexture?
    private(set) var size: CGSize = .zero
    private(set) var hotSpot: CGPoint = .zero   // top-left origin, points
    private var lastKey: Int?
    private var lastDeepKey: Int?
    /// Called when the cursor image changes: (texture, size in points, hot spot in points).
    var onChange: ((MTLTexture, CGSize, CGPoint) -> Void)?
    private var timer: Timer?

    init(device: MTLDevice) {
        loader = MTKTextureLoader(device: device)
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private var ticks = 0

    private func refresh() {
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image

        // Cheap check every time (hot spot + size). Encoding the image to compare pixels
        // is comparatively expensive, so it only happens about twice a second.
        ticks += 1
        var hasher = Hasher()
        hasher.combine(cursor.hotSpot.x)
        hasher.combine(cursor.hotSpot.y)
        hasher.combine(image.size.width)
        hasher.combine(image.size.height)
        let deepCheck = ticks % 8 == 0
        if deepCheck, let tiff = image.tiffRepresentation {
            tiff.withUnsafeBytes { hasher.combine(bytes: $0) }
        }
        let key = hasher.finalize()
        if deepCheck {
            if key == lastDeepKey { return }
            lastDeepKey = key
        } else {
            if key == lastKey { return }
        }

        // Prefer the sharpest representation (Retina cursors are 2x).
        var rect = NSRect(origin: .zero, size: image.size)
        let hints: [NSImageRep.HintKey: Any] = [.ctm: NSAffineTransform(transform: AffineTransform(scale: 2))]
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: hints),
              let tex = try? loader.newTexture(cgImage: cg, options: [.SRGB: false]) else { return }

        texture = tex
        size = image.size
        hotSpot = cursor.hotSpot
        if !deepCheck { lastKey = key }
        onChange?(tex, image.size, cursor.hotSpot)
    }

    /// Cursor rect in the view for a cursor whose tip is at `point` (view points, top-left origin).
    func draw(at point: CGPoint) -> CursorDraw? {
        guard let texture, size.width > 0 else { return nil }
        return CursorDraw(texture: texture,
                          rectInView: CGRect(x: point.x - hotSpot.x, y: point.y - hotSpot.y,
                                             width: size.width, height: size.height))
    }
}
