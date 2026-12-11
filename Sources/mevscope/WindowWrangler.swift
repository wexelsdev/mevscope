import AppKit
import ApplicationServices

/// Moves the target's windows onto the virtual display via the Accessibility API and,
/// optionally, puts the main window into macOS fullscreen there (no menu bar, no title bar).
///
/// Accessibility calls are synchronous IPC into the game: while the game is busy they can block
/// for a long time. So everything here runs on a background queue with a short messaging timeout,
/// never on the main thread.
final class WindowWrangler: @unchecked Sendable {
    let target: CGRect   // global CG coordinates, top-left origin
    let makeFullscreen: Bool

    /// Called on the main thread after a window of `pid` was moved onto the virtual display.
    var onMove: (@MainActor (pid_t) -> Void)?

    private let queue = DispatchQueue(label: "mevscope.wrangler", qos: .utility)
    private var busy = false                      // touched on main only
    private var fullscreenRequested = Set<CFHashCode>()   // touched on `queue` only
    private var warnedTooBig = Set<CFHashCode>()

    private static let fullScreenAttribute = "AXFullScreen"
    private static let axTimeout: Float = 0.25

    init(target: CGRect, makeFullscreen: Bool) {
        self.target = target
        self.makeFullscreen = makeFullscreen
    }

    /// Call from the main thread. Skips if the previous pass hasn't finished yet.
    @MainActor
    func pullAsync(pids: Set<pid_t>) {
        guard !busy, !pids.isEmpty else { return }
        busy = true
        queue.async { [self] in
            let moved = pull(pids: pids)
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    busy = false
                    for pid in moved { onMove?(pid) }
                }
            }
        }
    }

    /// Window ids of the game seen on the previous pass (queue only).
    private var knownWindows = Set<CGWindowID>()

    /// Cheap check through the WindowServer — doesn't involve the game at all. Accessibility calls
    /// are answered on the game's main thread (the one that renders), so they cost the game frames;
    /// they're only made when a game window is off the virtual display or a new one appeared.
    private func needsAccessibilityPass(pids: Set<pid_t>) -> Bool {
        guard let infos = CGWindowListCopyWindowInfo([.excludeDesktopElements], 0) as? [[String: Any]] else {
            return true
        }
        var ids = Set<CGWindowID>()
        var offTarget = false
        for info in infos {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width > 1, rect.height > 1 else { continue }
            ids.insert(id)
            if !target.contains(CGPoint(x: rect.midX, y: rect.midY)) { offTarget = true }
        }
        let newWindow = !ids.subtracting(knownWindows).isEmpty
        knownWindows = ids
        return offTarget || newWindow
    }

    /// Runs on `queue`. Returns the pids whose windows were moved.
    private func pull(pids: Set<pid_t>) -> [pid_t] {
        guard needsAccessibilityPass(pids: pids) else { return [] }
        var moved: [pid_t] = []
        let me = getpid()
        for pid in pids where pid != me {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.axTimeout)
            guard let windows = copy(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }

            for window in windows {
                AXUIElementSetMessagingTimeout(window, Self.axTimeout)
                if (copy(window, kAXMinimizedAttribute) as? Bool) == true { continue }
                let key = CFHash(window)

                // Already fullscreen: fine if on the virtual display; otherwise take it out first.
                if (copy(window, Self.fullScreenAttribute) as? Bool) == true {
                    if let pos = positionOf(window), target.contains(CGPoint(x: pos.x + 1, y: pos.y + 1)) {
                        continue
                    }
                    AXUIElementSetAttributeValue(window, Self.fullScreenAttribute as CFString, kCFBooleanFalse)
                    log("game was fullscreen on the real screen; leaving fullscreen to move it")
                    continue   // the exit animation takes a moment; move it on a later pass
                }

                guard var size = sizeOf(window), let pos = positionOf(window) else { continue }
                let frame = CGRect(origin: pos, size: size)
                let onTarget = target.contains(CGPoint(x: frame.midX, y: frame.midY))

                if !onTarget {
                    if size.width > target.width || size.height > target.height {
                        set(window, kAXSizeAttribute,
                            value: CGSize(width: min(size.width, target.width), height: min(size.height, target.height)))
                        size = sizeOf(window) ?? size
                    }
                    let origin = CGPoint(x: target.minX + max(0, (target.width - size.width) / 2),
                                         y: target.minY + max(0, (target.height - size.height) / 2))
                    set(window, kAXPositionAttribute, value: origin)

                    let title = (copy(window, kAXTitleAttribute) as? String) ?? "?"
                    log("moved window \"\(title)\" (pid \(pid)) to the virtual display")
                    moved.append(pid)
                }

                if (size.width > target.width + 1 || size.height > target.height + 1),
                   warnedTooBig.insert(key).inserted {
                    log("window is \(Int(size.width))x\(Int(size.height)), bigger than the virtual display " +
                        "\(Int(target.width))x\(Int(target.height)) (its minimum size). Use a larger -w/-h.")
                }

                if makeFullscreen, isStandardWindow(window), !fullscreenRequested.contains(key) {
                    fullscreenRequested.insert(key)
                    let element = window
                    queue.asyncAfter(deadline: .now() + 0.8) {
                        let err = AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanTrue)
                        if err == .success {
                            log("game window set to fullscreen on the virtual display")
                        } else {
                            log("could not make the game window fullscreen (AX error \(err.rawValue)); " +
                                "try a larger -w/-h, or --no-game-fullscreen")
                        }
                    }
                }
            }
        }
        return moved
    }

    /// Take the game's windows out of macOS fullscreen (synchronously). Called on quit, before the
    /// virtual display disappears; otherwise an empty "Fullscreen" Space can be left behind.
    func exitFullscreen(pids: Set<pid_t>) -> Bool {
        var any = false
        for pid in pids where pid != getpid() {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.axTimeout)
            guard let windows = copy(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for window in windows {
                AXUIElementSetMessagingTimeout(window, Self.axTimeout)
                if (copy(window, Self.fullScreenAttribute) as? Bool) == true {
                    AXUIElementSetAttributeValue(window, Self.fullScreenAttribute as CFString, kCFBooleanFalse)
                    any = true
                }
            }
        }
        return any
    }

    // MARK: AX helpers

    private func isStandardWindow(_ window: AXUIElement) -> Bool {
        (copy(window, kAXSubroleAttribute) as? String) == (kAXStandardWindowSubrole as String)
    }

    private func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private func positionOf(_ element: AXUIElement) -> CGPoint? {
        guard let v = copy(element, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private func sizeOf(_ element: AXUIElement) -> CGSize? {
        guard let v = copy(element, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    private func set(_ element: AXUIElement, _ attribute: String, value: CGPoint) {
        var v = value
        if let ax = AXValueCreate(.cgPoint, &v) {
            AXUIElementSetAttributeValue(element, attribute as CFString, ax)
        }
    }

    private func set(_ element: AXUIElement, _ attribute: String, value: CGSize) {
        var v = value
        if let ax = AXValueCreate(.cgSize, &v) {
            AXUIElementSetAttributeValue(element, attribute as CFString, ax)
        }
    }
}
