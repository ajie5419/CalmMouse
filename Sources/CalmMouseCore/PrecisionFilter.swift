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
        var anyMoving = false
        var next: [Int: Sample] = [:]
        next.reserveCapacity(touches.count)

        for touch in touches {
            if let prev = previous[touch.id] {
                let dist = hypot(touch.x - prev.x, touch.y - prev.y)
                if dist > maxMove {
                    anyMoving = true
                }
                let deltaSize = touch.size - prev.size
                if dist <= maxMove && touch.size >= minPressSize && deltaSize >= sizeJumpThreshold {
                    triggered = true
                }
            }
            next[touch.id] = Sample(x: touch.x, y: touch.y, size: touch.size)
        }
        previous = next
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
    private var movingID: Int?
    private var restingID: Int?
    private var origins: [Int: (x: Double, y: Double)] = [:]
    private var lastPos: [Int: (x: Double, y: Double)] = [:]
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
        movingID = nil
        restingID = nil
        origins.removeAll()
        lastPos.removeAll()
    }

    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> RestingHorizontalScrollOutput? {
        guard enabled, !buttonIsDown, touches.count == 2 else {
            let wasActive = active
            reset()
            return wasActive ? .ended : nil
        }

        // Native driver is already emitting horizontal scroll — let it handle scrolling.
        if t - lastNativeHorizontalAt <= 0.08 {
            let wasActive = active
            reset()
            return wasActive ? .ended : nil
        }

        let t0 = touches[0], t1 = touches[1]

        if active {
            guard let mID = movingID, let rID = restingID,
                  let mover = touches.first(where: { $0.id == mID }),
                  let rester = touches.first(where: { $0.id == rID }),
                  let prevMover = lastPos[mID],
                  let prevRester = lastPos[rID] else {
                reset()
                return .ended
            }
            let stepMoverX = mover.x - prevMover.x
            let stepResterX = rester.x - prevRester.x
            let stepResterY = rester.y - prevRester.y
            lastPos[mID] = (mover.x, mover.y)
            lastPos[rID] = (rester.x, rester.y)

            // If the resting finger suddenly moves in the same horizontal direction (user started
            // a two-finger Space swipe), yield cleanly.
            if abs(stepResterX) > 0.018 && stepResterX * stepMoverX > 0 && abs(stepResterX) >= abs(stepResterY) {
                reset()
                return .ended
            }
            return .changed(deltaX: stepMoverX)
        }

        // Not active yet: track origins for this two-finger pair.
        if origins[t0.id] == nil || origins[t1.id] == nil {
            origins = [t0.id: (t0.x, t0.y), t1.id: (t1.x, t1.y)]
            lastPos = origins
            return nil
        }

        guard let o0 = origins[t0.id], let o1 = origins[t1.id] else { return nil }
        let dx0 = t0.x - o0.x, dy0 = t0.y - o0.y
        let dx1 = t1.x - o1.x, dy1 = t1.y - o1.y
        let dist0 = hypot(dx0, dy0)
        let dist1 = hypot(dx1, dy1)

        func matches(mover: TouchSample, mDx: Double, mDy: Double, resterDist: Double) -> Bool {
            let absX = abs(mDx)
            guard absX >= startThreshold else { return false }
            guard absX >= abs(mDy) * horizontalRatio else { return false }
            return resterDist <= restingMaxTravel || absX >= resterDist * 3.0
        }

        let prev0 = lastPos[t0.id] ?? o0
        let prev1 = lastPos[t1.id] ?? o1
        lastPos[t0.id] = (t0.x, t0.y)
        lastPos[t1.id] = (t1.x, t1.y)

        if matches(mover: t0, mDx: dx0, mDy: dy0, resterDist: dist1) {
            active = true
            movingID = t0.id
            restingID = t1.id
            return .began(deltaX: t0.x - prev0.x)
        }
        if matches(mover: t1, mDx: dx1, mDy: dy1, resterDist: dist0) {
            active = true
            movingID = t1.id
            restingID = t0.id
            return .began(deltaX: t1.x - prev1.x)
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

    private var rejectedIDs: Set<Int> = []
    private var seenIDs: Set<Int> = []

    public init(margin: Double = 0.06) {
        self.leftMargin = margin
        self.rightMargin = margin
    }

    public func reset() {
        rejectedIDs.removeAll()
        seenIDs.removeAll()
    }

    /// Filters out edge-originated grip touches and reports whether *only* edge touches are present.
    public func filter(_ touches: [TouchSample]) -> (touches: [TouchSample], edgeOnly: Bool) {
        guard leftMargin > 0.001 || rightMargin > 0.001 else {
            reset()
            return (touches, false)
        }

        let currentIDs = Set(touches.map(\.id))
        rejectedIDs.formIntersection(currentIDs)
        seenIDs.formIntersection(currentIDs)

        for touch in touches {
            if !seenIDs.contains(touch.id) {
                seenIDs.insert(touch.id)
                if touch.x < leftMargin || touch.x > (1.0 - rightMargin) {
                    rejectedIDs.insert(touch.id)
                }
            }
        }

        let accepted = touches.filter { !rejectedIDs.contains($0.id) }
        let edgeOnly = !touches.isEmpty && accepted.isEmpty
        return (accepted, edgeOnly)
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
