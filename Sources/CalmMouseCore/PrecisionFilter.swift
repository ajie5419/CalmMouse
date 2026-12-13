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
        var id: Int
        var x: Double
        var y: Double
        var size: Double
    }

    /// Tiny reused array (Magic Mouse has <= 5 fingers) — zero heap allocations per frame.
    private var previous: [Sample] = []
    private var scratch: [Sample] = []

    public init() {
        previous.reserveCapacity(6)
        scratch.reserveCapacity(6)
    }

    public func reset() {
        previous.removeAll(keepingCapacity: true)
    }

    /// Returns true if any finger on the surface shows an imminent physical-press signature.
    public func detect(_ touches: [TouchSample]) -> Bool {
        guard enabled else {
            if !previous.isEmpty { previous.removeAll(keepingCapacity: true) }
            return false
        }
        if touches.isEmpty {
            if !previous.isEmpty { previous.removeAll(keepingCapacity: true) }
            return false
        }

        var triggered = false
        var anyMoving = false
        let maxMoveSq = maxMove * maxMove
        scratch.removeAll(keepingCapacity: true)

        for touch in touches {
            for prev in previous where prev.id == touch.id {
                let dx = touch.x - prev.x
                let dy = touch.y - prev.y
                let distSq = dx * dx + dy * dy
                if distSq > maxMoveSq {
                    anyMoving = true
                } else if touch.size >= minPressSize && (touch.size - prev.size) >= sizeJumpThreshold {
                    triggered = true
                }
                break
            }
            scratch.append(Sample(id: touch.id, x: touch.x, y: touch.y, size: touch.size))
        }
        swap(&previous, &scratch)
        return triggered && !anyMoving
    }
}

/// Synthetic horizontal scroll output when one finger rests on the Magic Mouse while another
/// finger swipes horizontally (macOS's native Magic Mouse driver drops horizontal scroll when
/// 2 fingers are present because it treats two-finger horizontal motion as a Space-swipe candidate).
public enum RestingHorizontalScrollOutput: Equatable, Sendable {
    case began(deltaX: Double)
    case changed(deltaX: Double)
    case ended
}

/// Detects "1 resting finger + 1 horizontally swiping finger" on the Magic Mouse surface and
/// emits normalized horizontal deltas so `TapController` can synthesize smooth continuous
/// horizontal scroll events that macOS's native driver suppresses.
public final class RestingFingerHorizontalScroll {
    public var enabled: Bool = true
    /// Minimum horizontal displacement from touch origin before committing to horizontal scroll.
    public var startThreshold: Double = 0.022
    /// Moving finger must be at least this many times more horizontal than vertical.
    public var horizontalRatio: Double = 1.4
    /// Maximum displacement allowed for the resting finger (or mover must travel >= 3× farther).
    public var restingMaxTravel: Double = 0.015

    private var buttonIsDown = false
    private var active = false
    private var hasPair = false
    private var id0: Int = 0
    private var id1: Int = 0
    private var orig0X: Double = 0, orig0Y: Double = 0
    private var orig1X: Double = 0, orig1Y: Double = 0
    private var last0X: Double = 0, last0Y: Double = 0
    private var last1X: Double = 0, last1Y: Double = 0
    private var movingIsFirst = true
    private var lastNativeHorizontalAt: TimeInterval = -.infinity

    public init() {}

    public func physicalButton(isDown: Bool) {
        buttonIsDown = isDown
    }

    /// Notify when macOS natively emitted a horizontal scroll event so we never double-scroll.
    public func noteNativeHorizontalScroll(at t: TimeInterval) {
        lastNativeHorizontalAt = t
    }

    public func reset() {
        active = false
        hasPair = false
    }

    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> RestingHorizontalScrollOutput? {
        guard enabled, !buttonIsDown, touches.count == 2 else {
            if !active && !hasPair { return nil }
            let wasActive = active
            reset()
            return wasActive ? .ended : nil
        }

        // Native driver is already emitting horizontal scroll — let it handle scrolling.
        if t - lastNativeHorizontalAt <= 0.08 {
            if !active && !hasPair { return nil }
            let wasActive = active
            reset()
            return wasActive ? .ended : nil
        }

        let raw0 = touches[0], raw1 = touches[1]

        // Match touches to our tracked (id0, id1) pair without heap allocations.
        let t0: TouchSample
        let t1: TouchSample
        if hasPair && raw0.id == id0 && raw1.id == id1 {
            t0 = raw0; t1 = raw1
        } else if hasPair && raw0.id == id1 && raw1.id == id0 {
            t0 = raw1; t1 = raw0
        } else {
            let wasActive = active
            active = false
            hasPair = true
            id0 = raw0.id; id1 = raw1.id
            orig0X = raw0.x; orig0Y = raw0.y
            orig1X = raw1.x; orig1Y = raw1.y
            last0X = raw0.x; last0Y = raw0.y
            last1X = raw1.x; last1Y = raw1.y
            return wasActive ? .ended : nil
        }

        let step0X = t0.x - last0X, step0Y = t0.y - last0Y
        let step1X = t1.x - last1X, step1Y = t1.y - last1Y
        last0X = t0.x; last0Y = t0.y
        last1X = t1.x; last1Y = t1.y

        if active {
            let stepMoverX = movingIsFirst ? step0X : step1X
            let stepResterX = movingIsFirst ? step1X : step0X
            let stepResterY = movingIsFirst ? step1Y : step0Y

            // If the resting finger suddenly moves in the same horizontal direction (user started
            // a two-finger Space swipe), yield cleanly.
            if abs(stepResterX) > 0.018 && stepResterX * stepMoverX > 0 && abs(stepResterX) >= abs(stepResterY) {
                reset()
                return .ended
            }
            return .changed(deltaX: stepMoverX)
        }

        let dx0 = t0.x - orig0X, dy0 = t0.y - orig0Y
        let dx1 = t1.x - orig1X, dy1 = t1.y - orig1Y
        let dist0 = (dx0 * dx0 + dy0 * dy0).squareRoot()
        let dist1 = (dx1 * dx1 + dy1 * dy1).squareRoot()

        @inline(__always)
        func matches(mDx: Double, mDy: Double, resterDist: Double) -> Bool {
            let absX = abs(mDx)
            guard absX >= startThreshold else { return false }
            guard absX >= abs(mDy) * horizontalRatio else { return false }
            return resterDist <= restingMaxTravel || absX >= resterDist * 3.0
        }

        if matches(mDx: dx0, mDy: dy0, resterDist: dist1) {
            active = true
            movingIsFirst = true
            // Carry 65% of the pre-threshold displacement so horizontal start feels instant
            // instead of swallowing the first ~11 pt of travel.
            return .began(deltaX: dx0 * 0.65)
        }
        if matches(mDx: dx1, mDy: dy1, resterDist: dist0) {
            active = true
            movingIsFirst = false
            return .began(deltaX: dx1 * 0.65)
        }

        return nil
    }
}

/// Edge palm/grip rejection: ignores accidental touches that land on the thin left/right edges
/// of the Magic Mouse while gripping or moving it. Touches that start in the center and swipe
/// toward an edge are never rejected.
public final class EdgeRejectionFilter {
    /// Width of the ignored band on the left edge (0.0 = off, 0.06 = 6%).
    public var leftMargin: Double
    /// Width of the ignored band on the right edge (0.0 = off, 0.06 = 6%).
    public var rightMargin: Double
    /// Convenience symmetric accessor.
    public var margin: Double {
        get { max(leftMargin, rightMargin) }
        set { leftMargin = newValue; rightMargin = newValue }
    }

    /// Tiny reused arrays (<= 5 fingers) — zero heap allocations on the 90Hz hot path.
    private struct RejectedEntry {
        var id: Int
        var originX: Double
        var originY: Double
    }
    private var rejected: [RejectedEntry] = []
    private var seenIDs: [Int] = []

    public init(margin: Double = 0.06) {
        self.leftMargin = margin
        self.rightMargin = margin
        rejected.reserveCapacity(6)
        seenIDs.reserveCapacity(6)
    }

    public func reset() {
        rejected.removeAll(keepingCapacity: true)
        seenIDs.removeAll(keepingCapacity: true)
    }

    private func isRejected(_ id: Int) -> Bool {
        for r in rejected where r.id == id { return true }
        return false
    }

    /// Filters out edge-originated grip touches and reports whether *only* edge touches are present.
    /// If a touch that started on the edge deliberately slides (> 0.035), it is promoted so
    /// right-finger scrolling never stutters.
    public func filter(_ touches: [TouchSample]) -> (touches: [TouchSample], edgeOnly: Bool) {
        guard leftMargin > 0.001 || rightMargin > 0.001 else {
            if !seenIDs.isEmpty { reset() }
            return (touches, false)
        }
        if touches.isEmpty {
            if !seenIDs.isEmpty { reset() }
            return (touches, false)
        }

        @inline(__always)
        func touchesContain(_ id: Int) -> Bool {
            for t in touches where t.id == id { return true }
            return false
        }

        if !rejected.isEmpty {
            rejected.removeAll { !touchesContain($0.id) }
        }
        if !seenIDs.isEmpty {
            seenIDs.removeAll { !touchesContain($0) }
        }

        let rightBound = 1.0 - rightMargin
        let promoteDistSq = 0.030 * 0.030
        for touch in touches {
            if !seenIDs.contains(touch.id) {
                seenIDs.append(touch.id)
                if touch.x < leftMargin || touch.x > rightBound {
                    rejected.append(RejectedEntry(id: touch.id, originX: touch.x, originY: touch.y))
                }
            } else if !rejected.isEmpty {
                // Promote a deliberately sliding finger out of edge rejection immediately
                // (horizontal swipes starting near the side edge promote even faster at 0.012
                // so browser Back/Forward gestures never get swallowed).
                var idx = rejected.count - 1
                while idx >= 0 {
                    if rejected[idx].id == touch.id {
                        let dx = touch.x - rejected[idx].originX
                        let dy = touch.y - rejected[idx].originY
                        if abs(dx) >= 0.012 || (dx * dx + dy * dy) >= promoteDistSq {
                            rejected.remove(at: idx)
                        }
                        break
                    }
                    idx -= 1
                }
            }
        }

        // Fast path (99% of frames): no rejected touches -> return input array directly with zero copy!
        if rejected.isEmpty {
            return (touches, false)
        }
        if rejected.count >= touches.count {
            return ([], true)
        }
        let accepted = touches.filter { !isRejected($0.id) }
        return (accepted, accepted.isEmpty)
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
