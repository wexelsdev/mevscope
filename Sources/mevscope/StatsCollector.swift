import Foundation
import QuartzCore

/// Builds ctx.stats for plugins. Called on the plugin thread only.
///
/// numbers: game_fps, frame_time_ms, frame_time_max_ms, target_fps, dropped, shown_fps,
///          gpu_ms, gpu_max_ms, skipped, game_width, game_height, output_width, output_height,
///          refresh, sharpness, cursor_inside (0/1), low_power (0/1),
///          screen_fps (frames macOS really showed), drawable_wait_ms
/// strings: filter, scaler, title
/// arrays:  frame_times — ms between game frames that arrived since the previous tick
final class StatsCollector: @unchecked Sendable {
    private let capture: DisplayCapture
    private weak var renderer: Renderer?
    private let gate: GestureGate
    private let base: PluginStats
    private let refresh: Double

    private var recent: [Double] = []                       // last frame intervals (ms)
    private var presentedHistory: [(t: Double, n: Int, screen: Int)] = []
    private var lastWait: (sum: Double, n: Int) = (0, 0)
    private var lastSkipped = 0

    init(capture: DisplayCapture, renderer: Renderer, gate: GestureGate, base: PluginStats, refresh: Double) {
        self.capture = capture
        self.renderer = renderer
        self.gate = gate
        self.base = base
        self.refresh = refresh
    }

    func collect() -> PluginStats {
        let now = CACurrentMediaTime()
        var s = base

        // Game frames (capture timestamps).
        let fresh = capture.takeFrameIntervals()
        recent.append(contentsOf: fresh)
        if recent.count > 240 { recent.removeFirst(recent.count - 240) }

        let window = Array(recent.suffix(30))
        let mean = window.isEmpty ? 0 : window.reduce(0, +) / Double(window.count)
        let median = recent.isEmpty ? 0 : recent.sorted()[recent.count / 2]
        let dropped = median > 0 ? fresh.filter { $0 > median * 1.5 && $0 > 4 }.count : 0
        let target = median > 0 ? min(refresh, (1000 / median).rounded()) : refresh

        s.numbers["game_fps"] = mean > 0 ? 1000 / mean : 0
        s.numbers["frame_time_ms"] = mean
        s.numbers["frame_time_max_ms"] = recent.suffix(60).max() ?? 0
        s.numbers["target_fps"] = target
        s.numbers["dropped"] = Double(dropped)
        s.arrays["frame_times"] = fresh

        // What mevscope put on screen.
        if let renderer {
            let snap = renderer.statsSnapshot()
            presentedHistory.append((now, snap.presented, snap.onScreen))
            presentedHistory.removeAll { now - $0.t > 1.0 }
            if let first = presentedHistory.first, now - first.t > 0.05 {
                s.numbers["shown_fps"] = Double(snap.presented - first.n) / (now - first.t)
                s.numbers["screen_fps"] = Double(snap.onScreen - first.screen) / (now - first.t)
            } else {
                s.numbers["shown_fps"] = 0
                s.numbers["screen_fps"] = 0
            }
            let dn = snap.drawableWaits - lastWait.n
            s.numbers["drawable_wait_ms"] = dn > 0 ? (snap.drawableWait - lastWait.sum) / Double(dn) * 1000 : 0
            lastWait = (snap.drawableWait, snap.drawableWaits)
            s.numbers["skipped"] = Double(snap.skippedBusy - lastSkipped)
            lastSkipped = snap.skippedBusy

            let gpu = renderer.recentGPUTimes(since: now - 0.5)
            s.numbers["gpu_ms"] = gpu.isEmpty ? 0 : gpu.reduce(0, +) / Double(gpu.count) * 1000
            s.numbers["gpu_max_ms"] = (gpu.max() ?? 0) * 1000

            let out = renderer.outputSizeInPixels
            s.numbers["output_width"] = Double(out.width)
            s.numbers["output_height"] = Double(out.height)
        }
        s.numbers["cursor_inside"] = gate.inside ? 1 : 0
        s.numbers["low_power"] = PowerMode.isLow ? 1 : 0
        return s
    }
}
