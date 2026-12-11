import AppKit
import ApplicationServices
import Metal
import MetalKit
import QuartzCore

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

@MainActor
final class WindowEvents: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    func windowWillClose(_ notification: Notification) { onClose?() }
}

/// The game runs on an invisible virtual display. mevscope shows it upscaled in a normal
/// window (a non-activating panel, so clicking it never steals focus from the game) and
/// forwards mouse events that land on the picture to the game at the mapped position.
/// Keyboard input goes to the game directly, because the game stays the active app.
@MainActor
final class Controller {
    private let options: Options

    private var virtualDisplay: VirtualDisplay?
    private var capture: DisplayCapture?
    private var renderer: Renderer?
    private var panel: NSWindow?
    private var outputView: OutputView?
    private let windowEvents = WindowEvents()
    private var bridge: MouseBridge?
    private var cursorOverlay: CursorOverlay?
    private let gestureGate = GestureGate()
    private lazy var gestureRouter = GestureRouter(gate: gestureGate)
    private var wrangler: WindowWrangler?
    private var tracker: TargetTracker?

    private var timers: [Timer] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var keyMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var gameOnVirtual = false
    private var lastBroughtToFront = Date.distantPast
    private var fullscreenObserver: NSObjectProtocol?
    private var recentMoves: [Date] = []
    private var gameW = 0
    private var gameH = 0
    private var idleTicks = 0
    private var lastFrameCount: UInt64 = 0
    private var shuttingDown = false
    private var windowClosed = false
    private var appActivity: NSObjectProtocol?
    private var pluginHost: PluginHost?
    private var lastRenderStats = Renderer.Stats()

    init(options: Options) {
        self.options = options
    }

    func start() async {
        installSignalHandlers()
        do {
            try await run()
        } catch {
            log("error: \(error)")
            requestShutdown(code: 1)
        }
    }

    private func run() async throws {
        // 1. Permissions — before any window exists, so system prompts are never hidden.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            throw MevscopeError("""
                Screen Recording permission is missing. Allow it for your terminal (or Steam) in
                System Settings → Privacy & Security → Screen Recording, then restart that app.
                """)
        }
        try await waitForAccessibility()

        // 2. Output screen; it also decides the default game resolution and refresh rate.
        let screen = try pickScreen()
        if let w = options.gameWidth, let h = options.gameHeight {
            gameW = w; gameH = h
        } else {
            // Half of the native pixels: a clean 2x upscale with no black bars.
            let scale = screen.backingScaleFactor
            gameW = max(640, Int((screen.frame.width * scale / 2).rounded()) & ~1)
            gameH = max(360, Int((screen.frame.height * scale / 2).rounded()) & ~1)
        }
        // --fps caps the game through its display's refresh rate (vsync) unless -r says otherwise.
        let refresh = options.refresh ?? options.fps ?? Double(min(max(screen.maximumFramesPerSecond, 30), 120))

        // 3. Virtual display
        let vd = try VirtualDisplay(width: gameW, height: gameH, refresh: refresh)
        virtualDisplay = vd
        let bounds = try await vd.waitForBounds()
        vd.ensureNotMirrored()
        log("virtual display \(vd.displayID): \(gameW)x\(gameH)@\(Int(refresh)) at \(bounds.origin)")

        // Low Power Mode lowers CPU/GPU clocks; with it the game + capture + upscale often can't hold 60.
        if PowerMode.isLow {
            if options.disableLowPower {
                _ = await PowerMode.disableWhileRunning()
            } else {
                log("warning: macOS Low Power Mode is on, frame rate may be limited " +
                    "(turn it off in System Settings > Battery, or run with --disable-low-power)")
            }
        }

        // Don't let macOS throttle mevscope (App Nap) while it's in the background behind the game.
        appActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "mevscope is displaying a game")

        // 4. Output window + renderer (own thread), then capture (each new frame triggers a render)
        guard let device = MTLCreateSystemDefaultDevice() else { throw MevscopeError("no Metal device") }
        let cap = try DisplayCapture(device: device)
        capture = cap

        let br = MouseBridge(virtualBounds: bounds)
        bridge = br
        let r = try makeOutputWindow(on: screen, device: device, capture: cap, bridge: br, virtualBounds: bounds)
        cap.onNewFrame = { [weak r] in r?.requestRender() }
        r.start()
        try await cap.start(displayID: vd.displayID, width: gameW, height: gameH, fps: refresh)

        // 5. Mouse: over the picture the cursor goes "into" the game, at its edges it comes back out.
        br.onEnterByClick = { [weak self] in self?.focusGameIfNeeded() }
        // System gestures (Spaces, Mission Control) made while in the game go to the real screen.
        br.gate = gestureGate
        gestureRouter.verbose = options.verbose
        gestureRouter.onHandoff = { [weak br] in br?.handedOffForGesture() }
        if options.gestures {
            gestureRouter.start()
            installGestureGateUpdates()
        } else {
            log("gestures: off (--no-gestures)")
        }
        br.onInsideChanged = { [weak r] inside in r?.setCursorInside(inside) }
        br.start()

        // The cursor is drawn by the renderer (no capture latency); its shape comes from the system.
        let overlay = CursorOverlay(device: device)
        overlay.onChange = { [weak r] tex, size, hotSpot in r?.setCursorImage(texture: tex, size: size, hotSpot: hotSpot) }
        overlay.start()
        cursorOverlay = overlay

        // Overlay plugins (Luau): the built-in HUD and user plugins, on their own thread.
        var base = PluginStats()
        base.numbers = ["game_width": Double(gameW), "game_height": Double(gameH), "refresh": refresh,
                        "fps_limit": options.fps ?? 0,
                        "sharpness": Double(options.sharpness)]
        base.strings = ["filter": options.filter.rawValue, "scaler": options.scaler.rawValue, "title": targetName(),
                        "profile": options.appliedProfile ?? ""]
        let collector = StatsCollector(capture: cap, renderer: r, gate: gestureGate, base: base, refresh: refresh)
        let host = PluginHost(device: device, directory: options.noPlugins ? nil : options.pluginDirectory,
                              hud: options.hud)
        host.statsProvider = { collector.collect() }
        host.outputSize = { [weak r] in r?.outputSizeInPoints ?? .zero }
        host.pixelsPerPoint = { [weak r] in r?.pixelsPerPoint ?? 2 }
        host.onOverlay = { [weak r] frame in r?.setOverlay(frame) }
        host.start()
        pluginHost = host
        if !options.noPlugins {
            log("plugins folder: \(options.pluginDirectory.path)")
        }

        // 6. Launch / attach
        let tr = TargetTracker(attach: options.attach)
        tracker = tr
        let wr = WindowWrangler(target: bounds, makeFullscreen: options.gameFullscreen)
        wr.onMove = { [weak self] pid in self?.gameWindowMoved(pid: pid) }
        wrangler = wr
        if !options.command.isEmpty {
            try await tr.launch(options.command)
        }

        installHotkeys()
        installFocusFollowing()
        let tick = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timers.append(tick)
        if options.verbose {
            let stats = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.printStats() }
            }
            timers.append(stats)
        }
        log("running. The mouse drives the game while it's over the mevscope window. Ctrl+Opt+Cmd+Q: quit")
    }

    private func waitForAccessibility() async throws {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) { return }

        log("waiting for Accessibility permission for your terminal app:")
        log("  System Settings → Privacy & Security → Accessibility → enable it (or add it with +)")
        log("  (Ctrl+C to cancel)")
        for _ in 0..<240 {   // up to 2 minutes
            try await Task.sleep(nanoseconds: 500_000_000)
            if AXIsProcessTrusted() {
                log("Accessibility granted")
                return
            }
        }
        log("WARNING: still no Accessibility permission: windows won't be moved and hotkeys won't work.")
        log("         If you just enabled it, quit the terminal app completely (Cmd+Q) and reopen it.")
    }

    private func pickScreen() throws -> NSScreen {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { throw MevscopeError("no screen found") }
        if let index = options.screenIndex {
            guard index < screens.count else {
                throw MevscopeError("--screen \(index) out of range (0..\(screens.count - 1))")
            }
            return screens[index]
        }
        return screens.first { $0.displayID == CGMainDisplayID() } ?? screens[0]
    }

    private func makeOutputWindow(on screen: NSScreen, device: MTLDevice, capture: DisplayCapture,
                                  bridge: MouseBridge, virtualBounds: CGRect) throws -> Renderer {
        // Windowed size (also what you get when leaving fullscreen): game aspect, ~75% of the screen.
        let vf = screen.visibleFrame
        let aspect = Double(gameW) / Double(gameH)
        var w = vf.width * 0.75
        var h = w / aspect
        if h > vf.height * 0.75 { h = vf.height * 0.75; w = h * aspect }
        let rect = NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)

        let view = OutputView(frame: NSRect(origin: .zero, size: rect.size), device: device, vsync: options.vsync,
                              surface: options.present == .surface)
        view.autoresizingMask = [.width, .height]
        if let ow = options.outWidth, let oh = options.outHeight {
            view.fixedDrawableSize = CGSize(width: ow, height: oh)
        }

        let r = try Renderer(layer: view.metalLayer, device: device, capture: capture, filter: options.filter,
                             scaleMode: options.scaler, sharpness: options.sharpness,
                             virtualBounds: virtualBounds, fpsLimit: options.fps,
                             displayRefresh: Double(max(screen.maximumFramesPerSecond, 30)),
                             surfaceLayer: options.present == .surface ? view.surfaceLayer : nil)
        log("present: \(options.present.rawValue)")
        view.onDrawableSizeChange = { [weak r] size, pixelsPerPoint in
            r?.setDrawableSize(size, pointsToPixels: pixelsPerPoint)
        }
        bridge.renderer = r
        bridge.view = view
        view.onMouseDown = { [weak bridge] event in bridge?.clickedPicture(event) }
        view.onScroll = { [weak bridge] _ in bridge?.scrolledPicture() }

        // A normal app window. Clicks rarely reach it (over the picture the cursor is inside the
        // game), and when mevscope does get focus it hands it straight back to the game.
        let p = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        p.title = "mevscope — \(targetName())"
        p.acceptsMouseMovedEvents = true
        p.backgroundColor = .black
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.fullScreenPrimary]
        p.contentView = view
        view.updateDrawableSize()
        windowEvents.onClose = { [weak self] in
            self?.windowClosed = true          // macOS takes a closing window out of fullscreen itself
            self?.requestShutdown(closeGame: true)
        }
        p.delegate = windowEvents
        p.makeKeyAndOrderFront(nil)
        if options.windowed {
            panel = p
            showOwnSpace()
        } else {
            // Once the fullscreen Space exists, switch the screen to it (macOS doesn't do that by
            // itself for an app started from a terminal).
            fullscreenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didEnterFullScreenNotification, object: p, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let o = self.fullscreenObserver { NotificationCenter.default.removeObserver(o) }
                    self.fullscreenObserver = nil
                    self.showOwnSpace()
                }
            }
            NSApp.activate()
            p.toggleFullScreen(nil)
        }
        bridge.panel = p

        renderer = r
        outputView = view
        panel = p
        log("window on \(screen.localizedName) (\(options.windowed ? "windowed" : "fullscreen")), filter \(options.filter.rawValue), scaler \(options.scaler.rawValue)")
        return r
    }

    private func targetName() -> String {
        if let first = options.command.first {
            var path = first
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if !name.isEmpty { return name }
        }
        return options.attach ?? "game"
    }

    // MARK: game window & focus

    private func gameWindowMoved(pid: pid_t) {
        let now = Date()
        recentMoves = recentMoves.filter { now.timeIntervalSince($0) < 10 } + [now]
        if recentMoves.count == 5 {
            log("the game keeps moving back to the real screen — switch it to windowed mode in its settings")
        }
        if !gameOnVirtual {
            gameOnVirtual = true
            log("game is on the virtual display")
            // The game usually opened on the normal desktop and macOS switched the screen there:
            // bring mevscope's Space back, then give the game keyboard focus.
            showOwnSpace()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated { self?.tracker?.activate(pid: pid) }
            }
        }
    }

    /// Switch the screen to mevscope's window (its fullscreen Space). Plain app activation is
    /// only a request in recent macOS and is often refused for an app started from a terminal,
    /// so this also raises mevscope through Accessibility, like window managers do.
    private func showOwnSpace() {
        guard let w = panel else { return }
        lastBroughtToFront = Date()
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let me = AXUIElementCreateApplication(getpid())
        AXUIElementSetAttributeValue(me, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(me, kAXMainWindowAttribute as CFString, &value) == .success,
           let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() {
            AXUIElementPerformAction(v as! AXUIElement, kAXRaiseAction as CFString)
        }
    }

    /// Clicking the picture while another app (e.g. Discord) is active: hand focus to the game,
    /// so the keyboard works too. The click itself is forwarded regardless.
    private func focusGameIfNeeded() {
        guard let tracker else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if !tracker.owns(pid: front) {
            tracker.activateAny()
        }
    }

    /// Cmd+Tab / Dock to mevscope → focus the game and show the window.
    /// The game activated directly → make sure its picture is visible.
    private func installFocusFollowing() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier ?? 0
            MainActor.assumeIsolated {
                guard let self, let tracker = self.tracker, !self.shuttingDown else { return }
                if pid == getpid() {
                    if self.panel?.isMiniaturized == true { self.panel?.deminiaturize(nil) }
                    self.bridge?.setSuppressed(false)
                    if self.gameOnVirtual { tracker.activateAny() }
                    return
                }
                _ = tracker.currentPids()
                if tracker.owns(pid: pid) {
                    self.bridge?.setSuppressed(false)
                    // Game activated (e.g. Cmd+Tab) while mevscope's fullscreen Space isn't shown:
                    // switch to it; mevscope then hands focus back to the game (branch above).
                    if let w = self.panel, !(w.isOnActiveSpace && w.isVisible) || w.isMiniaturized,
                       Date().timeIntervalSince(self.lastBroughtToFront) > 1.5 {   // Space animation in flight
                        self.showOwnSpace()
                    }
                } else {
                    // Another app (Discord…): bring the cursor out and stop pulling it in on hover.
                    self.bridge?.setSuppressed(true)
                }
            }
        }
    }

    /// Gestures are redirected only while mevscope's window is fullscreen and is what's on screen.
    private func updateGestureGate() {
        guard let w = panel else {
            gestureGate.handoffEnabled = false
            return
        }
        gestureGate.handoffEnabled = w.styleMask.contains(.fullScreen) && w.isVisible
            && w.isOnActiveSpace && !w.isMiniaturized
    }

    private func installGestureGateUpdates() {
        let nc = NotificationCenter.default
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            nc.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateGestureGate() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGestureGate() }
        }
        updateGestureGate()
    }

    private func tick() {
        updateGestureGate()
        guard let tracker, let wrangler, !shuttingDown else { return }
        let pids = tracker.currentPids()
        wrangler.pullAsync(pids: pids)   // Accessibility IPC runs off the main thread

        if tracker.everHadTarget && pids.isEmpty {
            idleTicks += 1
            if idleTicks >= 20 {   // 10 s: launchers often quit and respawn the real game
                log("game exited")
                requestShutdown()
            }
        } else {
            idleTicks = 0
        }
    }

    private func printStats() {
        guard let capture else { return }
        let n = capture.frameCount
        let captured = Double(n &- lastFrameCount) / 2.0
        lastFrameCount = n
        if let renderer {
            let s = renderer.statsSnapshot()
            let presented = s.presented - lastRenderStats.presented
            let skipped = s.skippedBusy - lastRenderStats.skippedBusy
            let gpuTotal = s.gpuTime - lastRenderStats.gpuTime
            lastRenderStats = s
            let avgMs = presented > 0 ? gpuTotal / Double(presented) * 1000 : 0
            let maxMs = (renderer.recentGPUTimes(since: CACurrentMediaTime() - 2).max() ?? 0) * 1000
            log(String(format: "capture %.1f fps | shown %.1f fps | skipped (GPU busy) %d | mevscope GPU %.2f ms avg, %.2f ms max",
                       captured, Double(presented) / 2.0, skipped, avgMs, maxMs))
        } else {
            log(String(format: "capture %.1f fps", captured))
        }
    }

    // MARK: hotkeys & signals

    private func installHotkeys() {
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.contains([.control, .option, .command]) else { return }
            let code = event.keyCode
            MainActor.assumeIsolated {
                switch code {
                case 12:   // Q
                    self?.requestShutdown(closeGame: true)
                case 4:    // H
                    if let on = self?.pluginHost?.toggleHUD() { log("HUD \(on ? "on" : "off")") }
                default:
                    break
                }
            }
        }
    }

    private func installSignalHandlers() {
        // Quit from the Dock or mevscope's menu: AppKit exits right after this, so no waiting.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let tracker = self.tracker, tracker.launchedGame else { return }
                tracker.terminateAllNow()
            }
        }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.requestShutdown(closeGame: true) }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// closeGame: also quit the game (only if mevscope launched it, not for --attach).
    func requestShutdown(code: Int32 = 0, closeGame: Bool = false) {
        guard !shuttingDown else { return }
        shuttingDown = true
        Task { @MainActor in
            await self.teardown(closeGame: closeGame)
            exit(code)
        }
    }

    private func teardown(closeGame: Bool) async {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        bridge?.stop()
        gestureRouter.stop()
        cursorOverlay?.stop()
        pluginHost?.stop()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil

        // Leave fullscreen everywhere first, so no empty "Fullscreen" Spaces are left behind.
        if let tracker, let wrangler {
            let pids = tracker.currentPids()
            if wrangler.exitFullscreen(pids: pids) {
                try? await Task.sleep(nanoseconds: 900_000_000)   // let the Space animation finish
            }
        }
        if !windowClosed, let panel, panel.styleMask.contains(.fullScreen) {
            panel.toggleFullScreen(nil)
            try? await Task.sleep(nanoseconds: 900_000_000)
        }

        if closeGame, let tracker, tracker.launchedGame {
            log("closing the game")
            panel?.orderOut(nil)
            await tracker.terminateAll()
        }
        renderer?.stop()
        if let appActivity { ProcessInfo.processInfo.endActivity(appActivity) }
        appActivity = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        await capture?.stop()
        virtualDisplay = nil   // macOS moves remaining windows back to a real screen
        try? await Task.sleep(nanoseconds: 200_000_000)
        log("bye")
    }
}
