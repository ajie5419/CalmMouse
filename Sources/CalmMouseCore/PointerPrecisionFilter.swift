import Foundation

/// Pre-Click Pointer Freeze: absorbs tiny shell-flex cursor wobble (`<= maxWobble`) in the ~50ms
/// window between `PreClickDetector` spotting finger-flattening pressure buildup and the stiff
/// Magic Mouse switch clicking.
///
/// Works purely by returning `true` to swallow tiny pre-click `mouseMoved` events (zero cursor
/// warping, zero coordinate drift, zero feedback loops).
public final class PreClickPointerFreeze {
    public var enabled: Bool = true
    public var maxDuration: TimeInterval = 0.050
    public var maxWobble: Double = 2.5

    private var activeUntil: TimeInterval = -.infinity
    private var accumX: Double = 0
    private var accumY: Double = 0

    public init() {}

    /// True while a pre-click freeze window has been armed and not yet cleared.
    public var isArmed: Bool {
        enabled && activeUntil.isFinite
    }

    public func reset() {
        activeUntil = -.infinity
        accumX = 0
        accumY = 0
    }

    public func notePreClick(at t: TimeInterval) {
        guard enabled else { return }
        activeUntil = t + maxDuration
        accumX = 0
        accumY = 0
    }

    /// Physical button press or release hands off cleanly to `ClickJitterFilter`.
    public func notePhysicalButton() {
        reset()
    }

    /// Returns `true` if this `mouseMoved` delta is tiny pre-click shell wobble and should be swallowed.
    public func shouldSwallowMove(dx: Double, dy: Double, at t: TimeInterval) -> Bool {
        guard enabled, activeUntil.isFinite else { return false }
        if t > activeUntil {
            reset()
            return false
        }
        accumX += dx
        accumY += dy
        if hypot(accumX, accumY) <= maxWobble {
            return true
        }
        // User moved deliberately past wobble budget — release immediately.
        reset()
        return false
    }
}
