import Foundation
import IOSurface
import Metal
import QuartzCore

/// `--present surface`: frames are rendered into our own IOSurfaces and shown by setting a plain
/// CALayer's contents, instead of CAMetalLayer drawables.
///
/// Why: in Low Power Mode macOS hands CAMetalLayer drawables to a window of a background app
/// (mevscope is in the background — the game is the active app) only every other refresh, so the
/// output is stuck at 30 fps however fast frames are made. Layer contents go through an ordinary
/// Core Animation commit instead of that drawable pool.
final class SurfacePresenter: @unchecked Sendable {
    struct Slot { let index: Int; let texture: MTLTexture; let generation: Int }

    private struct Entry { let surface: IOSurfaceRef; let texture: MTLTexture; var busy: Bool }

    private let device: MTLDevice
    private let layer: CALayer
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var size = CGSize.zero
    private var generation = 0
    private var next = 0
    private var shown: Int?

    /// 5 surfaces: up to 2 on the GPU, 1 on screen, and a margin so the one just replaced isn't
    /// overwritten while the compositor may still be reading it.
    private let count = 5

    init(device: MTLDevice, layer: CALayer) {
        self.device = device
        self.layer = layer
    }

    /// A free surface of this size to render into, or nil if all are busy.
    func acquire(size: CGSize) -> Slot? {
        lock.lock(); defer { lock.unlock() }
        if size != self.size || entries.isEmpty {
            guard rebuild(size) else { return nil }
        }
        for i in 0..<entries.count {
            let k = (next + i) % entries.count
            if !entries[k].busy && k != shown {
                entries[k].busy = true
                next = (k + 1) % entries.count
                return Slot(index: k, texture: entries[k].texture, generation: generation)
            }
        }
        return nil
    }

    /// Gives a slot back without showing it (the render was abandoned).
    func release(_ slot: Slot) {
        lock.lock(); defer { lock.unlock() }
        if slot.generation == generation { entries[slot.index].busy = false }
    }

    /// Shows a rendered slot (call when the GPU is done with it).
    func show(_ slot: Slot, onShown: @escaping @Sendable () -> Void) {
        DispatchQueue.main.async { [self] in
            lock.lock()
            guard slot.generation == generation else { lock.unlock(); return }
            entries[slot.index].busy = false
            shown = slot.index
            let surface = entries[slot.index].surface
            lock.unlock()

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = surface
            CATransaction.commit()
            onShown()
        }
    }

    private func rebuild(_ size: CGSize) -> Bool {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return false }
        var made: [Entry] = []
        for _ in 0..<count {
            let props: [String: Any] = [
                kIOSurfaceWidth as String: w,
                kIOSurfaceHeight as String: h,
                kIOSurfaceBytesPerElement as String: 4,
                kIOSurfacePixelFormat as String: UInt32(0x42475241),   // 'BGRA'
            ]
            guard let surface = IOSurfaceCreate(props as CFDictionary) else {
                log("present surface: IOSurfaceCreate failed for \(w)x\(h)")
                return false
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h,
                                                              mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            guard let texture = device.makeTexture(descriptor: td, iosurface: surface, plane: 0) else {
                log("present surface: no Metal texture for the IOSurface")
                return false
            }
            made.append(Entry(surface: surface, texture: texture, busy: false))
        }
        entries = made
        self.size = size
        generation += 1
        next = 0
        shown = nil
        return true
    }
}
