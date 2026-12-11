import AppKit
import CoreGraphics
import Metal
import QuartzCore

/// The output view: a layer-hosting view with a CAMetalLayer that the Renderer draws into from
/// its own thread. It only sees the mouse while the cursor is on the real screen (i.e. before it
/// has "entered" the game); clicks then enter the game and are replayed there.
final class OutputView: NSView {
    let metalLayer = CAMetalLayer()
    /// --present surface: frames are shown as this layer's contents (see SurfacePresenter).
    let surfaceLayer = CALayer()
    /// -W/-H: render at a fixed size instead of the view's native pixels.
    var fixedDrawableSize: CGSize?
    var onMouseDown: ((NSEvent) -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    /// (drawable size in pixels, pixels per point)
    var onDrawableSizeChange: ((CGSize, CGFloat) -> Void)?

    init(frame: NSRect, device: MTLDevice, vsync: Bool = true, surface: Bool = false) {
        super.init(frame: frame)
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = vsync
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        if surface {
            surfaceLayer.frame = CGRect(origin: .zero, size: frame.size)
            surfaceLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            surfaceLayer.contentsGravity = .resize
            surfaceLayer.isOpaque = true
            surfaceLayer.backgroundColor = NSColor.black.cgColor
            metalLayer.addSublayer(surfaceLayer)
        }
        layer = metalLayer          // layer-hosting: we own the layer's contents
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { true }

    var drawableSize: CGSize { metalLayer.drawableSize }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.frame = CGRect(origin: .zero, size: newSize)
        CATransaction.commit()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = fixedDrawableSize
            ?? CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        metalLayer.drawableSize = size
        let pixelsPerPoint = bounds.width > 0 ? size.width / bounds.width : scale
        onDrawableSizeChange?(size, pixelsPerPoint)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onMouseDown?(event) }
    override func rightMouseDown(with event: NSEvent) { onMouseDown?(event) }
    override func otherMouseDown(with event: NSEvent) { onMouseDown?(event) }
    override func scrollWheel(with event: NSEvent) { onScroll?(event) }
}

/// Makes the mevscope window behave like a window *into* the game.
///
/// Outside the picture the cursor is a normal cursor on the real screen. When it moves onto
/// the picture, the real cursor is moved to the matching point of the invisible virtual display,
/// where the game receives genuine system mouse events (clicks, scroll, hover, drags, raw deltas).
/// Pushing against the edge of the virtual display moves it back out, just past the window edge.
/// The cursor shown over the picture is drawn by the renderer at its live position (CursorOverlay).
@MainActor
final class MouseBridge {
    let virtualBounds: CGRect           // global CG coords (top-left origin)
    weak var renderer: Renderer?
    weak var panel: NSWindow?
    weak var view: OutputView?
    var onEnterByClick: (() -> Void)?   // e.g. focus the game

    var onInsideChanged: ((Bool) -> Void)?
    private(set) var inside = false {
        didSet {
            gate?.inside = inside
            if inside != oldValue { onInsideChanged?(inside) }
        }
    }
    /// Shared with the gesture router (which can hand the cursor out to the real screen).
    var gate: GestureGate?
    /// After switching to another app, hovering over the picture doesn't pull the cursor in;
    /// a click on the picture (or switching back to the game) does.
    private(set) var suppressed = false
    private var lastOutside: CGPoint?
    private var lastInside: CGPoint?
    private var monitor: Any?
    private var timer: Timer?

    init(virtualBounds: CGRect) {
        self.virtualBounds = virtualBounds
    }

    func start() {
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            let dx = event.deltaX, dy = event.deltaY
            MainActor.assumeIsolated { self?.pushCheck(dx: dx, dy: dy) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timer?.invalidate()
        timer = nil
        if inside { leave(to: realPoint(forVirtual: lastInside ?? center(virtualBounds))) }
    }

    func setSuppressed(_ value: Bool) {
        suppressed = value
        if value, inside, let loc = currentLocation() {
            leave(to: realPoint(forVirtual: loc))
        }
    }

    // MARK: entering / leaving

    /// The gesture router just moved the cursor to the real screen for a system gesture.
    func handedOffForGesture() {
        inside = false
        lastOutside = currentLocation()
    }

    private func poll() {
        guard let loc = currentLocation() else { return }

        // A system gesture is in progress (or just ended): stay out of the game until it's over.
        if let gate, gate.isHeld {
            if inside { inside = false }
            if !virtualBounds.contains(loc) { lastOutside = loc }
            return
        }

        if inside {
            if virtualBounds.contains(loc) {
                lastInside = loc
                // Keep the hand-off point current: where this cursor is shown on the real screen.
                gate?.setExitPoint(realPoint(forVirtual: loc))
                return
            }
            // Slipped off the virtual display onto an adjacent real one.
            let from = lastInside ?? clamp(loc)
            let dir = CGVector(dx: loc.x < virtualBounds.minX ? -1 : (loc.x >= virtualBounds.maxX ? 1 : 0),
                               dy: loc.y < virtualBounds.minY ? -1 : (loc.y >= virtualBounds.maxY ? 1 : 0))
            if !tryLeave(from: from, direction: dir) {
                warp(clamp(loc))   // can't leave that way (picture covers the screen edge): stay in
            }
            return
        }

        // Outside.
        if virtualBounds.contains(loc) {
            // Wandered onto the invisible display some other way: put it back.
            warp(lastOutside ?? center(CGDisplayBounds(CGMainDisplayID())))
            return
        }
        lastOutside = loc
        guard !suppressed, NSEvent.pressedMouseButtons == 0,
              let v = virtualPoint(forReal: loc), panelIsTopmost(at: loc) else { return }
        enter(at: v)
    }

    /// Leaving by pushing against an edge of the virtual display.
    private func pushCheck(dx: CGFloat, dy: CGFloat) {
        guard inside, NSEvent.pressedMouseButtons == 0, let loc = currentLocation(),
              virtualBounds.contains(loc) else { return }
        let e: CGFloat = 1
        var dir = CGVector.zero
        if loc.x <= virtualBounds.minX + e && dx < 0 { dir.dx = -1 }
        if loc.x >= virtualBounds.maxX - 1 - e && dx > 0 { dir.dx = 1 }
        if loc.y <= virtualBounds.minY + e && dy < 0 { dir.dy = -1 }
        if loc.y >= virtualBounds.maxY - 1 - e && dy > 0 { dir.dy = 1 }
        if dir != .zero { _ = tryLeave(from: loc, direction: dir) }
    }

    private func tryLeave(from virtualPoint: CGPoint, direction: CGVector) -> Bool {
        guard var p = realPoint(forVirtual: clamp(virtualPoint)) else { return false }
        p.x += direction.dx * 4
        p.y += direction.dy * 4
        guard isOnRealScreen(p), self.virtualPoint(forReal: p) == nil else { return false }
        leave(to: p)
        return true
    }

    private func enter(at v: CGPoint) {
        gate?.setExitPoint(realPoint(forVirtual: v))
        inside = true
        lastInside = v
        warp(v)
    }

    private func leave(to p: CGPoint?) {
        inside = false
        if let p { warp(p); lastOutside = p }
    }

    /// A click on the picture while the cursor is outside (e.g. coming back from Discord):
    /// enter the game at that spot and replay the click there as a real system click.
    func clickedPicture(_ event: NSEvent) {
        guard let real = currentLocation(), let v = virtualPoint(forReal: real) else { return }
        suppressed = false
        enter(at: v)
        onEnterByClick?()

        let (downType, upType, button): (CGEventType, CGEventType, CGMouseButton)
        switch event.type {
        case .rightMouseDown: (downType, upType, button) = (.rightMouseDown, .rightMouseUp, .right)
        case .otherMouseDown: (downType, upType, button) = (.otherMouseDown, .otherMouseUp, .center)
        default: (downType, upType, button) = (.leftMouseDown, .leftMouseUp, .left)
        }
        let clicks = Int64(max(1, event.clickCount))
        // Give the warp a moment to land before the click.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            for type in [downType, upType] {
                let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: v, mouseButton: button)
                e?.setIntegerValueField(.mouseEventClickState, value: clicks)
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    /// Scrolling over the picture while outside: just enter; the following scroll events go to the game.
    func scrolledPicture() {
        guard let real = currentLocation(), let v = virtualPoint(forReal: real) else { return }
        suppressed = false
        enter(at: v)
    }

    /// Where to draw the cursor in the output view (points, top-left origin) — only while it's in the game.
    func cursorPointInView() -> CGPoint? {
        guard inside, let panel, let view, let loc = currentLocation(), virtualBounds.contains(loc),
              let real = realPoint(forVirtual: loc) else { return nil }
        let cocoa = NSPoint(x: real.x, y: primaryHeight() - real.y)
        let inView = view.convert(panel.convertPoint(fromScreen: cocoa), from: nil)
        return CGPoint(x: inView.x, y: view.bounds.height - inView.y)
    }

    // MARK: coordinate mapping (picture ↔ virtual display)

    /// Real-screen point → virtual display point, or nil if it isn't over the visible picture.
    func virtualPoint(forReal p: CGPoint) -> CGPoint? {
        guard let panel, let view, panel.isVisible, !panel.isMiniaturized,
              let layout = renderer?.lastLayout else { return nil }
        let cocoa = NSPoint(x: p.x, y: primaryHeight() - p.y)
        let inView = view.convert(panel.convertPoint(fromScreen: cocoa), from: nil)
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return nil }
        let px = Double(inView.x / b.width) * Double(view.drawableSize.width)
        let py = Double((b.height - inView.y) / b.height) * Double(view.drawableSize.height)
        let vp = layout.viewport
        guard vp.width > 0, vp.height > 0,
              px >= vp.originX, px < vp.originX + vp.width,
              py >= vp.originY, py < vp.originY + vp.height else { return nil }
        let uv = layout.uvRect
        let u = Double(uv.x) + (px - vp.originX) / vp.width * Double(uv.z)
        let v = Double(uv.y) + (py - vp.originY) / vp.height * Double(uv.w)
        return clamp(CGPoint(x: virtualBounds.minX + u * virtualBounds.width,
                             y: virtualBounds.minY + v * virtualBounds.height))
    }

    /// Virtual display point → the real-screen point where it is shown.
    func realPoint(forVirtual q: CGPoint) -> CGPoint? {
        guard let panel, let view, let layout = renderer?.lastLayout else { return nil }
        let uv = layout.uvRect, vp = layout.viewport
        guard uv.z > 0, uv.w > 0 else { return nil }
        let u = Double((q.x - virtualBounds.minX) / virtualBounds.width)
        let v = Double((q.y - virtualBounds.minY) / virtualBounds.height)
        let px = vp.originX + (u - Double(uv.x)) / Double(uv.z) * vp.width
        let py = vp.originY + (v - Double(uv.y)) / Double(uv.w) * vp.height
        let b = view.bounds
        let ds = view.drawableSize
        guard ds.width > 0, ds.height > 0 else { return nil }
        let inView = NSPoint(x: px / Double(ds.width) * b.width, y: b.height - py / Double(ds.height) * b.height)
        let screen = panel.convertPoint(toScreen: view.convert(inView, to: nil))
        return CGPoint(x: screen.x, y: primaryHeight() - screen.y)
    }

    // MARK: helpers

    private func panelIsTopmost(at p: CGPoint) -> Bool {
        guard let panel else { return false }
        let cocoa = NSPoint(x: p.x, y: primaryHeight() - p.y)
        return NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }

    private func isOnRealScreen(_ p: CGPoint) -> Bool {
        let cocoa = NSPoint(x: p.x, y: primaryHeight() - p.y)
        return NSScreen.screens.contains { screen in
            let b = CGDisplayBounds(screen.displayID)
            return !b.equalTo(virtualBounds) && screen.frame.contains(cocoa)
        }
    }

    private func primaryHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
    }

    private func currentLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, virtualBounds.minX), virtualBounds.maxX - 1),
                y: min(max(p.y, virtualBounds.minY), virtualBounds.maxY - 1))
    }

    private func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

    private func warp(_ p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
