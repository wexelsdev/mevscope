import Foundation
import Luau
import Metal
import QuartzCore

/// Everything plugins get in ctx.stats, gathered once per tick.
struct PluginStats {
    var numbers: [String: Double] = [:]
    var strings: [String: String] = [:]
    var arrays: [String: [Double]] = [:]
}

/// Runs Luau overlay plugins on its own thread (~30 times a second) and hands the combined
/// drawing to the renderer. Plugins come from:
///   - the built-in HUD ("hud"), shown with --hud or Ctrl+Opt+Cmd+H
///   - *.luau files in the plugins folder (hot-reloaded when they change);
///     a file named hud.luau replaces the built-in HUD.
/// A plugin that errors is reported once and switched off until its file changes.
final class PluginHost: @unchecked Sendable {
    private final class Plugin {
        let name: String
        let url: URL?
        let modified: Date?
        var handle: OpaquePointer?
        var failed = false
        var frames = 0          // on_frame calls so far (the first ones load fonts etc. and are slow)
        var overruns = 0        // consecutive time-budget overruns

        init(name: String, url: URL?, modified: Date?, source: String) {
            self.name = name
            self.url = url
            self.modified = modified
            let h = ms_plugin_create(name)
            handle = h
            let rc = source.withCString { ptr in ms_plugin_load(h, ptr, strlen(ptr)) }
            if rc != 0 {
                failed = true
                log("plugin \(name): \(String(cString: ms_plugin_error(h)))")
            } else {
                log("plugin \(name) loaded\(url.map { " from \($0.path)" } ?? " (built-in)")")
            }
        }

        deinit {
            if let handle { ms_plugin_destroy(handle) }
        }
    }

    private let queue = DispatchQueue(label: "mevscope.plugins", qos: .utility)
    private let device: MTLDevice
    private let directory: URL?
    private let hudOn: Locked<Bool>
    private var plugins: [Plugin] = []        // queue only
    private var timer: DispatchSourceTimer?
    private var version = 0
    private var sentEmpty = true
    private var lastScan: CFTimeInterval = 0
    private let rate: Double
    /// Time budget per on_frame call. Generous for the first calls (first text measurement loads
    /// fonts); a plugin is switched off only after several overruns in a row.
    private let budgetMs: Double = 16
    private let warmupBudgetMs: Double = 500
    private let warmupFrames = 10
    private let maxOverruns = 5

    /// Called on the plugin thread once per tick.
    var statsProvider: (() -> PluginStats)?
    /// Output size in points (called on the plugin thread).
    var outputSize: (() -> CGSize)?
    /// Pixels per point of the output, for rasterizing text (called on the plugin thread).
    var pixelsPerPoint: (() -> CGFloat)?
    /// Text is rasterized here, on the plugin thread, so the render thread only draws textures.
    private lazy var textCache = TextCache(device: device)
    /// Receives each finished overlay (nil = nothing to draw).
    var onOverlay: ((OverlayFrame?) -> Void)?

    init(device: MTLDevice, directory: URL?, hud: Bool, rate: Double = 30) {
        self.device = device
        self.directory = directory
        self.hudOn = Locked(hud)
        self.rate = rate
    }

    var hudEnabled: Bool { hudOn.get() }

    @discardableResult
    func toggleHUD() -> Bool {
        var now = false
        hudOn.mutate { $0.toggle(); now = $0 }
        return now
    }

    func start() {
        queue.async { [self] in
            if let directory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            reload()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1.0 / rate, leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            plugins.removeAll()
        }
    }

    // MARK: loading (plugin thread)

    private func userPluginFiles() -> [(name: String, url: URL, modified: Date)] {
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]) else { return [] }
        return urls.filter { $0.pathExtension == "luau" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (url.deletingPathExtension().lastPathComponent, url, modified)
            }
    }

    /// (Re)loads plugins whose files are new or changed; drops deleted ones.
    private func reload() {
        let files = userPluginFiles()
        var next: [Plugin] = []

        if !files.contains(where: { $0.name == "hud" }) {
            next.append(plugins.first { $0.name == "hud" && $0.url == nil }
                        ?? Plugin(name: "hud", url: nil, modified: nil, source: builtinHUDSource))
        }
        for f in files {
            if let existing = plugins.first(where: { $0.url == f.url && $0.modified == f.modified }) {
                next.append(existing)
            } else if let source = try? String(contentsOf: f.url, encoding: .utf8) {
                next.append(Plugin(name: f.name, url: f.url, modified: f.modified, source: source))
            } else {
                log("plugin \(f.name): could not read \(f.url.path)")
            }
        }
        plugins = next
    }

    // MARK: running (plugin thread)

    private func tick() {
        let now = CACurrentMediaTime()
        if now - lastScan > 1 {
            lastScan = now
            reload()
        }

        let size = outputSize?() ?? .zero
        guard size.width > 0, size.height > 0 else { return }
        let hud = hudOn.get()
        let active = plugins.filter { !$0.failed && $0.handle != nil && ($0.name != "hud" || hud) }

        // Stats are gathered every tick (they drain counters), even when nothing is shown.
        let stats = statsProvider?() ?? PluginStats()
        guard !active.isEmpty else {
            publish(vertices: [], texts: [])
            return
        }

        var vertices: [OverlayVertex] = []
        var texts: [OverlayText] = []
        for p in active {
            guard let h = p.handle else { continue }
            for (k, v) in stats.numbers { ms_plugin_set_number(h, k, v) }
            for (k, v) in stats.strings { ms_plugin_set_string(h, k, v) }
            for (k, v) in stats.arrays {
                v.withUnsafeBufferPointer { ms_plugin_set_numbers(h, k, $0.baseAddress, Int32($0.count)) }
            }
            let budget = p.frames < warmupFrames ? warmupBudgetMs : budgetMs
            p.frames += 1
            if ms_plugin_frame(h, Double(size.width), Double(size.height), now, budget) != 0 {
                let message = String(cString: ms_plugin_error(h))
                if message.contains("time budget") {
                    p.overruns += 1
                    if p.overruns < maxOverruns { continue }   // skip this frame, try again next tick
                    log("plugin \(p.name) stopped: too slow (\(maxOverruns) frames over \(Int(budgetMs)) ms in a row)")
                } else {
                    log("plugin \(p.name) stopped: \(message)")
                }
                p.failed = true
                continue
            }
            p.overruns = 0
            let n = Int(ms_plugin_command_count(h))
            if n > 0, let cmds = ms_plugin_commands(h) {
                OverlayBuilder.append(cmds, count: n, vertices: &vertices, texts: &texts)
            }
        }
        publish(vertices: vertices, texts: texts)
    }

    private func publish(vertices: [OverlayVertex], texts: [OverlayText]) {
        if vertices.isEmpty && texts.isEmpty {
            if !sentEmpty {
                sentEmpty = true
                onOverlay?(nil)
            }
            return
        }
        sentEmpty = false
        version += 1
        let buffer = vertices.isEmpty ? nil : vertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }

        // Rasterize text now (cached per string/size/color), not on the render thread.
        let scale = max(pixelsPerPoint?() ?? 2, 0.5)
        textCache.beginFrame()
        var quads: [OverlayTextQuad] = []
        quads.reserveCapacity(texts.count)
        for t in texts {
            guard let made = textCache.texture(for: t, scale: scale) else { continue }
            let tex = made.0, size = made.1
            var x = CGFloat(t.x)
            if t.align == 1 { x -= size.width / 2 } else if t.align == 2 { x -= size.width }
            quads.append(OverlayTextQuad(texture: tex, rect: CGRect(x: x, y: CGFloat(t.y),
                                                                     width: size.width, height: size.height)))
        }
        onOverlay?(OverlayFrame(vertexBuffer: buffer, vertexCount: vertices.count, texts: quads, version: version))
    }
}
