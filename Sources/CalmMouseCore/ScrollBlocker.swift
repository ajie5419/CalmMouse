import Foundation

// MARK: - Event model (framework-free so it can be unit-tested)

/// Mirrors CGScrollPhase.
public enum ScrollPhase: Equatable, Sendable {
    case none, mayBegin, began, changed, ended, cancelled
}

/// Mirrors CGMomentumScrollPhase.
public enum MomentumPhase: Equatable, Sendable {
    case none, began, continued, ended
}

public struct ScrollEvent: Equatable, Sendable {
    public var timestamp: TimeInterval
    /// True when the event came from a device we identified as a Magic Mouse.
    public var fromMagicMouse: Bool
    public var isContinuous: Bool
    public var phase: ScrollPhase
    public var momentum: MomentumPhase
    /// Horizontal point delta (CGEvent axis 2).
    public var deltaX: Double
    /// Vertical point delta (CGEvent axis 1).
    public var deltaY: Double
    public var modifiers: ModifierCombo

    public init(timestamp: TimeInterval, fromMagicMouse: Bool = true, isContinuous: Bool = true,
                phase: ScrollPhase = .none, momentum: MomentumPhase = .none,
                deltaX: Double = 0, deltaY: Double = 0, modifiers: ModifierCombo = []) {
        self.timestamp = timestamp
        self.fromMagicMouse = fromMagicMouse
        self.isContinuous = isContinuous
        self.phase = phase
        self.momentum = momentum
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.modifiers = modifiers
    }
}

/// How the event tap should modify a scroll event before passing it on.
public struct ScrollRewrite: Equatable, Sendable {
    public var phase: ScrollPhase
    public var momentum: MomentumPhase
    public var zeroX: Bool
    public var zeroY: Bool
    /// Move the vertical delta onto the horizontal axis (and vice versa).
    public var swapAxes: Bool
    /// Negate both deltas.
    public var invert: Bool
    /// Multipliers applied to horizontal (X) and vertical (Y) deltas (1.0 = unchanged).
    public var scaleX: Double
    public var scaleY: Double
    /// Convenience accessor for uniform scale (returns `scaleY`).
    public var scale: Double {
        get { scaleY }
        set { scaleX = newValue; scaleY = newValue }
    }
    /// Optional explicit point-delta overrides (used by low-speed micro-scroll smoothing).
    public var overrideDeltaX: Double?
    public var overrideDeltaY: Double?
    public var addModifiers: ModifierCombo
    public var removeModifiers: ModifierCombo

    public init(phase: ScrollPhase, momentum: MomentumPhase, zeroX: Bool = false, zeroY: Bool = false,
                swapAxes: Bool = false, invert: Bool = false, scale: Double = 1.0,
                scaleX: Double? = nil, scaleY: Double? = nil,
                overrideDeltaX: Double? = nil, overrideDeltaY: Double? = nil,
                addModifiers: ModifierCombo = [], removeModifiers: ModifierCombo = []) {
        self.phase = phase
        self.momentum = momentum
        self.zeroX = zeroX
        self.zeroY = zeroY
        self.swapAxes = swapAxes
        self.invert = invert
        self.scaleX = scaleX ?? scale
        self.scaleY = scaleY ?? scale
        self.overrideDeltaX = overrideDeltaX
        self.overrideDeltaY = overrideDeltaY
        self.addModifiers = addModifiers
        self.removeModifiers = removeModifiers
    }

    /// True when applying this rewrite would leave the event exactly as it arrived.
    public func isNoop(for e: ScrollEvent) -> Bool {
        phase == e.phase && momentum == e.momentum && !swapAxes && !invert
            && (abs(scaleX - 1.0) < 1e-6 || e.deltaX == 0)
            && (abs(scaleY - 1.0) < 1e-6 || e.deltaY == 0)
            && overrideDeltaX == nil && overrideDeltaY == nil
            && addModifiers.isEmpty && removeModifiers.isEmpty
            && (!zeroX || e.deltaX == 0) && (!zeroY || e.deltaY == 0)
    }
}

public enum ScrollDecision: Equatable, Sendable {
    case pass
    case drop
    case rewrite(ScrollRewrite)
}

public enum ScrollAxis: Equatable, Sendable { case horizontal, vertical }

// MARK: - State machine

/// Pure decision engine. Feed it button + scroll events in wall-clock order, get decisions back.
/// Not thread-safe by design: the event tap delivers everything on one run loop.
public final class ScrollBlocker {
    /// Base settings + per-app overrides.
    public var rules: RuleSet {
        didSet { recomputeConfig() }
    }
    /// Bundle ID of the frontmost app; selects which per-app rule applies.
    public private(set) var activeBundleID: String?
    /// The config actually in force right now (base merged with the active app's rule).
    public private(set) var config: BlockerConfig

    // Button state (Magic Mouse buttons only).
    private var buttonsDown = Set<Int>()
    private var blockUntil: TimeInterval = 0
    /// External gesture suppression (e.g. two-finger browser swipe): cleanly blocks Magic Mouse
    /// scrolling and its trailing momentum while multi-finger browser gestures are in flight.
    public var externalSuppressActive = false
    /// Edge palm/grip rejection: true while *only* edge-graze touches are on the surface.
    public var edgeSuppressActive = false
    private var externalSuppressUntil: TimeInterval = 0
    /// Pre-click scroll lock: prevents a *new* accidental scroll from starting while a finger
    /// presses down, without ever killing momentum from a scroll that just finished.
    private var preClickSuppressUntil: TimeInterval = 0
    private var lastMomentumKillReason: String = "none"

    // Gesture bookkeeping.
    private enum Visible { case mayBegin, began }
    /// What the apps have been allowed to see for the current gesture.
    private var visible: Visible?
    /// True between a gesture's start and its end, whether or not apps can see it.
    /// (`visible == nil` is not the same thing: a suppressed gesture is active but invisible.)
    private var gestureActive = false
    /// We swallowed this gesture's start; keep swallowing until it ends.
    private var suppressingGesture = false
    /// Momentum belongs to a suppressed gesture (or a click landed during it) — swallow to the end.
    private var suppressingMomentum = false
    /// Apps saw a momentum "began" and are entitled to a matching "ended".
    private var momentumVisible = false
    /// Set when a new finger lands on the surface during momentum to brake immediately.
    private var momentumStoppedByTouch = false
    /// Timestamp when the current momentum coast began (for smooth decay).
    private var momentumBeganAt: TimeInterval = 0

    public var isMomentumVisible: Bool { momentumVisible }

    /// Brakes active scroll momentum immediately when a new finger lands on the surface.
    public func stopMomentumOnTouch() {
        guard momentumVisible else { return }
        momentumStoppedByTouch = true
    }

    // Dead zone.
    private var deadZoneTravel: Double = 0
    private var deadZonePassed = true

    // Axis lock (smart: locks against slight diagonal drift, unlocks on deliberate mid-gesture turn).
    private var cumX: Double = 0
    private var cumY: Double = 0
    private var lockedAxis: ScrollAxis?
    private var turnCross: Double = 0

    // Low-speed micro-scroll smoothing (velocity-domain dt-normalized One-Euro Filter).
    private var smoothVelX: Double = 0
    private var smoothVelY: Double = 0
    private var smoothLastAt: TimeInterval = 0
    private var smoothInitialized = false

    // Lift-off rebound guard: suppresses tiny 1–3 pt opposite-sign ticks right before finger lift.
    private var mainDirY: Int = 0
    private var mainTravelY: Double = 0
    private var reboundAccumY: Double = 0
    private var mainDirX: Int = 0
    private var mainTravelX: Double = 0
    private var reboundAccumX: Double = 0

    // Precomputed wrist-tilt trig (updated only when config changes, never per-event).
    private var hasTilt = false
    private var tiltCos: Double = 1.0
    private var tiltSin: Double = 0.0

    public init(rules: RuleSet = RuleSet()) {
        self.rules = rules
        self.config = rules.base
        updateTiltCache()
    }

    public convenience init(config: BlockerConfig) {
        self.init(rules: RuleSet(base: config))
    }

    /// Convenience for callers that only tweak the base config.
    public var baseConfig: BlockerConfig {
        get { rules.base }
        set { rules.base = newValue }
    }

    public func setActiveApp(bundleID: String?) {
        guard bundleID != activeBundleID else { return }
        activeBundleID = bundleID
        recomputeConfig()
    }

    private func recomputeConfig() {
        config = rules.config(forBundleID: activeBundleID)
        updateTiltCache()
    }

    private func updateTiltCache() {
        hasTilt = abs(config.scrollTiltRadians) > 0.005
        if hasTilt {
            tiltCos = cos(config.scrollTiltRadians)
            tiltSin = sin(config.scrollTiltRadians)
        } else {
            tiltCos = 1.0
            tiltSin = 0.0
        }
    }

    // MARK: Inputs

    /// Report a Magic Mouse button transition. Non-Magic-Mouse buttons must not be reported.
    public func magicMouseButton(_ button: Int, isDown: Bool, at t: TimeInterval) {
        if isDown {
            buttonsDown.insert(button)
        } else {
            buttonsDown.remove(button)
            if buttonsDown.isEmpty {
                blockUntil = t + config.releaseGrace
            }
        }
    }

    /// A tap-and-drag was cancelled because the finger started scroll-swiping: drop every trace
    /// of blocking RIGHT NOW — no release grace, and the scroll gesture already in flight gets
    /// unsuppressed so the user's swipe scrolls from its very next event.
    public func liftBlockingImmediately() {
        buttonsDown.removeAll()
        blockUntil = 0
        suppressingGesture = false
        suppressingMomentum = false
        momentumStoppedByTouch = false
    }

    /// Safety valve: the system reports no buttons pressed but we think some are (missed mouse-up).
    public func forceReleaseAllButtons(at t: TimeInterval) {
        if !buttonsDown.isEmpty {
            buttonsDown.removeAll()
            blockUntil = t + config.releaseGrace
        }
    }

    public var anyButtonDown: Bool { !buttonsDown.isEmpty }

    /// Live diagnostics for the status file — when scrolling "mysteriously" dies, this names
    /// the component holding it: stuck buttons, an unexpired grace, or gesture suppression.
    public func debugSnapshot(at t: TimeInterval) -> String {
        "buttons=\(buttonsDown.count) graceRemainingMs=\(Int(max(0, blockUntil - t) * 1000)) " +
        "suppressingGesture=\(suppressingGesture) suppressingMomentum=\(suppressingMomentum) " +
        "blocking=\(isBlocking(at: t)) lastMomentumKill=\(lastMomentumKillReason)"
    }

    /// Hold scrolling still until `t` (e.g. right after a two-finger browser swipe fires, so the
    /// flick's trailing momentum never scrolls the newly switched tab).
    public func suppressExternally(until t: TimeInterval) {
        externalSuppressUntil = max(externalSuppressUntil, t)
    }

    /// Hold *new* scroll gestures still until `t` when fingertip pressure surges before a click.
    /// Does not abort an already-active scroll or kill its momentum (a real click's `mouseDown`
    /// handles stopping momentum 25ms later if the user actually clicks).
    public func suppressPreClick(until t: TimeInterval) {
        preClickSuppressUntil = max(preClickSuppressUntil, t)
    }

    public func isBlocking(at t: TimeInterval) -> Bool {
        if externalSuppressActive || t < externalSuppressUntil { return true }
        guard config.blockScrollWhileClicked else { return false }
        return !buttonsDown.isEmpty || t < blockUntil
    }

    // MARK: Scroll decisions

    public func handleScroll(_ e: ScrollEvent) -> ScrollDecision {
        guard e.fromMagicMouse else { return .pass }
        let decision = magicMouseDecision(e)
        return config.reverseMagicMouseScroll ? Self.reversed(decision, for: e) : decision
    }

    private func magicMouseDecision(_ e: ScrollEvent) -> ScrollDecision {
        if config.disableScrollEntirely { return .drop }
        if e.momentum != .none {
            return handleMomentum(e)
        }
        return handleGesture(e)
    }

    /// The same decision with the direction flipped. What was going to be dropped stays
    /// dropped, and a rewrite that already inverts (a held invert key) ends up normal.
    private static func reversed(_ decision: ScrollDecision, for e: ScrollEvent) -> ScrollDecision {
        switch decision {
        case .pass:
            return .rewrite(ScrollRewrite(phase: e.phase, momentum: e.momentum, invert: true))
        case .rewrite(var r):
            r.invert.toggle()
            return .rewrite(r)
        case .drop:
            return decision
        }
    }

    private func handleGesture(_ e: ScrollEvent) -> ScrollDecision {
        let blocking = isBlocking(at: e.timestamp)
        // Edge-only grip suppression and pre-click pressure lock only block a NEW gesture from
        // starting; they must never abort an already-visible scroll whose finger just lifted
        // (transferring hand weight to a resting finger) or kill its trailing momentum.
        let softBlocksNew = (edgeSuppressActive || e.timestamp < preClickSuppressUntil) && visible == nil

        switch e.phase {
        case .mayBegin:
            beginNewGesture()
            // Only hard blocking (button down / release grace / browser vertical swipe) drops `.mayBegin`.
            // Soft guards (edge grip / pre-click) wait for `.began` so a horizontal Back/Forward
            // swipe that starts near the mouse edge never loses its `.mayBegin` handshake.
            if blocking {
                suppressingGesture = true
                return .drop
            }
            visible = .mayBegin
            return .pass

        case .began:
            // `began` unambiguously starts a gesture. Unless we passed a `mayBegin` for this very
            // gesture, reset — this also recovers if a previous gesture's `ended` got lost.
            if visible != .mayBegin { beginNewGesture() }
            if blocking || softBlocksNew {
                return suppressVisibleGesture(e)
            }
            return passGesture(e)

        case .changed:
            if suppressingGesture {
                if blocking { return .drop }
                // Blocking ended mid-gesture (button released, grace expired). The rest of the
                // gesture is the user's deliberate scrolling — swallowing it whole meant "tap,
                // then scroll" stayed dead for the entire swipe. Resume: apps join mid-gesture,
                // with the dead zone waived since the finger has already travelled.
                suppressingGesture = false
                gestureActive = false
                return passGesture(e)
            }
            if blocking {
                return suppressVisibleGesture(e)
            }
            return passGesture(e)

        case .ended, .cancelled:
            gestureActive = false
            if suppressingGesture {
                suppressingGesture = false
                suppressingMomentum = true // any momentum tail belongs to the swallowed gesture
                lastMomentumKillReason = "suppressedGesture"
                return .drop
            }
            if !deadZonePassed {
                // The whole gesture stayed inside the dead zone; apps never saw it start.
                deadZonePassed = true
                suppressingMomentum = true
                lastMomentumKillReason = "deadZone"
                visible = nil
                return .drop
            }
            visible = nil
            return .pass

        case .none:
            // Phase-less scroll (discrete wheel ticks or synthetic). Nothing to keep consistent.
            if blocking { return .drop }
            return finish(e, phase: e.phase)
        }
    }

    /// Common path for `began`/`changed` when nothing is blocking: dead zone, then transforms.
    private func passGesture(_ e: ScrollEvent) -> ScrollDecision {
        if !gestureActive {
            // Joining a gesture that started before we were watching (no `began` seen).
            // We can't know how far it has already travelled, so the dead zone doesn't apply.
            beginNewGesture()
            deadZonePassed = true
        }

        if !deadZonePassed {
            let step = abs(e.deltaX) + abs(e.deltaY)
            deadZoneTravel += step
            // Horizontal swipes (e.g. browser Back/Forward) bypass the vertical nudge dead zone
            // so `.began` immediately follows `.mayBegin` without breaking browser swipe trackers.
            let isHorizontalSwipe = abs(e.deltaX) > abs(e.deltaY) && abs(e.deltaX) >= 1.0
            // Velocity-aware dead zone: a deliberate fast flick (>= 65% of deadZone and >= 5 pt
            // in a single frame) starts immediately on frame 0 instead of eating the first frame,
            // while slow resting-finger micro-nudges (1–3 pt) still accumulate the full dead zone.
            let fastFlick = step >= max(config.deadZone * 0.65, 5.0)
            if deadZoneTravel < config.deadZone && !fastFlick && !isHorizontalSwipe { return .drop }
            deadZonePassed = true
            // Apps never saw the real `began`; relabel this event so the gesture is well-formed.
            visible = .began
            return finish(e, phase: .began)
        }

        visible = .began
        return finish(e, phase: e.phase)
    }

    private func handleMomentum(_ e: ScrollEvent) -> ScrollDecision {
        if !config.momentumEnabled || config.momentumDecay <= 0.01 { return .drop }

        if suppressingMomentum {
            if e.momentum == .ended { suppressingMomentum = false }
            return .drop
        }

        if momentumStoppedByTouch {
            momentumStoppedByTouch = false
            lastMomentumKillReason = "stopOnTouch"
            if e.momentum != .ended { suppressingMomentum = true }
            if momentumVisible {
                momentumVisible = false
                return .rewrite(ScrollRewrite(phase: .none, momentum: .ended, zeroX: true, zeroY: true))
            }
            return .drop
        }

        if isBlocking(at: e.timestamp) {
            // A click landed while the page was coasting: stop the coast.
            lastMomentumKillReason = externalSuppressActive ? "browserSwipe" : (e.timestamp < externalSuppressUntil ? "externalTimer" : "buttonOrGrace")
            if e.momentum == .began {
                suppressingMomentum = true
                return .drop
            }
            if e.momentum != .ended { suppressingMomentum = true }
            if momentumVisible {
                // Apps saw a "began" — hand them a clean "ended" with zero deltas.
                momentumVisible = false
                return .rewrite(ScrollRewrite(phase: .none, momentum: .ended, zeroX: true, zeroY: true))
            }
            return .drop
        }

        if e.momentum == .began {
            momentumVisible = true
            momentumBeganAt = e.timestamp
        }
        if e.momentum == .ended {
            momentumVisible = false
            return finish(e, phase: e.phase, extraScale: 1.0)
        }

        var decayScale = 1.0
        if config.momentumDecay < 0.99 {
            let elapsed = max(0, e.timestamp - momentumBeganAt)
            let lambda = (1.0 - min(max(config.momentumDecay, 0), 1)) * 8.0
            decayScale = exp(-lambda * elapsed)
            if decayScale < 0.06 {
                suppressingMomentum = true
                if momentumVisible {
                    momentumVisible = false
                    return .rewrite(ScrollRewrite(phase: .none, momentum: .ended, zeroX: true, zeroY: true))
                }
                return .drop
            }
        }
        return finish(e, phase: e.phase, extraScale: decayScale)
    }

    // MARK: Helpers

    private func beginNewGesture() {
        gestureActive = true
        visible = nil
        suppressingGesture = false
        suppressingMomentum = false // a new gesture can only start after the previous momentum is over
        momentumVisible = false
        momentumStoppedByTouch = false
        deadZoneTravel = 0
        deadZonePassed = config.deadZone <= 0
        cumX = 0
        cumY = 0
        lockedAxis = nil
        turnCross = 0
        smoothVelX = 0
        smoothVelY = 0
        smoothLastAt = 0
        smoothInitialized = false
        mainDirY = 0
        mainTravelY = 0
        reboundAccumY = 0
        mainDirX = 0
        mainTravelX = 0
        reboundAccumX = 0
    }

    /// A click arrived mid-gesture. If apps have seen the gesture, hand them a clean ending
    /// (zero deltas) instead of leaving them hanging; then swallow the rest.
    private func suppressVisibleGesture(_ e: ScrollEvent) -> ScrollDecision {
        suppressingGesture = true
        switch visible {
        case .mayBegin:
            visible = nil
            return .rewrite(ScrollRewrite(phase: .cancelled, momentum: .none, zeroX: true, zeroY: true))
        case .began:
            visible = nil
            return .rewrite(ScrollRewrite(phase: .ended, momentum: .none, zeroX: true, zeroY: true))
        case nil:
            return .drop
        }
    }

    /// Apply the transforms that act on a passing event: modifier action, axis lock, horizontal block,
    /// and scroll speed/acceleration curve.
    private func finish(_ e: ScrollEvent, phase: ScrollPhase, extraScale: Double = 1.0) -> ScrollDecision {
        var r = ScrollRewrite(phase: phase, momentum: e.momentum)

        switch config.action(for: e.modifiers) {
        case .normal:
            break
        case .block:
            return .drop
        case .horizontal:
            r.swapAxes = true
            r.removeModifiers = e.modifiers
        case .invert:
            r.invert = true
            r.removeModifiers = e.modifiers
        case .zoomCommand:
            r.removeModifiers = e.modifiers.subtracting(.command)
            r.addModifiers = .command
        case .zoomControl:
            r.removeModifiers = e.modifiers.subtracting(.control)
            r.addModifiers = .control
        }

        // Learned wrist tilt compensation (applies to both active scroll and momentum so the
        // coasting tail never drifts sideways when axis lock is off).
        var dx = e.deltaX
        var dy = e.deltaY
        if hasTilt, (dx != 0 || dy != 0) {
            let rotX = dx * tiltCos + dy * tiltSin
            let rotY = -dx * tiltSin + dy * tiltCos
            dx = rotX
            dy = rotY
            r.overrideDeltaX = dx
            r.overrideDeltaY = dy
        }

        // Scroll speed & acceleration curve (Magic Mouse).
        var scale = config.scrollSpeed * extraScale
        if e.momentum == .none, abs(config.scrollAcceleration - 1.0) > 1e-6 {
            let mag = (dx * dx + dy * dy).squareRoot()
            if mag > 0 {
                let accel = pow(max(mag, 0.5) / 10.0, config.scrollAcceleration - 1.0)
                scale *= min(max(accel, 0.25), 4.0)
            }
        }
        r.scaleY = scale
        r.scaleX = scale * config.horizontalScrollSpeed

        // Lift-off rebound guard (both Y and X): Magic Mouse fingertip roll-off often emits a
        // tiny 1–3 pt opposite-sign delta right before `.ended`. Suppress it without delaying real reversals.
        if e.momentum == .none, (e.phase == .began || e.phase == .changed) {
            if dy != 0 {
                let sign = dy > 0 ? 1 : -1
                if mainDirY == 0 {
                    mainTravelY += abs(dy)
                    if mainTravelY >= 15.0 { mainDirY = sign }
                } else if sign == mainDirY {
                    mainTravelY += abs(dy)
                    reboundAccumY = 0
                } else if abs(dy) <= 3.0 && (reboundAccumY + abs(dy)) <= 5.0 {
                    reboundAccumY += abs(dy)
                    r.zeroY = true
                    dy = 0
                } else {
                    mainDirY = sign
                    mainTravelY = abs(dy)
                    reboundAccumY = 0
                }
            }
            if dx != 0 {
                let sign = dx > 0 ? 1 : -1
                if mainDirX == 0 {
                    mainTravelX += abs(dx)
                    if mainTravelX >= 15.0 { mainDirX = sign }
                } else if sign == mainDirX {
                    mainTravelX += abs(dx)
                    reboundAccumX = 0
                } else if abs(dx) <= 3.0 && (reboundAccumX + abs(dx)) <= 5.0 {
                    reboundAccumX += abs(dx)
                    r.zeroX = true
                    dx = 0
                } else {
                    mainDirX = sign
                    mainTravelX = abs(dx)
                    reboundAccumX = 0
                }
            }
        }

        // Velocity-domain dt-normalized One-Euro Filter:
        // Smooths velocity (delta / dt) rather than raw delta, eliminating uneven Bluetooth
        // frame-interval jitter (7–16 ms) while raising cutoff dynamically with speed so fast
        // flicks (>= 1600 pt/s) pass through with zero phase lag.
        if config.scrollSmoothing > 0.01, e.momentum == .none,
           (e.phase == .began || e.phase == .changed) {
            if !smoothInitialized {
                let initDt = 0.011
                smoothVelX = dx / initDt
                smoothVelY = dy / initDt
                smoothLastAt = e.timestamp
                smoothInitialized = true
            } else {
                let dt = min(max(e.timestamp - smoothLastAt, 0.004), 0.05)
                smoothLastAt = e.timestamp
                let velX = dx / dt
                let velY = dy / dt
                let speed = (velX * velX + velY * velY).squareRoot()
                if speed < 1600.0 {
                    let strength = min(max(config.scrollSmoothing, 0.0), 1.0)
                    let minCutoff = 16.0 - strength * 12.5 // 3.5 Hz at 100%, 11.6 Hz at 35%
                    let beta = 0.008
                    let fc = minCutoff + beta * speed
                    let tau = 1.0 / (2.0 * .pi * fc)
                    let alpha = 1.0 / (1.0 + tau / dt)
                    smoothVelX = alpha * velX + (1.0 - alpha) * smoothVelX
                    smoothVelY = alpha * velY + (1.0 - alpha) * smoothVelY
                    r.overrideDeltaX = smoothVelX * dt
                    r.overrideDeltaY = smoothVelY * dt
                } else {
                    smoothVelX = velX
                    smoothVelY = velY
                }
            }
        }

        // Smart axis lock: locks against slight diagonal drift, but allows a deliberate
        // mid-gesture turn onto the perpendicular axis during active finger scrolling.
        if config.axisLock {
            if lockedAxis == nil {
                cumX += abs(dx)
                cumY += abs(dy)
                let dominant = max(cumX, cumY)
                let other = min(cumX, cumY)
                if dominant >= config.axisLockThreshold && dominant >= other * config.axisLockRatio {
                    lockedAxis = cumY >= cumX ? .vertical : .horizontal
                    turnCross = 0
                }
            } else if e.momentum == .none {
                let turnThreshold = max(config.axisLockThreshold * 1.5, 18.0)
                switch lockedAxis {
                case .vertical:
                    if abs(dx) >= abs(dy) * 1.6 && abs(dx) > 0 {
                        turnCross += abs(dx)
                        if turnCross >= turnThreshold {
                            lockedAxis = .horizontal
                            turnCross = 0
                        }
                    } else {
                        turnCross = 0
                    }
                case .horizontal:
                    if abs(dy) >= abs(dx) * 1.6 && abs(dy) > 0 {
                        turnCross += abs(dy)
                        if turnCross >= turnThreshold {
                            lockedAxis = .vertical
                            turnCross = 0
                        }
                    } else {
                        turnCross = 0
                    }
                case nil:
                    break
                }
            }
            switch lockedAxis {
            case .vertical:   r.zeroX = true
            case .horizontal: r.zeroY = true
            case nil:         break
            }
        }

        if config.blockHorizontalScroll {
            // After a swap the "horizontal" content lives on the axis the swap moved it to.
            if r.swapAxes { r.zeroY = true } else { r.zeroX = true }
        }

        return r.isNoop(for: e) ? .pass : .rewrite(r)
    }
}
