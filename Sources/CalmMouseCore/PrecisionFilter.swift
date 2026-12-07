import Foundation

/// Pre-click scroll lock: detects the sudden contact-size surge as a fingertip flattens against
/// the Magic Mouse shell ~20-40 ms before the physical switch clicks, so scrolling can be locked
/// *before* `leftMouseDown` arrives.
public final class PreClickDetector {
    public var enabled: Bool = true
    /// Minimum single-frame or short-window contact size increase that signals an imminent press.
    public var sizeJumpThreshold: Double = 0.22
    /// Minimum absolute contact size required (prevents tiny grazes from triggering).
    public var minPressSize: Double = 0.85
    /// Maximum finger travel allowed while pressing (a fast swipe is scrolling, not clicking).
    public var maxMove: Double = 0.035

    private struct Sample {
        var x: Double
        var y: Double
        var size: Double
    }

    private var previous: [Int: Sample] = [:]

    public init() {}

    public func reset() {
        previous.removeAll()
    }

    /// Returns true if any finger on the surface shows an imminent physical-press signature.
    public func detect(_ touches: [TouchSample]) -> Bool {
        guard enabled else {
            previous.removeAll()
            return false
        }

        var triggered = false
        var next: [Int: Sample] = [:]
        next.reserveCapacity(touches.count)

        for touch in touches {
            if let prev = previous[touch.id] {
                let dist = hypot(touch.x - prev.x, touch.y - prev.y)
                let deltaSize = touch.size - prev.size
                if dist <= maxMove && touch.size >= minPressSize && deltaSize >= sizeJumpThreshold {
                    triggered = true
                }
            }
            next[touch.id] = Sample(x: touch.x, y: touch.y, size: touch.size)
        }
        previous = next
        return triggered
    }
}

/// Click anti-jitter filter: absorbs tiny accidental cursor drags (2-4 px) during the first
/// ~60 ms after a stiff Magic Mouse physical button press, without delaying intentional drags
/// that move past `maxDistance`.
public final class ClickJitterFilter {
    public var enabled: Bool = true
    public var maxDuration: TimeInterval = 0.06
    public var maxDistance: Double = 4.5

    private var holding = false
    private var anchorX: Double = 0
    private var anchorY: Double = 0
    private var downAt: TimeInterval = 0

    public init() {}

    public func buttonDown(x: Double, y: Double, at t: TimeInterval) {
        guard enabled else { holding = false; return }
        holding = true
        anchorX = x
        anchorY = y
        downAt = t
    }

    public func buttonUp() {
        holding = false
    }

    public func reset() {
        holding = false
    }

    /// Returns true if this drag event is tiny click-press hand wobble and should be swallowed.
    public func shouldSwallowDrag(x: Double, y: Double, at t: TimeInterval) -> Bool {
        guard enabled, holding else { return false }
        if t - downAt > maxDuration {
            holding = false
            return false
        }
        if hypot(x - anchorX, y - anchorY) > maxDistance {
            holding = false
            return false
        }
        return true
    }
}
