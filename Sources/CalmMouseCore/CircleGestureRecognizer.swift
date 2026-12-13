import Foundation

/// Output events from `CircleGestureRecognizer` driving a continuous radial app switcher.
public enum CircleWheelEvent: Equatable, Sendable {
    /// Initial circle completed — open the radial wheel and highlight the first step.
    case began(clockwise: Bool)
    /// Continuous real-time angular rotation while circling (positive = clockwise, negative = CCW).
    case rotate(clockwiseRadians: Double)
    /// Finger lifted (or gesture cancelled) — activate the highlighted app/window.
    case ended
}

/// Pure single-finger circular gesture recognizer (iPod click-wheel style).
/// Uses signed cumulative turning angle (`atan2(cross, dot)`) plus 2D bounding-box validation so
/// normal vertical/horizontal scrolling or zig-zags never trigger, while drawing a circle on the
/// Magic Mouse smoothly opens and scrubs through macOS's `⌘Tab` app switcher.
public final class CircleGestureRecognizer {
    public var enabled: Bool = true
    /// Cumulative turning angle (radians) required to open the switcher (~210° = ~0.6 circle).
    public var activationAngle: Double = 3.65
    /// Continued turning angle (radians) per subsequent app step (~100°).
    public var stepAngle: Double = 1.75
    /// Turning angle (radians) at which scroll suppression kicks in (~120°).
    public var suppressAngle: Double = 2.10
    /// Minimum normalized X and Y bounding-box span required for a real 2D circle.
    public var minSpan: Double = 0.065
    /// Maximum time allowed to complete the initial activation circle (seconds).
    public var maxActivationDuration: TimeInterval = 1.50

    /// True once the finger is clearly curving into a circle (or while the switcher is active)
    /// so `ScrollBlocker` can freeze page scrolling during the gesture.
    public private(set) var isSuppressingScroll = false
    /// True while the `⌘Tab` switcher is currently held open.
    public private(set) var isWheelActive = false

    private var buttonIsDown = false
    private var trackedID: Int?
    private var restingID: Int?
    private var restingOriginX: Double = 0
    private var restingOriginY: Double = 0
    // Inline 2-finger pair origin slots (zero heap allocations on 90Hz hot path)
    private var hasPair = false
    private var pairID0: Int = 0, pairOrig0X: Double = 0, pairOrig0Y: Double = 0
    private var pairID1: Int = 0, pairOrig1X: Double = 0, pairOrig1Y: Double = 0
    private var startTime: TimeInterval = 0
    private var missingSince: TimeInterval = -.infinity
    private var lastX: Double = 0
    private var lastY: Double = 0
    private var hasPrevVec = false
    private var prevDx: Double = 0
    private var prevDy: Double = 0

    // Bounding box of the current pre-activation loop
    private var minX: Double = 0, maxX: Double = 0
    private var minY: Double = 0, maxY: Double = 0

    // Signed cumulative angle: negative = clockwise (in right-handed x-right, y-up coordinates),
    // positive = counter-clockwise.
    private var signedAngle: Double = 0
    private var peakAngle: Double = 0
    private var stepAccum: Double = 0

    public init() {}

    public func physicalButton(isDown: Bool) -> CircleWheelEvent? {
        buttonIsDown = isDown
        if isDown {
            return cancelIfActive()
        }
        return nil
    }

    @discardableResult
    public func reset() -> CircleWheelEvent? {
        let wasActive = isWheelActive
        isWheelActive = false
        isSuppressingScroll = false
        trackedID = nil
        restingID = nil
        missingSince = -.infinity
        hasPair = false
        hasPrevVec = false
        signedAngle = 0
        peakAngle = 0
        stepAccum = 0
        return wasActive ? .ended : nil
    }

    private func cancelIfActive() -> CircleWheelEvent? {
        reset()
    }

    /// Processes top-surface touches (`activeTouches` before activation; `rawTouches` while active
    /// so sweeping near the mouse rim or grazing a 2nd/3rd finger never prematurely commits).
    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> CircleWheelEvent? {
        guard enabled, !buttonIsDown else {
            return cancelIfActive()
        }

        let touch: TouchSample
        if isWheelActive, let tid = trackedID {
            // Once the radial wheel is open, stay locked onto the circling finger regardless of
            // other resting/grazing fingers. Only commit `.ended` when that finger genuinely lifts!
            if let existing = touches.first(where: { $0.id == tid }) {
                missingSince = -.infinity
                touch = existing
            } else if touches.isEmpty {
                // Clean lift of all fingers — commit immediately.
                return cancelIfActive()
            } else {
                // Circling finger disappeared while another finger stayed down: wait 35ms to ignore
                // 1–2 frame capacitive flicker before committing the switch.
                if !missingSince.isFinite {
                    missingSince = t
                    return nil
                }
                if (t - missingSince) >= 0.035 {
                    return cancelIfActive()
                }
                return nil
            }
        } else if touches.count == 1 {
            restingID = nil
            hasPair = false
            touch = touches[0]
        } else if touches.count == 2 {
            // Allow circling with one finger while another finger rests stationary on the mouse.
            if let tid = trackedID, let existing = touches.first(where: { $0.id == tid }) {
                if let other = touches.first(where: { $0.id != tid }) {
                    if restingID != other.id {
                        restingID = other.id
                        restingOriginX = other.x
                        restingOriginY = other.y
                    } else if hypot(other.x - restingOriginX, other.y - restingOriginY) > 0.045 {
                        // Both fingers are moving together before activation (e.g. 2-finger swipe) — yield.
                        return cancelIfActive()
                    }
                }
                touch = existing
            } else {
                let t0 = touches[0], t1 = touches[1]
                let o0X: Double, o0Y: Double, o1X: Double, o1Y: Double
                if hasPair && t0.id == pairID0 && t1.id == pairID1 {
                    o0X = pairOrig0X; o0Y = pairOrig0Y; o1X = pairOrig1X; o1Y = pairOrig1Y
                } else if hasPair && t0.id == pairID1 && t1.id == pairID0 {
                    o0X = pairOrig1X; o0Y = pairOrig1Y; o1X = pairOrig0X; o1Y = pairOrig0Y
                } else {
                    hasPair = true
                    pairID0 = t0.id; pairOrig0X = t0.x; pairOrig0Y = t0.y
                    pairID1 = t1.id; pairOrig1X = t1.x; pairOrig1Y = t1.y
                    return nil
                }
                let d0 = hypot(t0.x - o0X, t0.y - o0Y)
                let d1 = hypot(t1.x - o1X, t1.y - o1Y)
                if d0 >= 0.015 && d1 <= 0.025 {
                    restingID = t1.id; restingOriginX = o1X; restingOriginY = o1Y
                    touch = t0
                } else if d1 >= 0.015 && d0 <= 0.025 {
                    restingID = t0.id; restingOriginX = o0X; restingOriginY = o0Y
                    touch = t1
                } else {
                    return nil
                }
            }
        } else {
            return cancelIfActive()
        }

        // Start tracking a new circling finger
        if trackedID != touch.id {
            let endedEvent = isWheelActive ? CircleWheelEvent.ended : nil
            isWheelActive = false
            isSuppressingScroll = false
            trackedID = touch.id
            startTime = t
            lastX = touch.x
            lastY = touch.y
            minX = touch.x; maxX = touch.x
            minY = touch.y; maxY = touch.y
            hasPrevVec = false
            signedAngle = 0
            peakAngle = 0
            stepAccum = 0
            return endedEvent
        }

        // Before activation, expire slow wandering paths
        if !isWheelActive && (t - startTime) > maxActivationDuration {
            startTime = t
            lastX = touch.x
            lastY = touch.y
            minX = touch.x; maxX = touch.x
            minY = touch.y; maxY = touch.y
            hasPrevVec = false
            signedAngle = 0
            peakAngle = 0
            isSuppressingScroll = false
            return nil
        }

        let dx = touch.x - lastX
        let dy = touch.y - lastY
        let stepDistSq = dx * dx + dy * dy
        // Require >= 0.008 normalized travel per vector segment to ignore stationary jitter.
        guard stepDistSq >= 0.008 * 0.008 else { return nil }

        lastX = touch.x
        lastY = touch.y
        if touch.x < minX { minX = touch.x }
        if touch.x > maxX { maxX = touch.x }
        if touch.y < minY { minY = touch.y }
        if touch.y > maxY { maxY = touch.y }

        if !hasPrevVec {
            prevDx = dx
            prevDy = dy
            hasPrevVec = true
            return nil
        }

        let cross = prevDx * dy - prevDy * dx
        let dot = prevDx * dx + prevDy * dy
        prevDx = dx
        prevDy = dy

        let deltaAngle = atan2(cross, dot)
        // Ignore unrealistic > 120° single-frame spikes
        guard abs(deltaAngle) <= 2.1 else { return nil }

        if isWheelActive {
            // Emit continuous real-time rotation on every frame (invert sign so positive = clockwise
            // in screen coordinates, matching the visual radial wheel 1:1).
            return .rotate(clockwiseRadians: -deltaAngle)
        }

        // Pre-activation winding accumulation
        signedAngle += deltaAngle
        if abs(signedAngle) > abs(peakAngle) {
            peakAngle = signedAngle
        } else if abs(peakAngle - signedAngle) > 1.40 {
            // Reversed > 80° (e.g. scrolling up then down) — reset loop cleanly.
            startTime = t
            minX = touch.x; maxX = touch.x
            minY = touch.y; maxY = touch.y
            signedAngle = 0
            peakAngle = 0
            isSuppressingScroll = false
            return nil
        }

        let spanX = maxX - minX
        let spanY = maxY - minY

        if !isSuppressingScroll && abs(signedAngle) >= suppressAngle && spanX >= 0.045 && spanY >= 0.045 {
            isSuppressingScroll = true
        }

        if abs(signedAngle) >= activationAngle && spanX >= minSpan && spanY >= minSpan {
            isWheelActive = true
            isSuppressingScroll = true
            stepAccum = 0
            let clockwise = signedAngle < 0
            return .began(clockwise: clockwise)
        }

        return nil
    }
}
