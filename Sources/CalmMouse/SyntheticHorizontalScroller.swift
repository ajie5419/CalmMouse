import Foundation
import CoreGraphics
import CalmMouseCore

/// Synthesizes smooth continuous horizontal scroll events (including 120Hz ProMotion coasting,
/// adaptive low-speed smoothing, sub-pixel carry, and `.mayBegin` browser swipe handshakes)
/// when one finger rests on the Magic Mouse while another swipes horizontally.
final class SyntheticHorizontalScroller {
    private var cachedNaturalScroll: Bool = true
    private var lastNaturalScrollCheck: TimeInterval = -.infinity
    private var smoothX: Double = 0
    private var smoothInit = false
    private var lastAt: TimeInterval = 0
    private var velocityX: Double = 0
    private var coastTimer: Timer?
    private var coastVelocity: Double = 0
    private var coastLastAt: TimeInterval = 0
    private var coastBegan = false
    private var coastBaseTouchCount = 0
    private var gestureOpen = false
    private var subpixelRemX: Double = 0

    /// Cached event source (zero per-frame IPC creation overhead).
    private lazy var eventSource: CGEventSource? = {
        let s = CGEventSource(stateID: .combinedSessionState)
        s?.localEventsSuppressionInterval = 0
        return s
    }()

    private(set) var framesEmitted = 0

    /// Notifies `TapController` of real scroll motion so taps/double-taps stay cleanly vetoed.
    var onScrollActivity: ((_ magnitude: Double, _ at: TimeInterval) -> Void)?

    func resetMetrics() {
        framesEmitted = 0
    }

    func resetState() {
        stopCoast(sendEnd: true)
        gestureOpen = false
        smoothInit = false
        velocityX = 0
    }

    /// Stops synthetic horizontal momentum coast immediately if a new finger lands on the surface.
    func handleTouchCount(_ count: Int) {
        guard coastTimer != nil else { return }
        if count < coastBaseTouchCount {
            coastBaseTouchCount = count
        } else if count > coastBaseTouchCount {
            stopCoast(sendEnd: true)
        }
    }

    func stopCoast(sendEnd: Bool) {
        guard let timer = coastTimer else { return }
        timer.invalidate()
        coastTimer = nil
        subpixelRemX = 0
        if sendEnd && coastBegan {
            emitEvent(pointX: 0, scrollPhase: 0, momentumPhase: 3)
        }
        coastBegan = false
        coastVelocity = 0
    }

    func post(
        _ output: RestingHorizontalScrollOutput,
        scale: Double,
        acceleration: Double = 1.0,
        reverse: Bool,
        smoothing: Double = 0.0,
        momentumDecay: Double = 0.0,
        currentTouchCount: Int
    ) {
        let now = MachTime.now()
        if now - lastNaturalScrollCheck >= 5.0 {
            lastNaturalScrollCheck = now
            cachedNaturalScroll = (CFPreferencesCopyAppValue(
                "com.apple.swipescrolldirection" as CFString,
                kCFPreferencesAnyApplication
            ) as? Bool) ?? true
        }
        let sign: Double = (cachedNaturalScroll ? 1.0 : -1.0) * (reverse ? -1.0 : 1.0)
        let pointsPerUnit = 520.0

        @inline(__always)
        func applyAccel(_ raw: Double) -> Double {
            guard abs(acceleration - 1.0) > 1e-6 else { return raw }
            let mag = abs(raw)
            guard mag > 0 else { return raw }
            let factor = min(max(pow(max(mag, 0.5) / 10.0, acceleration - 1.0), 0.25), 4.0)
            return raw * factor
        }

        switch output {
        case .began(let dx):
            stopCoast(sendEnd: true)
            let rawX = applyAccel(dx * pointsPerUnit * scale * sign)
            smoothX = rawX
            smoothInit = true
            lastAt = now
            velocityX = 0
            gestureOpen = true
            Diagnostics.record(.scroll, "resting-finger horizontal scroll began")
            emitEvent(pointX: 0, scrollPhase: 128, momentumPhase: 0)
            emitEvent(pointX: rawX, scrollPhase: 1, momentumPhase: 0)

        case .changed(let dx):
            let rawX = applyAccel(dx * pointsPerUnit * scale * sign)
            let dt = max(now - lastAt, 0.004)
            lastAt = now

            var outX = rawX
            if smoothing > 0.01 && smoothInit {
                let mag = abs(rawX)
                let speedFactor = max(0.0, min(1.0, (18.0 - mag) / 14.0))
                let w = min(max(smoothing, 0.0), 1.0) * 0.65 * speedFactor
                let alpha = 1.0 - w
                smoothX = alpha * rawX + w * smoothX
                outX = smoothX
            } else {
                smoothX = rawX
                smoothInit = true
            }

            let instVel = outX / dt
            velocityX = velocityX * 0.55 + instVel * 0.45
            if abs(outX) < 0.05 { return }
            if abs(outX) >= 2.0 {
                onScrollActivity?(abs(outX), now)
            }
            emitEvent(pointX: outX, scrollPhase: 2, momentumPhase: 0)

        case .ended:
            guard gestureOpen else { return }
            gestureOpen = false
            emitEvent(pointX: 0, scrollPhase: 4, momentumPhase: 0)
            smoothInit = false
            if momentumDecay > 0.05 && abs(velocityX) > 120.0 && (now - lastAt) < 0.06 {
                startCoast(initialVelocity: velocityX, decay: momentumDecay, baseTouchCount: currentTouchCount)
            }
            velocityX = 0
        }
    }

    private func startCoast(initialVelocity: Double, decay: Double, baseTouchCount: Int) {
        stopCoast(sendEnd: false)
        let tick = 1.0 / 120.0
        let lambda = 13.5 - min(max(decay, 0.0), 1.0) * 10.0
        coastVelocity = initialVelocity
        coastLastAt = MachTime.now()
        coastBegan = false
        coastBaseTouchCount = baseTouchCount
        subpixelRemX = 0
        let timer = Timer(timeInterval: tick, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = MachTime.now()
            let dt = min(max(now - self.coastLastAt, 0.002), 0.04)
            self.coastLastAt = now
            let stepX = self.coastVelocity * dt
            if abs(self.coastVelocity) < 18.0 {
                self.stopCoast(sendEnd: true)
                return
            }
            let phase: Int64 = self.coastBegan ? 2 : 1
            self.coastBegan = true
            self.emitEvent(pointX: stepX, scrollPhase: 0, momentumPhase: phase)
            self.coastVelocity *= exp(-lambda * dt)
        }
        RunLoop.main.add(timer, forMode: .common)
        coastTimer = timer
    }

    private func emitEvent(pointX: Double, scrollPhase: Int64, momentumPhase: Int64) {
        let emitIntX: Int64
        if scrollPhase == 4 || momentumPhase == 3 {
            subpixelRemX = 0
            emitIntX = 0
        } else if pointX != 0 {
            let total = pointX + subpixelRemX
            let rounded = total.rounded()
            subpixelRemX = total - rounded
            emitIntX = Int64(rounded)
        } else {
            emitIntX = 0
        }
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: TapController.syntheticScrollTag)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if let invertedField = CGEventField(rawValue: 137) {
            event.setIntegerValueField(invertedField, value: cachedNaturalScroll ? 1 : 0)
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64((pointX / 10.0).rounded()))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: emitIntX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: pointX / 10.0)
        event.post(tap: .cghidEventTap)
        if emitIntX != 0 { framesEmitted += 1 }
    }
}
