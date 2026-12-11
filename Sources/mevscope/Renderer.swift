import AppKit
import os
import Metal
import MetalFX
import QuartzCore

/// Where the scaled image lands on the output, gamescope-style.
struct Layout {
    var viewport: MTLViewport
    var uvRect: SIMD4<Float>
    var contentWidth: Int   // full scaled size (may exceed the output in fill mode)
    var contentHeight: Int

    static func compute(srcW: Int, srcH: Int, dstW: Int, dstH: Int, mode: ScaleMode) -> Layout {
        let sw = Double(srcW), sh = Double(srcH), dw = Double(dstW), dh = Double(dstH)
        let fx = dw / sw, fy = dh / sh
        var cw: Double, ch: Double
        switch mode {
        case .stretch:
            cw = dw; ch = dh
        case .fit, .auto:
            let s = min(fx, fy); cw = sw * s; ch = sh * s
        case .fill:
            let s = max(fx, fy); cw = sw * s; ch = sh * s
        case .integer:
            let m = min(fx, fy)
            let s = m >= 1 ? m.rounded(.down) : m
            cw = sw * s; ch = sh * s
        }
        cw = max(1, cw.rounded()); ch = max(1, ch.rounded())

        let ox = ((dw - cw) / 2).rounded(.down)
        let oy = ((dh - ch) / 2).rounded(.down)
        let x0 = max(0, ox), y0 = max(0, oy)
        let x1 = min(dw, ox + cw), y1 = min(dh, oy + ch)

        let viewport = MTLViewport(originX: x0, originY: y0, width: max(0, x1 - x0), height: max(0, y1 - y0),
                                   znear: 0, zfar: 1)
        let uv = SIMD4<Float>(Float((x0 - ox) / cw), Float((y0 - oy) / ch),
                              Float((x1 - x0) / cw), Float((y1 - y0) / ch))
        return Layout(viewport: viewport, uvRect: uv, contentWidth: Int(cw), contentHeight: Int(ch))
    }
}

/// A value shared between threads behind a lock.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&value); lock.unlock() }
}

/// Renders on its own thread, straight into a CAMetalLayer, whenever something changes:
/// a new captured frame, cursor movement, or a resize. It doesn't depend on the main thread
/// or on a display link (macOS throttles those for background apps — the game is the active app).
///
/// Filters:
///  linear / nearest / pixel — one pass straight to the screen
///  fsr     — EASU + RCAS into an offscreen texture at the scaled size, then a 1:1 copy to the screen
///  metalfx — MetalFX spatial scaler into an offscreen texture, then a 1:1 copy
/// The offscreen result is reused while the game frame doesn't change (e.g. only the cursor moved).
final class Renderer: @unchecked Sendable {
    let layer: CAMetalLayer
    /// Set with --present surface: output via IOSurface layer contents instead of drawables.
    private let surfaces: SurfacePresenter?
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let capture: DisplayCapture
    private let scaleMode: ScaleMode
    private let virtualBounds: CGRect
    private let rcasCon: Float
    /// --fps: minimum time between presented frames, so they reach the screen at an even pace.
    private let presentInterval: CFTimeInterval?
    /// Redraws without a new game frame (cursor, HUD) are kept at least this far apart:
    /// one refresh of the screen (or 1/fps), so they never push a game frame back.
    private let coalesceInterval: CFTimeInterval
    private var filter: Filter   // render thread only

    private let linearPipeline: MTLRenderPipelineState
    private let nearestPipeline: MTLRenderPipelineState
    private let pixelPipeline: MTLRenderPipelineState
    private let cursorPipeline: MTLRenderPipelineState
    private let easuPipeline: MTLRenderPipelineState
    private let rcasPipeline: MTLRenderPipelineState
    private let nisPipeline: MTLComputePipelineState?
    private let nisSharpness: Float

    private let renderQueue = DispatchQueue(label: "mevscope.render", qos: .userInteractive)

    // Shared with the main thread.
    private let layoutBox = Locked<Layout?>(nil)
    private let sizeBox = Locked(CGSize.zero)
    struct CursorInput {
        var texture: MTLTexture?
        var size: CGSize = .zero        // points
        var hotSpot: CGPoint = .zero    // points, top-left origin
        var inside = false
        var pointsToPixels: CGFloat = 2
    }
    private let cursorBox = Locked(CursorInput())

    /// Where the picture was drawn last frame; used to map mouse positions back to the game.
    var lastLayout: Layout? { layoutBox.get() }

    // Render thread state.
    private var upscaled: MTLTexture?
    private var upscaledFrameCount: UInt64 = .max
    private var upscaledKey = SIMD4<Int>(0, 0, 0, 0)
    private var easuTexture: MTLTexture?
    private var rcasTexture: MTLTexture?
    private var fsrSize = SIMD2<Int>(0, 0)
    private var nisTexture: MTLTexture?
    private var nisConfig = NISConfig()
    private var nisKey = SIMD4<Int>(0, 0, 0, 0)
    /// The cached upscale exactly matches the on-screen size (1:1 copy) — NIS can stop short at 2x.
    private var upscaledExact = true
    private var spatialScaler: MTLFXSpatialScaler?
    private var spatialOutput: MTLTexture?
    private var spatialKey = SIMD4<Int>(0, 0, 0, 0)
    private var drawnFrameCount: UInt64 = .max
    private var drawnCursorRect: CGRect?
    private var drawnSize: CGSize = .zero
    /// When the last frame went to the screen, and whether a delayed redraw is pending.
    private var lastPresentTime: CFTimeInterval = 0
    private var retryScheduled = false

    // Scheduling.
    private let pending = OSAllocatedUnfairLock(initialState: false)
    private let retryAfterGPU = OSAllocatedUnfairLock(initialState: false)
    private let inFlight = OSAllocatedUnfairLock(initialState: 0)
    private var stopped = false

    /// Running totals (consumers take differences): frames shown, frames skipped because the GPU
    /// was busy, total GPU time. Plus recent per-frame GPU times, for averages and maxima.
    /// presented: frames rendered; onScreen: frames macOS actually put on the screen;
    /// drawableWait/drawableWaits: total time (s) / count of waits for a free drawable.
    struct Stats {
        var presented = 0; var skippedBusy = 0; var gpuTime: Double = 0
        var onScreen = 0; var drawableWait: Double = 0; var drawableWaits = 0
    }
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    private let gpuTimes = Locked<[(at: Double, gpu: Double)]>([])

    func statsSnapshot() -> Stats { stats.withLock { $0 } }

    /// GPU times (seconds) of frames completed after `since` (CACurrentMediaTime clock).
    func recentGPUTimes(since: Double) -> [Double] {
        gpuTimes.get().filter { $0.at >= since }.map(\.gpu)
    }

    // Overlay (plugins).
    private let overlayBox = Locked<OverlayFrame?>(nil)
    private let overlayPipeline: MTLRenderPipelineState
    private var drawnOverlayVersion = -1

    /// New overlay from the plugin host (nil = none).
    func setOverlay(_ frame: OverlayFrame?) {
        overlayBox.set(frame)
        requestRender()
    }

    /// Output size in points (for plugins).
    var outputSizeInPoints: CGSize {
        let px = sizeBox.get()
        let s = max(cursorBox.get().pointsToPixels, 0.01)
        return CGSize(width: px.width / s, height: px.height / s)
    }

    var outputSizeInPixels: CGSize { sizeBox.get() }
    var pixelsPerPoint: CGFloat { cursorBox.get().pointsToPixels }

    /// sharpness: gamescope scale, 0 (sharpest) … 20 (softest); used by FSR's RCAS pass.
    init(layer: CAMetalLayer, device: MTLDevice, capture: DisplayCapture, filter: Filter,
         scaleMode: ScaleMode, sharpness: Int, virtualBounds: CGRect, fpsLimit: Double? = nil,
         displayRefresh: Double = 60, surfaceLayer: CALayer? = nil) throws {
        guard let queue = device.makeCommandQueue() else { throw MevscopeError("no Metal command queue") }
        let library = try device.makeLibrary(source: shaderSource + nisShaderSource, options: nil)
        let pixelFormat = layer.pixelFormat

        func pipeline(_ vertex: String, _ fragment: String, format: MTLPixelFormat,
                      blend: Bool = false) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            let att = d.colorAttachments[0]!
            att.pixelFormat = format
            if blend {
                att.isBlendingEnabled = true
                att.rgbBlendOperation = .add
                att.alphaBlendOperation = .add
                att.sourceRGBBlendFactor = .one              // cursor images are premultiplied
                att.sourceAlphaBlendFactor = .one
                att.destinationRGBBlendFactor = .oneMinusSourceAlpha
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }

        var effective = filter
        if filter == .metalfx && !MTLFXSpatialScalerDescriptor.supportsDevice(device) {
            log("MetalFX spatial scaler not supported on this GPU, falling back to fsr")
            effective = .fsr
        }
        // NIS: compute kernel ported from NVIDIA's NVScaler (NISShader.swift).
        var nis: MTLComputePipelineState?
        if filter == .nis {
            if let fn = library.makeFunction(name: "nis_scaler"),
               let state = try? device.makeComputePipelineState(function: fn),
               state.maxTotalThreadsPerThreadgroup >= NISConfig.threadGroupSize {
                nis = state
            } else {
                log("NIS kernel unavailable on this GPU, falling back to fsr")
                effective = .fsr
            }
        }
        self.nisPipeline = nis
        // gamescope's 0 (sharpest) … 20 (softest) → NIS sharpness 1 … 0.
        self.nisSharpness = 1 - Float(min(max(sharpness, 0), 20)) / 20

        // A limit at (or above) the screen's refresh rate needs no pacing: vsync already does it, and
        // a minimum duration there only makes a slightly late frame wait one more refresh (→ 30 fps).
        self.presentInterval = fpsLimit.flatMap { $0 < displayRefresh - 1 ? 1.0 / $0 : nil }
        self.coalesceInterval = 1.0 / max(1, fpsLimit ?? displayRefresh)
        self.layer = layer
        self.surfaces = surfaceLayer.map { SurfacePresenter(device: device, layer: $0) }
        self.device = device
        self.queue = queue
        self.capture = capture
        self.scaleMode = scaleMode
        self.virtualBounds = virtualBounds
        self.filter = effective
        // gamescope passes sharpness/10 as RCAS "stops": 0 → strongest, 2.0 → weakest.
        self.rcasCon = exp2(-Float(min(max(sharpness, 0), 20)) / 10)
        self.linearPipeline = try pipeline("vs_main", "fs_linear", format: pixelFormat)
        self.nearestPipeline = try pipeline("vs_main", "fs_nearest", format: pixelFormat)
        self.pixelPipeline = try pipeline("vs_main", "fs_pixel", format: pixelFormat)
        self.cursorPipeline = try pipeline("vs_rect", "fs_cursor", format: pixelFormat, blend: true)
        self.easuPipeline = try pipeline("vs_main", "fs_easu", format: .bgra8Unorm)
        self.rcasPipeline = try pipeline("vs_main", "fs_rcas", format: .bgra8Unorm)
        self.overlayPipeline = try pipeline("vs_overlay", "fs_overlay", format: pixelFormat, blend: true)
    }

    // MARK: inputs (any thread)

    func setDrawableSize(_ size: CGSize, pointsToPixels: CGFloat) {
        sizeBox.set(size)
        cursorBox.mutate { $0.pointsToPixels = pointsToPixels }
        requestRender()
    }

    func setCursorImage(texture: MTLTexture, size: CGSize, hotSpot: CGPoint) {
        cursorBox.mutate { $0.texture = texture; $0.size = size; $0.hotSpot = hotSpot }
        requestRender()
    }

    func setCursorInside(_ inside: Bool) {
        cursorBox.mutate { $0.inside = inside }
        requestRender()
    }

    /// Redraws when the mouse actually moves (a listen-only event tap on its own thread), instead of
    /// polling the cursor position through the WindowServer every few milliseconds.
    func start() {
        mouseWatcher.onMove = { [weak self] in
            guard let self, self.cursorBox.get().inside else { return }
            self.requestRender()
        }
        mouseWatcher.start()
    }

    func stop() {
        mouseWatcher.stop()
        renderQueue.sync {
            stopped = true
            retryScheduled = false
        }
    }

    private let mouseWatcher = MouseMoveWatcher()

    /// Coalescing: at most one render is queued at a time.
    func requestRender() {
        let schedule = pending.withLock { p -> Bool in
            if p { return false }
            p = true
            return true
        }
        guard schedule else { return }
        renderQueue.async { [self] in
            pending.withLock { $0 = false }
            render()
        }
    }

    // MARK: rendering (render thread)

    private func render() {
        guard !stopped else { return }
        let (frame, frameCount) = capture.currentFrameAndCount()
        let size = sizeBox.get()
        guard size.width >= 1, size.height >= 1 else { return }

        // Layout and cursor position (cursor is placed via the virtual display → picture mapping).
        var layout: Layout?
        if let frame {
            layout = Layout.compute(srcW: frame.texture.width, srcH: frame.texture.height,
                                    dstW: Int(size.width), dstH: Int(size.height), mode: scaleMode)
            layoutBox.set(layout)
        }
        let cur = cursorBox.get()
        var cursorRect: CGRect?
        if cur.inside, cur.texture != nil, let l = layout, l.uvRect.z > 0, l.uvRect.w > 0,
           let loc = CGEvent(source: nil)?.location, virtualBounds.contains(loc) {
            let u = Double((loc.x - virtualBounds.minX) / virtualBounds.width)
            let v = Double((loc.y - virtualBounds.minY) / virtualBounds.height)
            let px = l.viewport.originX + (u - Double(l.uvRect.x)) / Double(l.uvRect.z) * l.viewport.width
            let py = l.viewport.originY + (v - Double(l.uvRect.y)) / Double(l.uvRect.w) * l.viewport.height
            let s = cur.pointsToPixels
            cursorRect = CGRect(x: px - cur.hotSpot.x * s, y: py - cur.hotSpot.y * s,
                                width: cur.size.width * s, height: cur.size.height * s)
        }

        let overlay = overlayBox.get()
        let overlayVersion = overlay?.version ?? 0
        if frameCount == drawnFrameCount && cursorRect == drawnCursorRect && size == drawnSize
            && overlayVersion == drawnOverlayVersion {
            return
        }
        // A redraw without a new game frame (cursor moved, HUD updated) must not squeeze in between
        // game frames — on a 60 Hz screen that pushes the next game frame back a whole refresh.
        // If it's too early, it's done a bit later (or rides along with the next game frame).
        let now = CACurrentMediaTime()
        if frameCount == drawnFrameCount, size == drawnSize {
            let wait = coalesceInterval - (now - lastPresentTime)
            if wait > 0 {
                if !retryScheduled {
                    retryScheduled = true
                    renderQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                        guard let self else { return }
                        self.retryScheduled = false
                        self.render()
                    }
                }
                return
            }
        }

        if inFlight.withLock({ $0 }) >= 2 {
            stats.withLock { $0.skippedBusy += 1 }
            retryAfterGPU.withLock { $0 = true }
            return
        }

        // Where this frame goes: a CAMetalLayer drawable, or (--present surface) our own IOSurface.
        let statsForPresent = stats
        var drawable: CAMetalDrawable?
        var slot: SurfacePresenter.Slot?
        let target: MTLTexture
        if let surfaces {
            guard let s = surfaces.acquire(size: size) else {
                stats.withLock { $0.skippedBusy += 1 }
                retryAfterGPU.withLock { $0 = true }
                return
            }
            slot = s
            target = s.texture
            stats.withLock { $0.drawableWaits += 1 }
        } else {
            if layer.drawableSize != size { layer.drawableSize = size }
            // A long wait here means macOS takes frames from us slower than we make them.
            let waitStart = CACurrentMediaTime()
            guard let d = layer.nextDrawable() else { return }
            let waited = CACurrentMediaTime() - waitStart
            stats.withLock { $0.drawableWait += waited; $0.drawableWaits += 1 }
            d.addPresentedHandler { d in
                if d.presentedTime > 0 { statsForPresent.withLock { $0.onScreen += 1 } }
            }
            drawable = d
            target = d.texture
        }
        // If anything below bails out before the commit, the surface is given back.
        var committed = false
        defer { if !committed, let slot { surfaces?.release(slot) } }
        guard let commandBuffer = queue.makeCommandBuffer() else { return }

        var source: MTLTexture?
        var pipeline = linearPipeline
        var pixelParams: SIMD4<Float>?

        if let frame, let l = layout {
            let src = frame.texture
            source = src
            let isUpscale = l.contentWidth >= src.width && l.contentHeight >= src.height
                && (l.contentWidth > src.width || l.contentHeight > src.height)

            switch filter {
            case .nearest:
                pipeline = nearestPipeline
            case .pixel:
                pipeline = pixelPipeline
                pixelParams = SIMD4<Float>(Float(src.width), Float(src.height),
                                           Float(l.contentWidth) / Float(src.width),
                                           Float(l.contentHeight) / Float(src.height))
            case .fsr, .metalfx, .nis:
                guard isUpscale else { break }   // same size or downscale: plain linear
                let key = SIMD4<Int>(src.width, src.height, l.contentWidth, l.contentHeight)
                if frameCount == upscaledFrameCount, key == upscaledKey, let cached = upscaled {
                    source = cached
                    pipeline = upscaledExact ? nearestPipeline : linearPipeline
                } else {
                    var exact = true
                    let result: MTLTexture?
                    switch filter {
                    case .fsr:
                        result = fsrUpscale(src, width: l.contentWidth, height: l.contentHeight, commandBuffer: commandBuffer)
                    case .metalfx:
                        result = metalFXUpscale(src, width: l.contentWidth, height: l.contentHeight, commandBuffer: commandBuffer)
                    default:
                        // NIS upscales at most 2x; anything beyond is finished by the linear copy.
                        let w = min(l.contentWidth, src.width * 2), h = min(l.contentHeight, src.height * 2)
                        exact = w == l.contentWidth && h == l.contentHeight
                        result = nisUpscale(src, width: w, height: h, commandBuffer: commandBuffer)
                    }
                    if let result {
                        upscaled = result
                        upscaledFrameCount = frameCount
                        upscaledKey = key
                        upscaledExact = exact
                        source = result
                        pipeline = exact ? nearestPipeline : linearPipeline
                    }
                }
            case .linear:
                break
            }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        if let source, let l = layout, l.viewport.width > 0, l.viewport.height > 0 {
            encoder.setRenderPipelineState(pipeline)
            encoder.setViewport(l.viewport)
            var uv = l.uvRect
            encoder.setVertexBytes(&uv, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentTexture(source, index: 0)
            if var p = pixelParams {
                encoder.setFragmentBytes(&p, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        // Plugin overlay: shapes, then text.
        if let overlay {
            drawOverlay(overlay, encoder: encoder, size: size, pixelsPerPoint: cur.pointsToPixels)
        }

        if let r = cursorRect, let tex = cur.texture {
            let dw = size.width, dh = size.height
            var ndc = SIMD4<Float>(Float(r.minX / dw * 2 - 1), Float(1 - r.minY / dh * 2),
                                   Float(r.maxX / dw * 2 - 1), Float(1 - r.maxY / dh * 2))
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(dw), height: Double(dh),
                                            znear: 0, zfar: 1))
            encoder.setRenderPipelineState(cursorPipeline)
            encoder.setVertexBytes(&ndc, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()

        if drawable == nil {
            // --present surface: shown from the completion handler below.
        } else if let drawable, let presentInterval {
            // Frame-rate limit: keep frames ~1/fps apart for even pacing. 90% of the interval, so
            // capture jitter can't push a frame past the next refresh (60 fps on a 120 Hz screen
            // would otherwise sometimes wait 3 refreshes instead of 2 and drop toward 30–40).
            commandBuffer.present(drawable, afterMinimumDuration: presentInterval * 0.9)
        } else if let drawable {
            commandBuffer.present(drawable)
        }
        lastPresentTime = now
        drawnFrameCount = frameCount
        drawnCursorRect = cursorRect
        drawnSize = size
        drawnOverlayVersion = overlayVersion

        let counter = inFlight
        let statsBox = stats
        let gpuRing = gpuTimes
        let retry = retryAfterGPU
        let presenter = surfaces
        let shownSlot = slot
        counter.withLock { $0 += 1 }
        commandBuffer.addCompletedHandler { [weak self] cb in
            if let shownSlot, let presenter {
                presenter.show(shownSlot) { statsForPresent.withLock { $0.onScreen += 1 } }
            }
            // Keep the captured IOSurface and the overlay buffer alive until the GPU is done.
            withExtendedLifetime(frame) {}
            withExtendedLifetime(overlay) {}
            counter.withLock { $0 -= 1 }
            let gpu = max(0, cb.gpuEndTime - cb.gpuStartTime)
            statsBox.withLock { s in
                s.presented += 1
                s.gpuTime += gpu
            }
            let now = CACurrentMediaTime()
            gpuRing.mutate { ring in
                ring.append((now, gpu))
                if ring.count > 600 { ring.removeFirst(ring.count - 600) }
            }
            // A render was skipped while the GPU was busy: do it now.
            let again = retry.withLock { r -> Bool in
                let was = r
                r = false
                return was
            }
            if again { self?.requestRender() }
        }
        commandBuffer.commit()
        committed = true
    }

    // MARK: overlay

    private func drawOverlay(_ overlay: OverlayFrame, encoder: MTLRenderCommandEncoder, size: CGSize,
                             pixelsPerPoint: CGFloat) {
        let dw = size.width, dh = size.height
        let s = pixelsPerPoint
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(dw), height: Double(dh),
                                        znear: 0, zfar: 1))

        if let buffer = overlay.vertexBuffer, overlay.vertexCount > 0 {
            var u = SIMD4<Float>(Float(s), Float(s), Float(dw), Float(dh))
            encoder.setRenderPipelineState(overlayPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&u, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: overlay.vertexCount)
        }

        // Text was rasterized on the plugin thread; here it's just textured quads.
        guard !overlay.texts.isEmpty else { return }
        encoder.setRenderPipelineState(cursorPipeline)   // textured, premultiplied quad
        for t in overlay.texts {
            let r = CGRect(x: t.rect.minX * s, y: t.rect.minY * s, width: t.rect.width * s, height: t.rect.height * s)
            var ndc = SIMD4<Float>(Float(r.minX / dw * 2 - 1), Float(1 - r.minY / dh * 2),
                                   Float(r.maxX / dw * 2 - 1), Float(1 - r.maxY / dh * 2))
            encoder.setVertexBytes(&ndc, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentTexture(t.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    // MARK: NIS

    private func nisUpscale(_ src: MTLTexture, width: Int, height: Int,
                            commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard let pipeline = nisPipeline else { return nil }
        let key = SIMD4<Int>(src.width, src.height, width, height)
        if nisTexture == nil || key != nisKey {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                              width: width, height: height, mipmapped: false)
            td.storageMode = .private
            td.usage = [.shaderWrite, .shaderRead]
            nisTexture = device.makeTexture(descriptor: td)
            guard let config = NISConfig.scaler(sharpness: nisSharpness,
                                                inputWidth: src.width, inputHeight: src.height,
                                                outputWidth: width, outputHeight: height) else {
                log("NIS can't scale \(src.width)x\(src.height) -> \(width)x\(height), falling back to fsr")
                filter = .fsr
                return nil
            }
            nisConfig = config
            nisKey = key
            log("NIS: \(src.width)x\(src.height) -> \(width)x\(height), sharpness \(nisSharpness)")
        }
        guard let out = nisTexture, let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src, index: 0)
        enc.setTexture(out, index: 1)
        var config = nisConfig
        enc.setBytes(&config, length: MemoryLayout<NISConfig>.stride, index: 0)
        let groups = MTLSize(width: (width + NISConfig.blockWidth - 1) / NISConfig.blockWidth,
                             height: (height + NISConfig.blockHeight - 1) / NISConfig.blockHeight, depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: NISConfig.threadGroupSize, height: 1, depth: 1))
        enc.endEncoding()
        return out
    }

    // MARK: FSR 1

    private func fsrUpscale(_ src: MTLTexture, width: Int, height: Int,
                            commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        let wanted = SIMD2<Int>(width, height)
        if easuTexture == nil || rcasTexture == nil || wanted != fsrSize {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                              width: width, height: height, mipmapped: false)
            td.storageMode = .private
            td.usage = [.renderTarget, .shaderRead]
            easuTexture = device.makeTexture(descriptor: td)
            rcasTexture = device.makeTexture(descriptor: td)
            fsrSize = wanted
            log("FSR: \(src.width)x\(src.height) -> \(width)x\(height)")
        }
        guard let easu = easuTexture, let rcas = rcasTexture else { return nil }

        var scale = SIMD2<Float>(Float(src.width) / Float(width), Float(src.height) / Float(height))
        guard offscreenPass(commandBuffer, target: easu, pipeline: easuPipeline, input: src,
                            bytes: &scale, length: MemoryLayout<SIMD2<Float>>.stride) else { return nil }
        var con = rcasCon
        guard offscreenPass(commandBuffer, target: rcas, pipeline: rcasPipeline, input: easu,
                            bytes: &con, length: MemoryLayout<Float>.stride) else { return nil }
        return rcas
    }

    private func offscreenPass(_ commandBuffer: MTLCommandBuffer, target: MTLTexture,
                               pipeline: MTLRenderPipelineState, input: MTLTexture,
                               bytes: UnsafeRawPointer, length: Int) -> Bool {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return false }
        enc.setRenderPipelineState(pipeline)
        var full = SIMD4<Float>(0, 0, 1, 1)
        enc.setVertexBytes(&full, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.setFragmentTexture(input, index: 0)
        enc.setFragmentBytes(bytes, length: length, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        return true
    }

    // MARK: MetalFX

    private func metalFXUpscale(_ src: MTLTexture, width: Int, height: Int,
                                commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        let key = SIMD4<Int>(src.width, src.height, width, height)
        if spatialScaler == nil || key != spatialKey {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = src.width
            d.inputHeight = src.height
            d.outputWidth = width
            d.outputHeight = height
            d.colorTextureFormat = src.pixelFormat
            d.outputTextureFormat = .bgra8Unorm
            d.colorProcessingMode = .perceptual

            guard let scaler = d.makeSpatialScaler(device: device) else {
                log("MetalFX refused \(src.width)x\(src.height) -> \(width)x\(height), falling back to fsr")
                filter = .fsr
                return nil
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                              width: width, height: height, mipmapped: false)
            td.storageMode = .private
            td.usage = scaler.outputTextureUsage.union(.shaderRead)
            guard let out = device.makeTexture(descriptor: td) else { return nil }

            spatialScaler = scaler
            spatialOutput = out
            spatialKey = key
            log("MetalFX spatial: \(src.width)x\(src.height) -> \(width)x\(height)")
        }
        guard let scaler = spatialScaler, let out = spatialOutput else { return nil }
        scaler.colorTexture = src
        scaler.outputTexture = out
        scaler.inputContentWidth = src.width
        scaler.inputContentHeight = src.height
        scaler.encode(commandBuffer: commandBuffer)
        return out
    }
}
