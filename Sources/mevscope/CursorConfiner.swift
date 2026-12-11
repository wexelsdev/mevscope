import AppKit
import CoreGraphics

/// Keeps the real cursor inside the virtual display. Because the cursor physically lives there,
/// clicks go straight to the game and no input forwarding is needed; the user sees the cursor
/// because ScreenCaptureKit draws it into the captured frames.
@MainActor
final class CursorConfiner {
    let bounds: CGRect
    var enabled = true
    private var monitor: Any?
    private var timer: Timer?

    init(bounds: CGRect) {
        self.bounds = bounds
    }

    func start() {
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clamp() }
        }
        // Safety net in case some events never reach the global monitor.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.clamp() }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
    }

    func warpToCenter() {
        Self.warp(to: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    static func warp(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)   // removes the post-warp input freeze
    }

    private func clamp() {
        guard enabled, let location = CGEvent(source: nil)?.location else { return }
        let r = bounds.insetBy(dx: 1, dy: 1)
        if r.contains(location) { return }
        let p = CGPoint(x: min(max(location.x, r.minX), r.maxX - 1),
                        y: min(max(location.y, r.minY), r.maxY - 1))
        Self.warp(to: p)
    }
}
