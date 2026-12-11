import Foundation
import CoreGraphics
import CVirtualDisplay

/// A headless display the game renders into. It disappears when this object is released,
/// and macOS moves its windows back to a real screen.
@MainActor
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    let displayID: CGDirectDisplayID
    let width: Int
    let height: Int

    init(width: Int, height: Int, refresh: Double) throws {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue.main
        descriptor.name = "mevscope \(width)x\(height)"
        descriptor.maxPixelsWide = UInt32(width)
        descriptor.maxPixelsHigh = UInt32(height)
        let pixelsPerMM = 96.0 / 25.4
        descriptor.sizeInMillimeters = CGSize(width: Double(width) / pixelsPerMM,
                                              height: Double(height) / pixelsPerMM)
        descriptor.vendorID = 0x6D73   // "ms"
        descriptor.productID = 0x6373  // "cs"
        descriptor.serialNum = UInt32(truncatingIfNeeded: getpid())

        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            throw MevscopeError("could not create virtual display (CGVirtualDisplay returned nil)")
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: refresh)]
        // ObjC -applySettings: is imported into Swift as apply(_:)
        guard display.apply(settings) else {
            throw MevscopeError("virtual display rejected mode \(width)x\(height)@\(refresh)")
        }

        self.display = display
        self.displayID = display.displayID
        self.width = width
        self.height = height
    }

    /// Global CG coordinates (top-left origin) of the display, once macOS has placed it.
    func waitForBounds() async throws -> CGRect {
        for _ in 0..<50 {
            let b = CGDisplayBounds(displayID)
            if b.width >= CGFloat(width) - 1 && b.height >= CGFloat(height) - 1 {
                return b
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw MevscopeError("virtual display \(displayID) never came online")
    }

    /// If the user has display mirroring on, the new display may join the mirror set. Undo that.
    func ensureNotMirrored() {
        guard CGDisplayMirrorsDisplay(displayID) != 0 else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayMirrorOfDisplay(config, displayID, 0)
        CGCompleteDisplayConfiguration(config, .forSession)
        log("virtual display was mirrored; un-mirrored it")
    }
}
