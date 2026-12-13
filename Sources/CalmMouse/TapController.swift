import AppKit
import CoreGraphics
import os
import CalmMouseCore

/// Owns tap-to-click: listens to Magic Mouse contact frames, runs the TapRecognizer, and posts
/// synthetic left clicks. All state is touched on the main queue only.
final class TapController {
    /// Synthetic events carry this in `.eventSourceUserData` so our own EventTap can tell them
    /// from physical input.
    static let syntheticTag: Int64 = 0x476D_5461 // "GmTa"
    /// Tag for the button-up that ends a swipe-cancelled drag: the EventTap must lift scroll
    /// blocking instantly for it (the user is mid-swipe and expects the page to move NOW).
    static let syntheticCancelTag: Int64 = 0x476D_5463 // "GmTc"
    /// Tag for tap clicks (instant down+up). These must NOT feed the scroll blocker: arming a
    /// release-grace window after every tap made "tap, then scroll" dead for 200 ms — and the
    /// whole-gesture swallow stretched that into the entire next swipe.
    static let syntheticClickTag: Int64 = 0x476D_546B // "GmTk"
    /// Tag for synthetic horizontal scroll events (resting finger + horizontal swipe).
    static let syntheticScrollTag: Int64 = 0x476D_5473 // "GmTs"

    private let recognizer: TapRecognizer
    let gestures: GestureRecognizer
    let preClick = PreClickDetector()
    let restingHorizontalScroll = RestingFingerHorizontalScroll()
    let edgeRejection = EdgeRejectionFilter()
    private let log = Logger(subsystem: "com.mose.app", category: "tap-to-click")

    private var devices: [Multitouch.DeviceRef] = []
    /// Owns the device refs in `devices`; releasing it invalidates them (see magicMouseDevices).
    private var deviceListOwner: CFMutableArray?
    private var deviceIDs: Set<UInt64> = []
    private var rescanTimer: Timer?

    // Observability: exposed in the status file so a dead pipeline is diagnosable from outside.
    private(set) var framesReceived = 0
    private(set) var touchesSeen = 0
    /// Number of fingers currently touching the Magic Mouse surface.
    private(set) var activeTouchCount = 0
    /// Most recent unfiltered touches (for grip learning on physical clicks).
    private(set) var lastRawTouches: [TouchSample] = []

    // Double-click bookkeeping: macOS doesn't aggregate synthetic clicks for us.
    private var lastTapAt: TimeInterval = -.infinity
    private var lastTapLocation = CGPoint.zero
    private var clickState: Int64 = 1

    /// While a tap-and-drag holds the synthetic button down, this carries the click state the
    /// matching up must repeat. nil = no press in flight.
    private var dragClickState: Int64?

    // Deferred press: an armed drag posts NO event until intent is clear. Cursor motion = drag
    // (press now). Surface swipe = scroll (disarm, zero side effects). Quiet timeout = the
    // finger just came back to rest (disarm). Lift while still armed = quick second tap (click).
    private var armCursorPosition: CGPoint?
    private var armedAt: TimeInterval = 0
    /// Cursor travel that turns an armed drag into a real press.
    private let pressOnCursorTravel: CGFloat = 3
    /// How long an armed drag waits for intent before it's declared a resting finger.
    private let armWindow: TimeInterval = 0.6
    /// Cursor samples for the "is the mouse moving" signal fed to the recognizer.
    private var lastCursorPosition: CGPoint?
    /// Cached macOS Natural Scrolling preference (refreshed every 5s instead of 90x/sec).
    private var cachedNaturalScroll: Bool = true
    private var lastNaturalScrollCheck: TimeInterval = -.infinity
    /// Smoothing & momentum coast state for synthetic resting-finger horizontal scroll.
    private var synthSmoothX: Double = 0
    private var synthSmoothInit = false
    private var synthLastAt: TimeInterval = 0
    private var synthVelocityX: Double = 0
    private var synthCoastTimer: Timer?
    private var synthCoastVelocity: Double = 0
    private var synthCoastLastAt: TimeInterval = 0
    private var synthCoastBegan = false
    private var synthCoastBaseTouchCount = 0
    private var synthGestureOpen = false
    private var synthSubpixelRemX: Double = 0
    /// Tracks whether the previous Multitouch C callback was empty so idle frames skip main-queue hops.
    fileprivate var lastCallbackWasEmpty = true

    private(set) var tapsPosted = 0
    private(set) var rightTapsPosted = 0
    private(set) var middleTapsPosted = 0
    private(set) var dragsPosted = 0
    private(set) var restingHorizFrames = 0
    private(set) var preClickScrollLocks = 0
    private(set) var edgeOnlySuppressedFrames = 0
    private(set) var browserGesturesFired = 0

    func resetMetrics() {
        middleTapsPosted = 0
        restingHorizFrames = 0
        preClickScrollLocks = 0
        edgeOnlySuppressedFrames = 0
        browserGesturesFired = 0
    }

    /// Fired with the press's click state on drag-down and nil on release, so the EventTap can
    /// rewrite hardware motion into dragged events for exactly the pressed interval.
    var onDragPressChanged: ((Int64?) -> Void)?
    /// Fired whenever two-finger vertical swipe suppression state changes.
    var onTwoFingerSwipeSuppressChanged: ((Bool) -> Void)?
    /// Fired right after a browser gesture triggers, so trailing scroll momentum is suppressed.
    var onBrowserGestureFired: (() -> Void)?
    /// Fired when a fingertip contact-size surge signals an imminent physical press.
    var onPreClickDetected: (() -> Void)?
    /// Fired when one finger rests on the surface while another finger swipes horizontally.
    var onRestingHorizontalScroll: ((RestingHorizontalScrollOutput) -> Void)?
    /// Fired when edge-only grip suppression state changes.
    var onEdgeOnlyTouchChanged: ((Bool) -> Void)?
    /// Fired on every raw Multitouch frame so GripProfileStore can learn the user's grip.
    var onRawTouchFrame: (([TouchSample], TimeInterval) -> Void)?
    /// Fired whenever the raw touch count changes (used to keep EventTap's 3-finger click flag atomic).
    var onActiveTouchCountChanged: ((Int) -> Void)?
    private var lastTwoFingerSwipeSuppress = false
    private var lastEdgeOnly = false
    var isListening: Bool { !devices.isEmpty }
    static var isSupported: Bool { Multitouch.isAvailable }

    /// Tap to click (or three-finger middle-click, browser gestures, pre-click lock, resting-finger horizontal scroll, edge rejection, grip learning, or live touch visualization) listens to the Magic Mouse.
    static func shouldRun(enabled: Bool, tapToClick: Bool, threeFingerMiddleClick: Bool = false,
                          browserGestures: Bool = false, preClickScrollLock: Bool = false,
                          restingFingerHorizontalScroll: Bool = false, edgeRejection: Bool = false,
                          gripLearning: Bool = false,
                          liveVisualization: Bool = false, mouseType: MouseTypeSetting) -> Bool {
        if liveVisualization && mouseType != .wheelMouse { return true }
        return enabled && (tapToClick || threeFingerMiddleClick || browserGestures || preClickScrollLock || restingFingerHorizontalScroll || edgeRejection || gripLearning) && mouseType != .wheelMouse
    }

    fileprivate static var shared: TapController?

    init(recognizer: TapRecognizer, gestures: GestureRecognizer = GestureRecognizer()) {
        self.recognizer = recognizer
        self.gestures = gestures
        self.gestures.onDoubleTapRejected = { reason in
            Diagnostics.record(.gesture, "2-finger tap ignored: \(reason)")
        }
        TapController.shared = self
    }

    // MARK: Lifecycle

    func start() {
        guard Multitouch.isAvailable else { return }
        if !devices.isEmpty && rescanTimer != nil { return }
        attachDevices()
        // The Magic Mouse drops off Bluetooth and comes back all the time; poll the device list
        // and re-attach when its membership changes. Cheap (a registry snapshot every few seconds).
        rescanTimer?.invalidate()
        rescanTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.rescanIfChanged()
        }
    }

    func stop() {
        rescanTimer?.invalidate()
        rescanTimer = nil
        detachDevices()
        endDragIfActive()
        recognizer.reset()
        gestures.reset()
        restingHorizontalScroll.reset()
        stopSyntheticCoast(sendEnd: true)
        edgeRejection.reset()
        preClick.reset()
        if lastEdgeOnly {
            lastEdgeOnly = false
            onEdgeOnlyTouchChanged?(false)
        }
    }

    /// Re-attaches Magic Mouse Multitouch devices immediately (e.g. after Mac wake or unlock)
    /// and resets all in-flight gesture state so nothing stays wedged across sleep.
    func reattachAfterWake() {
        guard Multitouch.isAvailable else { return }
        attachDevices()
        endDragIfActive()
        recognizer.reset()
        gestures.reset()
        restingHorizontalScroll.reset()
        stopSyntheticCoast(sendEnd: true)
        edgeRejection.reset()
        preClick.reset()
        synthGestureOpen = false
        if lastEdgeOnly {
            lastEdgeOnly = false
            onEdgeOnlyTouchChanged?(false)
        }
    }

    private func attachDevices() {
        detachDevices()
        let found = Multitouch.magicMouseDevices()
        deviceListOwner = found.owner
        devices = found.devices
        deviceIDs = Set(devices.map { Multitouch.deviceID($0) })
        for device in devices {
            Multitouch.listen(device, frameCallback)
        }
        if !devices.isEmpty {
            log.info("listening for touches on \(self.devices.count) Magic Mouse device(s)")
            Diagnostics.record(.device, "multitouch attached (\(self.devices.count) Magic Mouse)")
        }
    }

    private func detachDevices() {
        for device in devices {
            Multitouch.unlisten(device, frameCallback)
        }
        devices.removeAll()
        deviceIDs.removeAll()
        deviceListOwner = nil
    }

    private func rescanIfChanged() {
        let current = Set(Multitouch.magicMouseDevices().devices.map { Multitouch.deviceID($0) })
        if current != deviceIDs {
            log.info("Magic Mouse device set changed — re-attaching")
            attachDevices()
            endDragIfActive()
            recognizer.reset()
            gestures.reset()
            restingHorizontalScroll.reset()
            stopSyntheticCoast(sendEnd: true)
            edgeRejection.reset()
            preClick.reset()
            if lastEdgeOnly {
                lastEdgeOnly = false
                onEdgeOnlyTouchChanged?(false)
            }
        }
    }

    // MARK: Context from the event tap (main thread)

    func physicalButton(isDown: Bool, at t: TimeInterval) {
        if isDown { stopSyntheticCoast(sendEnd: true) }
        gestures.physicalButton(isDown: isDown, at: t)
        restingHorizontalScroll.physicalButton(isDown: isDown)
        handle(recognizer.physicalButton(isDown: isDown, at: t))
    }

    func scrollActivity(deltaMagnitude: Double, at t: TimeInterval) {
        gestures.noteScroll(deltaMagnitude: deltaMagnitude, at: t)
        handle(recognizer.noteScroll(deltaMagnitude: deltaMagnitude, at: t))
    }

    func noteNativeHorizontalScroll(at t: TimeInterval) {
        restingHorizontalScroll.noteNativeHorizontalScroll(at: t)
    }

    // MARK: Frames (arrive on the MT framework's thread)

    fileprivate func handleFrame(_ touches: [TouchSample], at t: TimeInterval) {
        DispatchQueue.main.async { [self] in
            framesReceived += 1
            touchesSeen += touches.count
            lastRawTouches = touches
            // Stop synthetic horizontal momentum coast immediately if a new finger lands.
            if synthCoastTimer != nil {
                if touches.count < synthCoastBaseTouchCount {
                    synthCoastBaseTouchCount = touches.count
                } else if touches.count > synthCoastBaseTouchCount {
                    stopSyntheticCoast(sendEnd: true)
                }
            }
            LiveTouchMonitor.shared.update(touches: touches, at: t)
            onRawTouchFrame?(touches, t)

            let edge = edgeRejection.filter(touches)
            if edge.edgeOnly { edgeOnlySuppressedFrames += 1 }
            if edge.edgeOnly != lastEdgeOnly {
                lastEdgeOnly = edge.edgeOnly
                onEdgeOnlyTouchChanged?(edge.edgeOnly)
            }
            let activeTouches = edge.touches
            // Raw touch count keeps three-finger physical middle-click working even if the
            // outer finger lands near the thin side edge.
            if touches.count != activeTouchCount {
                activeTouchCount = touches.count
                onActiveTouchCountChanged?(activeTouchCount)
            }

            if preClick.detect(activeTouches) {
                preClickScrollLocks += 1
                onPreClickDetected?()
            }
            // Feed raw touches so multi-finger gestures (resting-finger horizontal scroll and
            // two-finger browser tab swipes) never lose a finger that starts near the side edge.
            if let hScroll = restingHorizontalScroll.handleFrame(touches, at: t) {
                onRestingHorizontalScroll?(hScroll)
            }

            let wantsDoubleTapCursor = gestures.config.enabled && gestures.config.twoFingerDoubleTap != .none && touches.count == 2
            let needsCursor = recognizer.config.enabled || recognizer.dragActive || wantsDoubleTapCursor
            let cursor: CGPoint? = needsCursor ? CGEvent(source: nil)?.location : nil
            let cursorMoving: Bool
            let cursorMovingHard: Bool
            if let cursor, let last = lastCursorPosition {
                let dx = cursor.x - last.x
                let dy = cursor.y - last.y
                let distSq = dx * dx + dy * dy
                cursorMoving = distSq > 2.25
                // Two-finger tapping on the lightweight Magic Mouse easily nudges the shell by
                // 2–4 pt; only veto double-tap on genuine mouse travel (> 6 pt/frame).
                cursorMovingHard = distSq > 36.0
            } else {
                cursorMoving = false
                cursorMovingHard = false
            }
            lastCursorPosition = cursor

            if recognizer.config.enabled || recognizer.dragActive || recognizer.config.threeFingerMiddleClick {
                // Use raw touches whenever 3+ fingers are present or single-finger tap-to-click
                // is off, so three-finger tap never loses an outer finger to edge rejection.
                let tapInput = (!recognizer.config.enabled || touches.count >= 3) ? touches : activeTouches
                handle(recognizer.handleFrame(tapInput, at: t, cursorMoving: cursorMoving))
            }
            for action in gestures.handleFrame(rawTouches: touches, activeTouches: activeTouches, at: t, cursorMoving: cursorMovingHard) {
                performBrowserGesture(action)
            }
            let suppressing = gestures.isTwoFingerVerticalSwiping
            if suppressing != lastTwoFingerSwipeSuppress {
                lastTwoFingerSwipeSuppress = suppressing
                onTwoFingerSwipeSuppressChanged?(suppressing)
            }
            if recognizer.dragActive {
                driveArmedDrag(cursor: cursor, at: t)
            }
        }
    }

    /// Armed-but-unpressed SINGLE-finger drags live or die here, once per frame. Pair arms run
    /// on the recognizer's own long-press clock and must not be pressed or disarmed from here.
    private func driveArmedDrag(cursor: CGPoint?, at t: TimeInterval) {
        guard recognizer.dragActive, dragClickState == nil, !recognizer.dragArmIsPair else { return }
        if let cursor, let armedFrom = armCursorPosition,
           hypot(cursor.x - armedFrom.x, cursor.y - armedFrom.y) > pressOnCursorTravel {
            postDragDown()          // the mouse is moving: this IS a drag — press.
        } else if t - armedAt > armWindow {
            recognizer.disarmDrag() // nothing happened: the finger just came back to rest.
            armCursorPosition = nil
            log.debug("armed drag timed out — disarmed")
        }
    }

    private func handle(_ events: [TapEvent]) {
        for event in events {
            switch event {
            case .tap:
                postClick()
            case .rightTap:
                postRightClick()
            case .middleTap:
                postMiddleClick()
            case .dragBegan:
                // Arm only. The press is posted by driveArmedDrag when the cursor moves.
                armCursorPosition = CGEvent(source: nil)?.location
                armedAt = MachTime.now()
            case .dragEnded:
                if dragClickState != nil {
                    postDragUp()
                } else if recognizer.config.tapRightClick && recognizer.config.rightClickMode == .doubleTap {
                    // Lifted while still armed: a quick second tap. In double-tap mode that IS
                    // the right-click gesture — the arm's own gates (drag window = double-click
                    // interval, landing near the tap) already matched it.
                    postRightClick()
                } else {
                    // Lifted while still armed: a quick second tap. postClick escalates the
                    // click state itself, so tap-tap lands as a genuine double-click.
                    postClick()
                }
                armCursorPosition = nil
            case .dragSwipeCancelled:
                // If unpressed, the press never happened — the swipe just scrolls, and no app
                // ever saw a button. That's the whole point of deferring.
                if dragClickState != nil { postDragUp(swipeCancelled: true) }
                armCursorPosition = nil
            case .dragCancelled:
                if dragClickState != nil { postDragUp() }
                armCursorPosition = nil
            case .dragPressed:
                // Two-finger long press completed: press right here, no motion required.
                postDragDown()
            }
        }
    }

    /// Escalates the click state (1, 2, 3) for consecutive presses in the same spot, so taps
    /// and tap-drags produce real double-/triple-clicks. Same rules macOS uses: time + radius.
    private func escalatedClickState(at location: CGPoint) -> Int64 {
        let now = ProcessInfo.processInfo.systemUptime
        let dx = location.x - lastTapLocation.x
        let dy = location.y - lastTapLocation.y
        if now - lastTapAt <= NSEvent.doubleClickInterval && (dx * dx + dy * dy).squareRoot() <= 5 {
            clickState = min(clickState + 1, 3)
        } else {
            clickState = 1
        }
        lastTapAt = now
        lastTapLocation = location
        return clickState
    }

    private func mouseEvent(_ type: CGEventType, at location: CGPoint, clickState: Int64,
                            button: CGMouseButton = .left) -> CGEvent? {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = Self.syntheticTag
        // By default macOS suppresses local hardware events for 250 ms after a synthetic post —
        // that reads as stutter right when a drag starts. We're augmenting the mouse, not
        // fighting it: never suppress.
        source?.localEventsSuppressionInterval = 0
        let event = CGEvent(mouseEventSource: source, mouseType: type,
                            mouseCursorPosition: location, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: clickState)
        return event
    }

    private func postClick() {
        guard dragClickState == nil else { return } // never click while holding a drag
        guard let location = CGEvent(source: nil)?.location else { return }
        let state = escalatedClickState(at: location)
        guard
            let down = mouseEvent(.leftMouseDown, at: location, clickState: state),
            let up = mouseEvent(.leftMouseUp, at: location, clickState: state)
        else { return }
        // Tap clicks are invisible to the scroll blocker (see syntheticClickTag).
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        tapsPosted += 1
        log.debug("tap → click (state \(state)) at \(location.x, format: .fixed(precision: 0)),\(location.y, format: .fixed(precision: 0))")
    }

    private func postMiddleClick() {
        guard dragClickState == nil else { return }
        guard let location = CGEvent(source: nil)?.location else { return }
        guard
            let down = mouseEvent(.otherMouseDown, at: location, clickState: 1, button: .center),
            let up = mouseEvent(.otherMouseUp, at: location, clickState: 1, button: .center)
        else { return }
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        down.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        up.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        down.post(tap: .cghidEventTap)
        // Brief 12ms hold before posting up so frame-polled CAD/WebGL/3D apps reliably register
        // the middle-click press instead of coalescing a 0ms down+up pair.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) {
            up.post(tap: .cghidEventTap)
        }
        middleTapsPosted += 1
        log.info("three-finger tap → middle click at \(location.x, format: .fixed(precision: 0)),\(location.y, format: .fixed(precision: 0))")
        Diagnostics.record(.tap, "3-finger tap -> middle click")
    }

    /// Synthesizes a smooth continuous horizontal scroll event (with adaptive low-speed
    /// smoothing, acceleration curve, and 120Hz momentum coast) when one finger rests while another swipes.
    func postSyntheticHorizontalScroll(_ output: RestingHorizontalScrollOutput, scale: Double,
                                       acceleration: Double = 1.0,
                                       reverse: Bool, smoothing: Double = 0.0,
                                       momentumDecay: Double = 0.0) {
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
            stopSyntheticCoast(sendEnd: true)
            let rawX = applyAccel(dx * pointsPerUnit * scale * sign)
            synthSmoothX = rawX
            synthSmoothInit = true
            synthLastAt = now
            synthVelocityX = 0
            synthGestureOpen = true
            Diagnostics.record(.scroll, "resting-finger horizontal scroll began")
            // Emit `.mayBegin` (128) right before `.began` (1) so macOS browsers (Safari/Chrome/Firefox)
            // recognize resting-finger horizontal swipes for native Back/Forward edge navigation too.
            emitSyntheticHorizontalEvent(pointX: 0, scrollPhase: 128, momentumPhase: 0)
            emitSyntheticHorizontalEvent(pointX: rawX, scrollPhase: 1, momentumPhase: 0)

        case .changed(let dx):
            let rawX = applyAccel(dx * pointsPerUnit * scale * sign)
            let dt = max(now - synthLastAt, 0.004)
            synthLastAt = now

            var outX = rawX
            if smoothing > 0.01 && synthSmoothInit {
                let mag = abs(rawX)
                let speedFactor = max(0.0, min(1.0, (18.0 - mag) / 14.0))
                let w = min(max(smoothing, 0.0), 1.0) * 0.65 * speedFactor
                let alpha = 1.0 - w
                synthSmoothX = alpha * rawX + w * synthSmoothX
                outX = synthSmoothX
            } else {
                synthSmoothX = rawX
                synthSmoothInit = true
            }

            let instVel = outX / dt
            synthVelocityX = synthVelocityX * 0.55 + instVel * 0.45
            if abs(outX) < 0.05 { return }
            if abs(outX) >= 2.0 {
                scrollActivity(deltaMagnitude: abs(outX), at: now)
            }
            emitSyntheticHorizontalEvent(pointX: outX, scrollPhase: 2, momentumPhase: 0)

        case .ended:
            guard synthGestureOpen else { return }
            synthGestureOpen = false
            emitSyntheticHorizontalEvent(pointX: 0, scrollPhase: 4, momentumPhase: 0)
            synthSmoothInit = false
            // Start gentle momentum coast if the user flicked fast enough and momentum is enabled.
            if momentumDecay > 0.05 && abs(synthVelocityX) > 120.0 && (now - synthLastAt) < 0.06 {
                startSyntheticCoast(initialVelocity: synthVelocityX, decay: momentumDecay)
            }
            synthVelocityX = 0
        }
    }

    private func startSyntheticCoast(initialVelocity: Double, decay: Double) {
        stopSyntheticCoast(sendEnd: false)
        // 120Hz ProMotion-grade coasting with true dt-based exponential decay so glide speed
        // is rock-steady regardless of timer jitter.
        let tick = 1.0 / 120.0
        let lambda = 13.5 - min(max(decay, 0.0), 1.0) * 10.0 // 3.5/s (long glide) ... 13.5/s (short)
        synthCoastVelocity = initialVelocity // pt/s
        synthCoastLastAt = MachTime.now()
        synthCoastBegan = false
        synthCoastBaseTouchCount = lastRawTouches.count
        synthSubpixelRemX = 0
        let timer = Timer(timeInterval: tick, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = MachTime.now()
            let dt = min(max(now - self.synthCoastLastAt, 0.002), 0.04)
            self.synthCoastLastAt = now
            let stepX = self.synthCoastVelocity * dt
            if abs(self.synthCoastVelocity) < 18.0 {
                self.stopSyntheticCoast(sendEnd: true)
                return
            }
            let phase: Int64 = self.synthCoastBegan ? 2 : 1
            self.synthCoastBegan = true
            self.emitSyntheticHorizontalEvent(pointX: stepX, scrollPhase: 0, momentumPhase: phase)
            self.synthCoastVelocity *= exp(-lambda * dt)
        }
        RunLoop.main.add(timer, forMode: .common)
        synthCoastTimer = timer
    }

    private func stopSyntheticCoast(sendEnd: Bool) {
        guard let timer = synthCoastTimer else { return }
        timer.invalidate()
        synthCoastTimer = nil
        synthSubpixelRemX = 0
        if sendEnd && synthCoastBegan {
            emitSyntheticHorizontalEvent(pointX: 0, scrollPhase: 0, momentumPhase: 3)
        }
        synthCoastBegan = false
        synthCoastVelocity = 0
    }

    private func emitSyntheticHorizontalEvent(pointX: Double, scrollPhase: Int64, momentumPhase: Int64) {
        let emitIntX: Int64
        if scrollPhase == 4 || momentumPhase == 3 {
            synthSubpixelRemX = 0
            emitIntX = 0
        } else if pointX != 0 {
            let total = pointX + synthSubpixelRemX
            let rounded = total.rounded()
            synthSubpixelRemX = total - rounded
            emitIntX = Int64(rounded)
        } else {
            emitIntX = 0
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticScrollTag)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if let invertedField = CGEventField(rawValue: 137) {
            event.setIntegerValueField(invertedField, value: cachedNaturalScroll ? 1 : 0)
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        // Line delta first (setting it overwrites point/fixed deltas), then point and fixed (point / 10).
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64((pointX / 10.0).rounded()))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: emitIntX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: pointX / 10.0)
        event.post(tap: .cghidEventTap)
        if emitIntX != 0 { restingHorizFrames += 1 }
    }

    private func performBrowserGesture(_ action: BrowserGestureAction) {
        guard action != .none else { return }
        if gestures.config.browsersOnly {
            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            guard BrowserApps.isBrowser(frontBundle) else { return }
        }
        // macOS virtual keycodes (HIToolbox/Events.h)
        let (keyCode, flags): (CGKeyCode, CGEventFlags)
        switch action {
        case .none: return
        case .closeTab:        (keyCode, flags) = (13, .maskCommand)                    // ⌘W
        case .reopenClosedTab: (keyCode, flags) = (17, [.maskCommand, .maskShift])      // ⇧⌘T
        case .previousTab:     (keyCode, flags) = (48, [.maskControl, .maskShift])      // ⌃⇧Tab
        case .nextTab:         (keyCode, flags) = (48, .maskControl)                    // ⌃Tab
        case .newTab:          (keyCode, flags) = (17, .maskCommand)                    // ⌘T
        case .reloadPage:      (keyCode, flags) = (15, .maskCommand)                    // ⌘R
        case .back:            (keyCode, flags) = (33, .maskCommand)                    // ⌘[
        case .forward:         (keyCode, flags) = (30, .maskCommand)                    // ⌘]
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        browserGesturesFired += 1
        onBrowserGestureFired?()
        log.info("browser gesture → \(action.rawValue)")
        Diagnostics.record(.gesture, "browser gesture -> \(action.rawValue)")
    }

    private func postRightClick() {
        guard dragClickState == nil else { return } // never click while holding a drag
        guard let location = CGEvent(source: nil)?.location else { return }
        guard
            let down = mouseEvent(.rightMouseDown, at: location, clickState: 1, button: .right),
            let up = mouseEvent(.rightMouseUp, at: location, clickState: 1, button: .right)
        else { return }
        // Same tag as tap clicks: invisible to the scroll blocker and the tap recognizer.
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticClickTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        rightTapsPosted += 1
        // A right click breaks the left double-click chain, exactly as a physical one would.
        lastTapAt = -.infinity
        clickState = 1
        log.debug("tap → right click at \(location.x, format: .fixed(precision: 0)),\(location.y, format: .fixed(precision: 0))")
    }

    private func postDragDown() {
        guard dragClickState == nil else { return }
        guard let location = CGEvent(source: nil)?.location else { return }
        // Inherits the tap's click chain: tap-then-hold presses with state 2, which is also what
        // makes a quick tap-tap read as a double-click.
        let state = escalatedClickState(at: location)
        guard let down = mouseEvent(.leftMouseDown, at: location, clickState: state) else { return }
        down.post(tap: .cghidEventTap)
        dragClickState = state
        onDragPressChanged?(state)
        dragsPosted += 1
        log.debug("drag began (state \(state))")
    }

    private func postDragUp(swipeCancelled: Bool = false) {
        guard let state = dragClickState else { return }
        // Location lookup can transiently fail; the up must be posted regardless, or the
        // synthetic button stays down forever. Fall back to the last known point.
        let location = CGEvent(source: nil)?.location ?? lastTapLocation
        guard let up = mouseEvent(.leftMouseUp, at: location, clickState: state) else { return }
        if swipeCancelled {
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticCancelTag)
        }
        dragClickState = nil
        onDragPressChanged?(nil)
        up.post(tap: .cghidEventTap)
        log.debug("drag ended\(swipeCancelled ? " (swipe-cancelled)" : "")")
    }

    /// Safety: a synthetic button must never stay down past a stop/disable/device loss.
    private func endDragIfActive() {
        if dragClickState != nil { postDragUp() }
        armCursorPosition = nil
    }
}

/// C callback — no captured context allowed, so it goes through the shared instance.
private let frameCallback: Multitouch.FrameCallback = { _, rawTouches, count, timestamp, _ in
    guard let controller = TapController.shared, count >= 0 else { return 0 }
    // An empty frame (fingers all lifted) is meaningful — it's what completes a tap. The touches
    // pointer may be nil then, so an empty sample list must still reach the recognizer.
    var samples: [TouchSample] = []
    if count > 0, let rawTouches {
        let n = Int(count)
        samples.reserveCapacity(n)
        let touches = rawTouches.bindMemory(to: MTTouch.self, capacity: n)
        for i in 0..<n {
            let t = touches[i]
            // Size 0 = proximity hover (approach before contact); it would stretch measured
            // tap durations, so only actual contact counts.
            guard Multitouch.touchingStates.contains(t.state), t.size > 0 else { continue }
            samples.append(TouchSample(
                id: Int(t.identifier),
                x: Double(t.normX),
                y: Double(t.normY),
                size: Double(t.size)
            ))
        }
    }
    // Skip consecutive empty frames while fingers are off the mouse to avoid 90Hz idle main-queue hops.
    if samples.isEmpty {
        if controller.lastCallbackWasEmpty { return 0 }
        controller.lastCallbackWasEmpty = true
    } else {
        controller.lastCallbackWasEmpty = false
    }
    // Ignore the frame's own timestamp: the recognizer compares touch times against button and
    // scroll times stamped from CGEvents (mach ticks → seconds). Stamping here with the same
    // clock keeps every source comparable; callback latency is well under the tap thresholds.
    controller.handleFrame(samples, at: MachTime.now())
    return 0
}
