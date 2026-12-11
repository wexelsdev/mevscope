import Foundation
import CoreMedia
import CoreVideo
import Metal
import ScreenCaptureKit

/// Immutable once created; only kept alive across the GPU completion handler.
struct CapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let cvTexture: CVMetalTexture
    let texture: MTLTexture
}

/// Streams the virtual display into IOSurface-backed Metal textures (no CPU copies).
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "mevscope.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var textureCache: CVMetalTextureCache?
    private let lock = NSLock()
    private var latest: CapturedFrame?
    private var counter: UInt64 = 0
    /// Called on the capture queue for every new frame. Set before start().
    var onNewFrame: (() -> Void)?
    /// Time between consecutive game frames (ms), by presentation timestamp. Drained by the HUD.
    private var intervals: [Double] = []
    private var lastPresentation: Double = 0

    /// Returns and clears the frame intervals collected since the last call.
    func takeFrameIntervals() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        let out = intervals
        intervals.removeAll(keepingCapacity: true)
        return out
    }

    init(device: MTLDevice) throws {
        super.init()
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            throw MevscopeError("could not create CVMetalTextureCache")
        }
        textureCache = cache
    }

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Double) async throws {
        var scDisplay: SCDisplay?
        for _ in 0..<40 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let d = content.displays.first(where: { $0.displayID == displayID }) {
                scDisplay = d
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let scDisplay else {
            throw MevscopeError("ScreenCaptureKit does not see the virtual display")
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        // Half the frame interval. With exactly 1/fps, ScreenCaptureKit throws away every frame that
        // arrives a fraction of a millisecond early, and a slightly uneven 60 fps game (Low Power
        // Mode makes it more uneven) comes out as 30–45. The rate is still capped by the virtual
        // display's refresh and the game itself.
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, (fps * 2).rounded())))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 4
        config.showsCursor = false     // the renderer draws the cursor itself, without capture latency
        config.capturesAudio = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        guard let stream else { return }
        try? await stream.stopCapture()
        self.stream = nil
    }

    func currentFrame() -> CapturedFrame? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// The latest frame and how many frames have arrived so far (changes ⇔ new picture).
    func currentFrameAndCount() -> (CapturedFrame?, UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (latest, counter)
    }

    var frameCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return counter
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        // Skip idle/blank frames: only .complete frames carry new pixels.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cache = textureCache else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil,
                                                           .bgra8Unorm, w, h, 0, &cvTexture)
        guard rc == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return }

        let frame = CapturedFrame(pixelBuffer: pixelBuffer, cvTexture: cvTexture, texture: texture)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        lock.lock()
        latest = frame
        counter &+= 1
        if pts.isFinite {
            if lastPresentation > 0, pts > lastPresentation {
                intervals.append((pts - lastPresentation) * 1000)
                if intervals.count > 1000 { intervals.removeFirst(intervals.count - 1000) }
            }
            lastPresentation = pts
        }
        lock.unlock()
        onNewFrame?()
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("capture stopped: \(error.localizedDescription)")
    }
}
