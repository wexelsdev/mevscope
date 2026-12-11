import CoreGraphics
import Foundation
import os

/// State shared between the mouse bridge (main thread) and the gesture router (trackpad thread).
final class GestureGate: @unchecked Sendable {
    struct State {
        var inside = false              // cursor is currently "in" the game (on the virtual display)
        var exitPoint: CGPoint?         // where the cursor appears on the real screen right now
        var heldUntil = Date.distantPast
        var handoffEnabled = false      // mevscope's window is fullscreen and is the one on screen
    }
    private let state = Locked(State())

    /// Gestures are only redirected while the mevscope window is fullscreen and currently shown.
    var handoffEnabled: Bool {
        get { state.get().handoffEnabled }
        set { state.mutate { $0.handoffEnabled = newValue } }
    }

    var inside: Bool {
        get { state.get().inside }
        set { state.mutate { $0.inside = newValue } }
    }

    func setExitPoint(_ p: CGPoint?) { state.mutate { $0.exitPoint = p } }

    /// While held, the bridge must not pull the cursor back into the game.
    var isHeld: Bool { Date() < state.get().heldUntil }

    func hold(for seconds: TimeInterval) {
        state.mutate { $0.heldUntil = Date().addingTimeInterval(seconds) }
    }

    /// Atomically: if inside, mark outside + hold, and return the exit point.
    func beginHandoff(hold seconds: TimeInterval) -> CGPoint? {
        var point: CGPoint?
        state.mutate { s in
            guard s.handoffEnabled, s.inside, let p = s.exitPoint else { return }
            s.inside = false
            s.heldUntil = Date().addingTimeInterval(seconds)
            point = p
        }
        return point
    }
}

// MARK: - MultitouchSupport (private framework, loaded at runtime)

private typealias MTContactCallback = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
private typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?   // really CFMutableArrayRef
private typealias MTRegisterFn = @convention(c) (UnsafeMutableRawPointer?, MTContactCallback) -> Void
private typealias MTUnregisterFn = @convention(c) (UnsafeMutableRawPointer?, MTContactCallback) -> Void
private typealias MTStartFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
private typealias MTStopFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

/// The C callback can't capture context, so it reaches the router through this box.
private let activeRouter = Locked<GestureRouter?>(nil)

private let contactCallback: MTContactCallback = { _, _, fingers, _, _ in
    activeRouter.get()?.trackpad(fingers: Int(fingers))
    return 0
}

/// System trackpad gestures (three/four-finger swipes between Spaces, Mission Control, App Exposé)
/// act on the display under the cursor. While the cursor is inside the game that would be the
/// invisible virtual display. macOS recognizes those gestures before any app sees an event, so
/// they can't be intercepted; instead the raw trackpad touches are watched (MultitouchSupport):
/// as soon as 3+ fingers are down while the cursor is in the game, the cursor is moved out to
/// the matching point on the real screen — before the swipe is recognized — so the gesture works
/// as if made over the mevscope window. When the fingers lift, the bridge brings the cursor back
/// into the game at the same spot (unless the gesture switched away from mevscope).
final class GestureRouter: @unchecked Sendable {
    let gate: GestureGate
    var verbose = false
    /// Called on the main thread after the cursor was handed off to the real screen.
    var onHandoff: (@MainActor () -> Void)?

    private var devices: CFArray?
    private var handle: UnsafeMutableRawPointer?
    private var stopFn: MTStopFn?
    private var unregisterFn: MTUnregisterFn?
    private let fingerState = OSAllocatedUnfairLock(initialState: 0)   // last finger count

    init(gate: GestureGate) {
        self.gate = gate
    }

    func start() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW) else {
            log("gestures: MultitouchSupport not available; system gestures over the game won't work")
            return
        }
        handle = h
        guard let createList = dlsym(h, "MTDeviceCreateList"),
              let register = dlsym(h, "MTRegisterContactFrameCallback"),
              let startDev = dlsym(h, "MTDeviceStart") else {
            log("gestures: MultitouchSupport API not found")
            return
        }
        stopFn = dlsym(h, "MTDeviceStop").map { unsafeBitCast($0, to: MTStopFn.self) }
        unregisterFn = dlsym(h, "MTUnregisterContactFrameCallback").map { unsafeBitCast($0, to: MTUnregisterFn.self) }

        let list = unsafeBitCast(createList, to: MTDeviceCreateListFn.self)
        let registerCB = unsafeBitCast(register, to: MTRegisterFn.self)
        let startDevice = unsafeBitCast(startDev, to: MTStartFn.self)

        guard let array = list()?.takeRetainedValue() else {
            log("gestures: no multitouch devices")
            return
        }
        devices = array
        activeRouter.set(self)
        let count = CFArrayGetCount(array)
        for i in 0..<count {
            let dev = UnsafeMutableRawPointer(mutating: CFArrayGetValueAtIndex(array, i))
            registerCB(dev, contactCallback)
            startDevice(dev, 0)
        }
        log("gestures: watching \(count) multitouch device(s)")
    }

    func stop() {
        activeRouter.set(nil)
        if let array = devices {
            for i in 0..<CFArrayGetCount(array) {
                let dev = UnsafeMutableRawPointer(mutating: CFArrayGetValueAtIndex(array, i))
                unregisterFn?(dev, contactCallback)
                stopFn?(dev)
            }
        }
        devices = nil
    }

    /// Called from MultitouchSupport's thread for every touch frame (~100 Hz while touching).
    fileprivate func trackpad(fingers n: Int) {
        let prev = fingerState.withLock { last -> Int in
            let p = last
            last = n
            return p
        }
        let enabled = gate.handoffEnabled
        if verbose && enabled && n != prev {
            log("gestures: \(n) finger(s) on the trackpad, cursor \(gate.inside ? "in the game" : "outside")")
        }

        // Redirect only while the mevscope window is fullscreen and on screen; otherwise leave gestures alone.
        if n >= 3 && enabled {
            if let p = gate.beginHandoff(hold: 5) {
                // Out to the real screen before the system recognizes the swipe.
                CGWarpMouseCursorPosition(p)
                CGAssociateMouseAndMouseCursorPosition(1)
                if verbose { log("gestures: cursor handed to the real screen") }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.onHandoff?() }
                }
            } else if gate.isHeld {
                gate.hold(for: 5)   // fingers still down: keep the cursor out
            }
        } else if n < 3 && prev >= 3 {
            // Fingers lifted: let the cursor go back in shortly (after a Space animation, if any).
            gate.hold(for: 0.4)
        }
    }
}
