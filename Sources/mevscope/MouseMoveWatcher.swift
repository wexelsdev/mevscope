import CoreGraphics
import Foundation

/// Calls `onMove` whenever the mouse moves (or drags), from a listen-only event tap on its own
/// thread. Listen-only taps get copies of events and never delay them, so this doesn't add input
/// latency, and nothing is polled while the mouse is still.
final class MouseMoveWatcher: @unchecked Sendable {
    var onMove: (() -> Void)?

    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?

    func start() {
        let t = Thread { [self] in
            let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            var mask: CGEventMask = 0
            for type in types { mask |= CGEventMask(1) << CGEventMask(type.rawValue) }

            let callback: CGEventTapCallBack = { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<MouseMoveWatcher>.fromOpaque(info).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else {
                    me.onMove?()
                }
                return Unmanaged.passUnretained(event)
            }

            let info = Unmanaged.passUnretained(self).toOpaque()
            guard let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                                  options: .listenOnly, eventsOfInterest: mask,
                                                  callback: callback, userInfo: info) else {
                log("cursor: could not watch mouse movement (needs Accessibility permission)")
                return
            }
            self.tap = created
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
            let rl = CFRunLoopGetCurrent()
            self.runLoop = rl
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: created, enable: true)
            CFRunLoopRun()
        }
        t.name = "mevscope.mouse"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        onMove = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop { CFRunLoopStop(runLoop) }
        tap = nil
        runLoop = nil
    }
}
