import Foundation

/// Persistent per-user Magic Mouse grip posture model learned continuously from live
/// Multitouch frames and physical clicks. Pure value type so it can be serialized to JSON
/// and unit-tested without hardware.
public struct GripProfile: Equatable, Codable, Sendable {
    public static let cols = 12
    public static let rows = 16
    public static let cellCount = cols * rows

    /// Heat grid of stationary / resting finger positions (grip & resting right finger).
    public var restingGrid: [Double]
    /// Heat grid of active scrolling finger trajectories.
    public var scrollGrid: [Double]

    public var restingSamples: Int = 0
    public var scrollSamples: Int = 0
    public var clickSamples: Int = 0

    /// Learned natural vertical scroll wrist tilt in radians (clamped to ±16°).
    /// Positive means upward vertical swipes lean slightly toward +X (right).
    public var scrollTiltAngle: Double = 0.0

    /// Learned left/right physical click finger centroids (normalized X in 0...1).
    public var leftClickCentroidX: Double = 0.34
    public var rightClickCentroidX: Double = 0.72
    public var leftClickCount: Int = 0
    public var rightClickCount: Int = 0

    /// Learned fingertip contact-size surge right before a physical switch click.
    public var pressSizeJumpEMA: Double = 0.24
    public var pressSizePeakEMA: Double = 0.92
    public var pressSamples: Int = 0

    /// Learned asymmetric side-edge grip bounds from resting touches near the thin edges.
    public var leftEdgeGripMaxX: Double = 0.06
    public var leftEdgeSamples: Int = 0
    public var rightEdgeGripMinX: Double = 0.94
    public var rightEdgeSamples: Int = 0

    public init() {
        self.restingGrid = Array(repeating: 0, count: Self.cellCount)
        self.scrollGrid = Array(repeating: 0, count: Self.cellCount)
    }

    public var totalSamples: Int { restingSamples + scrollSamples + clickSamples }

    /// Overall learning confidence in 0...1 (reaches 1.0 after 60 samples).
    public var confidence: Double {
        min(1.0, Double(totalSamples) / 60.0)
    }

    /// Confidence-blended wrist tilt angle (radians) for scroll vector straightening.
    public var effectiveScrollTiltRadians: Double {
        let weight = min(1.0, Double(scrollSamples) / 30.0)
        return min(max(scrollTiltAngle, -0.28), 0.28) * weight
    }

    /// Confidence-blended right-click split boundary X (0.42...0.65).
    public var effectiveRightClickSplitX: Double {
        let minSide = min(leftClickCount, rightClickCount)
        let weight = min(1.0, Double(minSide) / 10.0)
        let midpoint = (leftClickCentroidX + rightClickCentroidX) * 0.5
        let clamped = min(max(midpoint, 0.42), 0.65)
        return 0.60 * (1.0 - weight) + clamped * weight
    }

    /// Confidence-blended left edge rejection margin based on user's actual left-side grip.
    /// Clamped to at most 8% so a normal index/middle finger is never swallowed as an edge graze.
    public func effectiveLeftEdgeMargin(base: Double) -> Double {
        guard base > 0.001 else { return 0 }
        let weight = min(1.0, Double(leftEdgeSamples) / 20.0)
        let learned = min(max(leftEdgeGripMaxX + 0.008, 0.02), 0.08)
        return min(base * (1.0 - weight) + learned * weight, 0.08)
    }

    /// Confidence-blended right edge rejection margin based on user's actual right-side grip.
    /// Clamped to at most 8% so a normal middle finger resting near x ≈ 0.85 is never rejected.
    public func effectiveRightEdgeMargin(base: Double) -> Double {
        guard base > 0.001 else { return 0 }
        let weight = min(1.0, Double(rightEdgeSamples) / 20.0)
        let learned = min(max((1.0 - rightEdgeGripMinX) + 0.008, 0.02), 0.08)
        return min(base * (1.0 - weight) + learned * weight, 0.08)
    }

    /// Confidence-blended pre-click detector thresholds calibrated to the user's fingertip size.
    public var effectivePreClickThreshold: (minSize: Double, sizeJump: Double) {
        let weight = min(1.0, Double(pressSamples) / 15.0)
        let targetMin = min(max(pressSizePeakEMA * 0.85, 0.65), 1.35)
        let targetJump = min(max(pressSizeJumpEMA * 0.78, 0.15), 0.40)
        return (
            minSize: 0.85 * (1.0 - weight) + targetMin * weight,
            sizeJump: 0.22 * (1.0 - weight) + targetJump * weight
        )
    }

    public static func cellIndex(x: Double, y: Double) -> Int {
        let col = min(max(Int(x * Double(cols)), 0), cols - 1)
        let row = min(max(Int(y * Double(rows)), 0), rows - 1)
        return row * cols + col
    }

    public mutating func depositResting(x: Double, y: Double) {
        if restingGrid.count != Self.cellCount {
            restingGrid = Array(repeating: 0, count: Self.cellCount)
        }
        let idx = Self.cellIndex(x: x, y: y)
        restingGrid[idx] += 1.0
        // Gentle cap/decay so recent posture shifts stay responsive.
        if restingGrid[idx] > 120 {
            for i in 0..<restingGrid.count { restingGrid[i] *= 0.85 }
        }
    }

    public mutating func depositScroll(x: Double, y: Double) {
        if scrollGrid.count != Self.cellCount {
            scrollGrid = Array(repeating: 0, count: Self.cellCount)
        }
        let idx = Self.cellIndex(x: x, y: y)
        scrollGrid[idx] += 1.0
        if scrollGrid[idx] > 120 {
            for i in 0..<scrollGrid.count { scrollGrid[i] *= 0.85 }
        }
    }

    /// Guards against NaN/Inf or truncated grids if a persisted profile file was corrupted.
    public func sanitized() -> GripProfile {
        var p = self
        func clean(_ v: Double, fallback: Double, min lo: Double, max hi: Double) -> Double {
            guard v.isFinite else { return fallback }
            return Swift.min(Swift.max(v, lo), hi)
        }
        if p.restingGrid.count != Self.cellCount {
            p.restingGrid = Array(repeating: 0, count: Self.cellCount)
        } else {
            for i in 0..<p.restingGrid.count {
                if !p.restingGrid[i].isFinite || p.restingGrid[i] < 0 { p.restingGrid[i] = 0 }
            }
        }
        if p.scrollGrid.count != Self.cellCount {
            p.scrollGrid = Array(repeating: 0, count: Self.cellCount)
        } else {
            for i in 0..<p.scrollGrid.count {
                if !p.scrollGrid[i].isFinite || p.scrollGrid[i] < 0 { p.scrollGrid[i] = 0 }
            }
        }
        p.restingSamples = max(0, p.restingSamples)
        p.scrollSamples = max(0, p.scrollSamples)
        p.clickSamples = max(0, p.clickSamples)
        p.leftClickCount = max(0, p.leftClickCount)
        p.rightClickCount = max(0, p.rightClickCount)
        p.pressSamples = max(0, p.pressSamples)
        p.leftEdgeSamples = max(0, p.leftEdgeSamples)
        p.rightEdgeSamples = max(0, p.rightEdgeSamples)
        p.scrollTiltAngle = clean(p.scrollTiltAngle, fallback: 0.0, min: -0.28, max: 0.28)
        p.leftClickCentroidX = clean(p.leftClickCentroidX, fallback: 0.34, min: 0.0, max: 1.0)
        p.rightClickCentroidX = clean(p.rightClickCentroidX, fallback: 0.72, min: 0.0, max: 1.0)
        p.pressSizeJumpEMA = clean(p.pressSizeJumpEMA, fallback: 0.24, min: 0.05, max: 1.0)
        p.pressSizePeakEMA = clean(p.pressSizePeakEMA, fallback: 0.92, min: 0.3, max: 3.0)
        p.leftEdgeGripMaxX = clean(p.leftEdgeGripMaxX, fallback: 0.06, min: 0.0, max: 0.20)
        p.rightEdgeGripMinX = clean(p.rightEdgeGripMinX, fallback: 0.94, min: 0.80, max: 1.0)
        return p
    }
}

/// Online grip posture learner. Feed raw Magic Mouse Multitouch frames and physical clicks;
/// updates `profile` smoothly via EMA without storing raw history.
public final class GripLearner {
    public var profile: GripProfile
    public var learningEnabled: Bool = true

    private struct TrackedTouch {
        var id: Int
        var originX: Double
        var originY: Double
        var lastX: Double
        var lastY: Double
        var baselineSize: Double
        var lastSize: Double
        var startTime: TimeInterval
        var maxMove: Double
        var lastRestRecordedAt: TimeInterval
    }

    /// Tiny reused array (<= 5 fingers) — eliminates Set + Dictionary allocations at 90Hz.
    private var tracked: [TrackedTouch] = []
    private var buttonIsDown = false

    public init(profile: GripProfile = GripProfile()) {
        self.profile = profile
        self.tracked.reserveCapacity(6)
    }

    public func reset() {
        profile = GripProfile()
        tracked.removeAll(keepingCapacity: true)
    }

    public func physicalButton(isDown: Bool) {
        buttonIsDown = isDown
    }

    private func indexOfTracked(_ id: Int) -> Int? {
        for i in 0..<tracked.count where tracked[i].id == id { return i }
        return nil
    }

    /// Processes a raw Multitouch frame. Returns `true` if `profile` was updated.
    @discardableResult
    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> Bool {
        if touches.isEmpty {
            if !tracked.isEmpty { tracked.removeAll(keepingCapacity: true) }
            return false
        }

        // Remove lifted touches in-place with zero heap allocations.
        var idx = tracked.count - 1
        while idx >= 0 {
            let tid = tracked[idx].id
            var alive = false
            for touch in touches where touch.id == tid { alive = true; break }
            if !alive { tracked.remove(at: idx) }
            idx -= 1
        }

        guard learningEnabled else {
            for touch in touches where indexOfTracked(touch.id) == nil {
                tracked.append(TrackedTouch(
                    id: touch.id,
                    originX: touch.x, originY: touch.y,
                    lastX: touch.x, lastY: touch.y,
                    baselineSize: touch.size, lastSize: touch.size,
                    startTime: t, maxMove: 0, lastRestRecordedAt: t
                ))
            }
            return false
        }

        var updated = false

        for touch in touches {
            guard let i = indexOfTracked(touch.id) else {
                tracked.append(TrackedTouch(
                    id: touch.id,
                    originX: touch.x, originY: touch.y,
                    lastX: touch.x, lastY: touch.y,
                    baselineSize: touch.size, lastSize: touch.size,
                    startTime: t, maxMove: 0, lastRestRecordedAt: t
                ))
                continue
            }

            let stepDx = touch.x - tracked[i].lastX
            let stepDy = touch.y - tracked[i].lastY
            let stepDistSq = stepDx * stepDx + stepDy * stepDy
            let fromOriginDx = touch.x - tracked[i].originX
            let fromOriginDy = touch.y - tracked[i].originY
            let fromOrigin = (fromOriginDx * fromOriginDx + fromOriginDy * fromOriginDy).squareRoot()
            if fromOrigin > tracked[i].maxMove { tracked[i].maxMove = fromOrigin }

            // 1. Resting / grip posture sample: finger stationary for >= 0.35s.
            if !buttonIsDown, tracked[i].maxMove <= 0.018, (t - tracked[i].startTime) >= 0.35,
               (t - tracked[i].lastRestRecordedAt) >= 0.40 {
                tracked[i].lastRestRecordedAt = t
                profile.depositResting(x: touch.x, y: touch.y)
                profile.restingSamples += 1
                if touch.x < 0.08 {
                    let alpha = profile.leftEdgeSamples < 10 ? 0.25 : 0.08
                    profile.leftEdgeGripMaxX = profile.leftEdgeGripMaxX * (1 - alpha) + touch.x * alpha
                    profile.leftEdgeSamples += 1
                } else if touch.x > 0.92 {
                    let alpha = profile.rightEdgeSamples < 10 ? 0.25 : 0.08
                    profile.rightEdgeGripMinX = profile.rightEdgeGripMinX * (1 - alpha) + touch.x * alpha
                    profile.rightEdgeSamples += 1
                }
                updated = true
            }

            // 2. Active scrolling lane & wrist tilt angle sample.
            if !buttonIsDown, stepDistSq >= 0.000144, touch.x >= 0.08, touch.x <= 0.92 {
                profile.depositScroll(x: touch.x, y: touch.y)
                profile.scrollSamples += 1
                if abs(stepDy) >= abs(stepDx) * 1.35 && abs(stepDy) >= 0.015 {
                    let signedDx = stepDy >= 0 ? stepDx : -stepDx
                    let signedDy = abs(stepDy)
                    let angle = min(max(atan2(signedDx, signedDy), -0.28), 0.28)
                    let alpha = profile.scrollSamples < 25 ? 0.12 : 0.04
                    profile.scrollTiltAngle = profile.scrollTiltAngle * (1 - alpha) + angle * alpha
                }
                updated = true
            }

            // Keep a slow-moving baseline size for pre-click calibration.
            if stepDistSq < 0.0004 && !buttonIsDown {
                tracked[i].baselineSize = tracked[i].baselineSize * 0.85 + touch.size * 0.15
            }
            tracked[i].lastX = touch.x
            tracked[i].lastY = touch.y
            tracked[i].lastSize = touch.size
        }

        return updated
    }

    /// Records a physical Magic Mouse left (0) or right (1) click to calibrate click centroids
    /// and pre-click fingertip flattening thresholds.
    @discardableResult
    public func notePhysicalClick(button: Int, touches: [TouchSample]) -> Bool {
        guard learningEnabled, (button == 0 || button == 1), !touches.isEmpty else { return false }

        // Pick the finger pressing hardest (largest contact area).
        guard let primary = touches.max(by: { $0.size < $1.size }) else { return false }

        if button == 0 {
            let alpha = profile.leftClickCount < 10 ? 0.20 : 0.06
            profile.leftClickCentroidX = profile.leftClickCentroidX * (1 - alpha) + primary.x * alpha
            profile.leftClickCount += 1
        } else {
            let alpha = profile.rightClickCount < 10 ? 0.20 : 0.06
            profile.rightClickCentroidX = profile.rightClickCentroidX * (1 - alpha) + primary.x * alpha
            profile.rightClickCount += 1
        }
        profile.clickSamples += 1

        if let i = indexOfTracked(primary.id) {
            let jump = max(0, primary.size - tracked[i].baselineSize)
            if jump >= 0.08 && primary.size >= 0.55 {
                let alpha = profile.pressSamples < 15 ? 0.18 : 0.06
                profile.pressSizePeakEMA = profile.pressSizePeakEMA * (1 - alpha) + primary.size * alpha
                profile.pressSizeJumpEMA = profile.pressSizeJumpEMA * (1 - alpha) + jump * alpha
                profile.pressSamples += 1
            }
        }
        return true
    }
}
