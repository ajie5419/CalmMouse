import Foundation
import CoreGraphics
import AppKit
import os
import CalmMouseCore

/// Owns the CGEventTap on a dedicated `.userInteractive` background RunLoop thread so main-thread
/// UI work (SwiftUI settings, 3D renders, save panels) can never block or lag mouse input.
final class EventTap {
    private let blocker: ScrollBlocker
    private let identifier = DeviceIdentifier()
    private let stateLock: UnsafeMutablePointer<os_unfair_lock>
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var movedTap: CFMachPort?
    private var movedRunLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private let log = Logger(subsystem: "com.mose.app", category: "tap")

    var treatUnknownContinuousAsMagicMouse = false
    /// Settings → General → Mouse type.
    var mouseType: MouseTypeSetting = .automatic
    /// Each device's own Treat as and wheel settings. A device without them follows
    /// `mouseType` and the blocker's template.
    var devices = DeviceSettingsIndex()
    /// Enables 120Hz ProMotion half-step resampling for uneven 70–90Hz Bluetooth Magic Mouse scrolls.
    var proMotion120HzResampling = true
    /// Stops active scroll momentum the instant a new finger lands on the Magic Mouse surface.
    var stopMomentumOnTouch = true
    /// Lock-protected touch count and 3-finger flag updated by `TapController`.
    private var _threeFingerMiddleReady = false
    private var _activeTouchCount = 0
    private var _momentumBaseTouchCount = 0
    var isThreeFingerMiddleReady: Bool {
        get { withStateLock { _threeFingerMiddleReady } }
        set { withStateLock { _threeFingerMiddleReady = newValue } }
    }

    func updateActiveTouchCount(_ count: Int, threeFingerMiddleEnabled: Bool) {
        let shouldBrake: Bool = withStateLock {
            _activeTouchCount = count
            _threeFingerMiddleReady = threeFingerMiddleEnabled && count >= 3
            guard stopMomentumOnTouch, blocker.isMomentumVisible else { return false }
            if count < _momentumBaseTouchCount {
                _momentumBaseTouchCount = count
                return false
            }
            if count > _momentumBaseTouchCount {
                blocker.stopMomentumOnTouch()
                stopOnTouchBrakes += 1
                return true
            }
            return false
        }
        if shouldBrake, let rl = tapRunLoop {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                self?.cancelPendingResample()
            }
            CFRunLoopWakeUp(rl)
        }
    }
    /// Fired the first time a device sends an event (a mouse was just connected or woke up).
    var onNewDevice: (() -> Void)? {
        get { identifier.onNewDevice }
        set { identifier.onNewDevice = newValue }
    }

    /// Tap-to-click context feeds. Always dispatched asynchronously to the main queue.
    var onMagicButton: ((_ isDown: Bool, _ t: TimeInterval) -> Void)?
    var onMagicPhysicalClick: ((_ button: Int, _ t: TimeInterval) -> Void)?
    var onMagicScroll: ((_ deltaMagnitude: Double, _ t: TimeInterval) -> Void)?
    var onMagicHorizontalScroll: ((_ t: TimeInterval) -> Void)?
    private var middleClickConverted = false
    /// Absorbs tiny accidental drags right after a stiff Magic Mouse click.
    let jitterFilter = ClickJitterFilter()
    /// Absorbs tiny shell-flex cursor wobble during the ~65ms before a stiff Magic Mouse click.
    let preClickFreeze = PreClickPointerFreeze()
    /// Sub-pixel remainder accumulator so slow micro-scrolls and momentum tails never lose
    /// fractional pixels to integer rounding on `PointDeltaAxis`.
    private var subpixelRemX: Double = 0
    private var subpixelRemY: Double = 0
    /// Pending 120Hz half-step remainder (accessed exclusively on `tapRunLoop`).
    private var pendingResampleX: Double = 0
    private var pendingResampleY: Double = 0
    private var pendingResampleEvent: CGEvent?
    private var resampleTimer: CFRunLoopTimer?

    /// Non-nil while a synthetic drag holds the button down (value = that press's click state).
    /// macOS turns hardware motion into `leftMouseDragged` only for *physically* held buttons, so
    /// while this is set the tap rewrites every `mouseMoved` into a dragged event itself —
    /// without that, apps and window dragging only show the result when the button releases.
    private var _syntheticDragClickState: Int64?
    var syntheticDragClickState: Int64? {
        get { withStateLock { _syntheticDragClickState } }
        set {
            let changed: Bool = withStateLock {
                let c = (newValue != nil) != (_syntheticDragClickState != nil)
                _syntheticDragClickState = newValue
                return c
            }
            guard changed else { return }
            updateMovedTapEnabled()
        }
    }

    private var shouldRunMovedTap: Bool {
        withStateLock { _syntheticDragClickState != nil || preClickFreeze.isArmed }
    }

    func updateMovedTapEnabled() {
        if let port = movedTap {
            CGEvent.tapEnable(tap: port, enable: shouldRunMovedTap)
        }
    }

    func notePreClick(at t: TimeInterval) {
        // Only freeze cursor wobble when the pointer was already resting on a target (>= 40ms
        // since the last mouseMoved). Never interrupt active slow cursor movement!
        let idleTime = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        guard idleTime >= 0.04 else { return }
        let armed: Bool = withStateLock {
            preClickFreeze.notePreClick(at: t)
            return preClickFreeze.isArmed
        }
        if armed {
            updateMovedTapEnabled()
        }
    }

    /// The mouse CalmMouse most recently acted on — surfaced in the menu as a sanity check.
    private(set) var lastSeenDevice: String?
    /// Vendor, product and transport of `lastSeenDevice`, for `--status`.
    private(set) var lastSeenDeviceID: String?
    /// What `lastSeenDevice` was handled as.
    private(set) var lastSeenDeviceKind: MouseKind?
    private var lastSeenSender: UInt64 = 0
    /// Scroll events whose sender could not be resolved to any device. A real mouse landing
    /// here (rather than in `otherDevicesSeen`) means the registry lookup failed, not the match.
    private(set) var unidentifiedScrolls = 0
    private(set) var swallowedCount = 0
    /// Per-feature hit counters (all incremented under `stateLock` or exclusively on `tapRunLoop`).
    private(set) var resampledActiveFrames = 0
    private(set) var resampledMomentumFrames = 0
    private(set) var stopOnTouchBrakes = 0
    private(set) var clickJitterSwallowed = 0
    private(set) var preClickPointerFreezes = 0
    private(set) var threeFingerMiddleConverted = 0

    func resetMetrics() {
        withStateLock {
            swallowedCount = 0
            resampledActiveFrames = 0
            resampledMomentumFrames = 0
            stopOnTouchBrakes = 0
            clickJitterSwallowed = 0
            preClickPointerFreezes = 0
            threeFingerMiddleConverted = 0
        }
    }

    /// Devices that sent events but are left alone (trackpads, mostly). If the mouse you are
    /// holding shows up here, identification is what's wrong.
    var otherDevicesSeen: [String] {
        withStateLock {
            identifier.seenDevices
                .filter { MouseClassifier.kind(of: $0.identity, event: .button, setting: setting(for: $0)) == nil }
                .map(\.summary)
        }
    }

    var isRunning: Bool { tap != nil }

    init(blocker: ScrollBlocker) {
        self.blocker = blocker
        self.stateLock = .allocate(capacity: 1)
        self.stateLock.initialize(to: os_unfair_lock())
    }

    deinit {
        stop()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
    }

    @inline(__always)
    func withStateLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        return body()
    }

    /// Thread-safe access to `ScrollBlocker` from the main thread (settings updates, wake resets,
    /// status snapshots) without blocking or racing the high-priority EventTap thread.
    @inline(__always)
    func withBlocker<T>(_ body: (ScrollBlocker) -> T) -> T {
        withStateLock { body(blocker) }
    }

    // MARK: Lifecycle

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }

        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(userInfo).takeUnretainedValue()
            return tap.handle(type: type, event: event)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log.error("CGEvent.tapCreate failed (missing Accessibility permission?)")
            return false
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        runLoopSource = source

        let movedCallback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(userInfo).takeUnretainedValue()
            return tap.handleMoved(type: type, event: event)
        }
        if let movedPort = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: 1 << CGEventType.mouseMoved.rawValue,
            callback: movedCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) {
            movedTap = movedPort
            movedRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, movedPort, 0)
        } else {
            log.error("motion tap creation failed — tap-and-drag motion won't render live")
        }

        // Run the tap on a dedicated high-priority RunLoop thread so UI work on the main thread
        // never stalls WindowServer's synchronous event delivery.
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            let rl = CFRunLoopGetCurrent()
            self.tapRunLoop = rl
            if let s = self.runLoopSource { CFRunLoopAddSource(rl, s, .commonModes) }
            if let ms = self.movedRunLoopSource { CFRunLoopAddSource(rl, ms, .commonModes) }
            if let p = self.tap { CGEvent.tapEnable(tap: p, enable: true) }
            if let mp = self.movedTap { CGEvent.tapEnable(tap: mp, enable: self.shouldRunMovedTap) }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.mose.event-tap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
        ready.wait()

        log.info("event tap started on dedicated userInteractive thread")
        Diagnostics.record(.system, "event tap started (dedicated thread)")
        return true
    }

    /// Re-enables the Mach port if macOS silently disabled it across sleep, screen lock, or
    /// secure text entry, and clears any stale in-flight button/drag state.
    func ensureEnabled() {
        withStateLock {
            middleClickConverted = false
            jitterFilter.reset()
            preClickFreeze.reset()
            subpixelRemX = 0
            subpixelRemY = 0
        }
        if let rl = tapRunLoop {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                self?.cancelPendingResample()
            }
            CFRunLoopWakeUp(rl)
        }
        if let port = tap {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        updateMovedTapEnabled()
    }

    func stop() {
        guard let port = tap else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let movedPort = movedTap {
            CGEvent.tapEnable(tap: movedPort, enable: false)
        }
        if let rl = tapRunLoop {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                guard let self else { return }
                self.cancelPendingResample()
                if let s = self.runLoopSource { CFRunLoopRemoveSource(rl, s, .commonModes) }
                if let ms = self.movedRunLoopSource { CFRunLoopRemoveSource(rl, ms, .commonModes) }
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
        }
        tapRunLoop = nil
        tapThread = nil
        runLoopSource = nil
        tap = nil
        movedRunLoopSource = nil
        movedTap = nil
        withStateLock {
            middleClickConverted = false
            jitterFilter.reset()
            preClickFreeze.reset()
            subpixelRemX = 0
            subpixelRemY = 0
        }
        log.info("event tap stopped")
        Diagnostics.record(.system, "event tap stopped")
    }

    // MARK: Event handling

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS disables taps that are slow or when a secure input field is focused. Re-arm.
            if let port = tap { CGEvent.tapEnable(tap: port, enable: true) }
            log.notice("tap was disabled (\(type.rawValue)); re-enabled")
            Diagnostics.record(.system, "event tap disabled (\(type.rawValue)); re-enabled")
            return Unmanaged.passUnretained(event)

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            handleButton(event, isDown: true)
            return Unmanaged.passUnretained(event)

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            handleButton(event, isDown: false)
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            let action: Int = withStateLock {
                if middleClickConverted { return 1 }
                let loc = event.location
                if jitterFilter.shouldSwallowDrag(x: loc.x, y: loc.y, at: seconds(event)) {
                    clickJitterSwallowed += 1
                    return 2
                }
                return 0
            }
            if action == 1 {
                event.type = .otherMouseDragged
                event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                return Unmanaged.passUnretained(event)
            }
            if action == 2 { return nil }
            return Unmanaged.passUnretained(event)

        case .scrollWheel:
            return handleScroll(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// The motion tap's callback — only live during a synthetic drag or the tiny ~65ms pre-click
    /// freeze window. Never warps the cursor.
    private func handleMoved(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port = movedTap, shouldRunMovedTap {
                CGEvent.tapEnable(tap: port, enable: true)
            }
        case .mouseMoved:
            let (swallow, shouldDisable): (Bool, Bool) = withStateLock {
                guard preClickFreeze.isArmed else { return (false, _syntheticDragClickState == nil) }
                guard mouseKind(of: event, .button) == .magicMouse else { return (false, false) }
                let dx = event.getDoubleValueField(.mouseEventDeltaX)
                let dy = event.getDoubleValueField(.mouseEventDeltaY)
                let s = preClickFreeze.shouldSwallowMove(dx: dx, dy: dy, at: seconds(event))
                if s { preClickPointerFreezes += 1 }
                let done = !preClickFreeze.isArmed && _syntheticDragClickState == nil
                return (s, done)
            }
            if shouldDisable, let port = movedTap {
                CGEvent.tapEnable(tap: port, enable: false)
            }
            if swallow { return nil }
            if let clickState = syntheticDragClickState {
                Self.convertMovedToDragged(event, clickState: clickState)
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// The "Treat as" that applies to a device: its own, else the shared Mouse type.
    private func setting(for info: DeviceIdentifier.DeviceInfo?) -> MouseTypeSetting {
        info.flatMap { devices.typeOverride(key: $0.settingsKey, name: $0.product) } ?? mouseType
    }

    /// Which kind of mouse this event is to be handled as, or nil to leave it alone.
    private func mouseKind(of event: CGEvent, _ eventKind: PointerEventKind) -> MouseKind? {
        classify(event, eventKind).kind
    }

    /// The kind, plus the device it came from when the sender could be resolved.
    private func classify(_ event: CGEvent, _ eventKind: PointerEventKind)
        -> (kind: MouseKind?, info: DeviceIdentifier.DeviceInfo?) {
        let sender = identifier.senderID(of: event)
        let info = identifier.info(forSenderID: sender)
        if info == nil, case .scroll = eventKind { unidentifiedScrolls += 1 }
        let kind = MouseClassifier.kind(of: info?.identity, event: eventKind, setting: setting(for: info),
                                        unknownContinuousIsMagicMouse: treatUnknownContinuousAsMagicMouse)
        if let info, let kind, sender != lastSeenSender {
            lastSeenSender = sender
            lastSeenDevice = info.product
            lastSeenDeviceID = info.idSummary
            lastSeenDeviceKind = kind
        }
        return (kind, info)
    }

    private func handleButton(_ event: CGEvent, isDown: Bool) {
        // Buttons: we can't ask a button event whether it's "continuous", so for a device that
        // can't be identified the Mouse type setting alone decides. Trackpad buttons never count.
        let sourceTag = event.getIntegerValueField(.eventSourceUserData)
        if sourceTag == TapController.syntheticClickTag {
            return
        }
        if sourceTag == TapController.syntheticCancelTag {
            // A drag was cancelled because the finger is scroll-swiping RIGHT NOW: no release
            // grace, and the gesture already in flight must scroll from its next event.
            withStateLock { blocker.liftBlockingImmediately() }
            return
        }
        if sourceTag == TapController.syntheticTag {
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            withStateLock { blocker.magicMouseButton(button, isDown: isDown, at: MachTime.now()) }
            return
        }
        let kind = withStateLock { mouseKind(of: event, .button) }
        guard kind == .magicMouse else { return }
        if isDown { cancelPendingResample() }
        let t = seconds(event)
        var button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        let (convertedDown, disarmedFreeze): (Bool, Bool) = withStateLock {
            var didConvert = false
            if isDown, event.type == .leftMouseDown {
                if _threeFingerMiddleReady {
                    middleClickConverted = true
                    threeFingerMiddleConverted += 1
                    event.type = .otherMouseDown
                    event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                    button = 2
                    didConvert = true
                } else {
                    middleClickConverted = false
                }
            } else if !isDown, event.type == .leftMouseUp, middleClickConverted {
                middleClickConverted = false
                event.type = .otherMouseUp
                event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                button = 2
            }
            blocker.magicMouseButton(button, isDown: isDown, at: t)
            let wasArmed = preClickFreeze.isArmed
            preClickFreeze.notePhysicalButton()
            if event.type == .leftMouseDown {
                let loc = event.location
                jitterFilter.buttonDown(x: loc.x, y: loc.y, at: t)
            } else if event.type == .leftMouseUp {
                jitterFilter.buttonUp()
            }
            return (didConvert, wasArmed)
        }
        if disarmedFreeze {
            updateMovedTapEnabled()
        }
        if convertedDown {
            log.info("three-finger physical click → middle click down")
            DispatchQueue.main.async { Diagnostics.record(.click, "3-finger physical click -> middle down") }
        }
        let finalButton = button
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if isDown { self.onMagicPhysicalClick?(finalButton, t) }
            self.onMagicButton?(isDown, t)
        }
    }

    private func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == TapController.syntheticScrollTag {
            return Unmanaged.passUnretained(event)
        }
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let t = seconds(event)
        let phase = Self.phase(event.getIntegerValueField(.scrollWheelEventScrollPhase))
        let momentum = Self.momentum(event.getIntegerValueField(.scrollWheelEventMomentumPhase))
        let dx = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let mods = Self.combo(from: event.flags)

        var safetyReset = false
        let (magic, decision, allowResample): (Bool, ScrollDecision, Bool) = withStateLock {
            let (kind, _) = classify(event, .scroll(isContinuous: isContinuous))
            let isMagic = kind == .magicMouse
            if blocker.anyButtonDown && !Self.anyPhysicalButtonPressed() {
                blocker.forceReleaseAllButtons(at: t)
                safetyReset = true
            }
            let e = ScrollEvent(
                timestamp: t,
                fromMagicMouse: isMagic,
                isContinuous: isContinuous,
                phase: phase,
                momentum: momentum,
                deltaX: dx,
                deltaY: dy,
                modifiers: mods
            )
            let dec = blocker.handleScroll(e)
            if case .drop = dec { swallowedCount += 1 }
            if isMagic && momentum == .began {
                _momentumBaseTouchCount = _activeTouchCount
            }
            // Only resample active vertical finger-on-surface scrolling; leave native momentum and
            // horizontal swipes untouched so macOS elastic rubber-banding and browser Back/Forward
            // swipe gestures stay 100% intact with zero dropped tail.
            let isVerticalDominant = abs(dy) >= abs(dx)
            let resample = proMotion120HzResampling && isMagic && isContinuous
                && momentum == .none && phase == .changed && mods.isEmpty && isVerticalDominant
            return (isMagic, dec, resample)
        }

        if safetyReset {
            log.notice("no physical button pressed but state said otherwise — reset")
            DispatchQueue.main.async { Diagnostics.record(.scroll, "safety valve: reset stuck button state") }
        }
        if magic {
            let mag = abs(dx) + abs(dy)
            let isNativeHoriz = abs(dx) > 0.5 && momentum == .none
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onMagicScroll?(mag, t)
                if isNativeHoriz { self.onMagicHorizontalScroll?(t) }
            }
        }

        // CRITICAL: Never `ev.post` a pending `.changed` half-step inside `.ended`/`.cancelled`/momentum
        // callbacks — `ev.post` enqueues AFTER the current `.ended` event, which wedges macOS
        // rubber-banding at the top and bottom of scroll views. Cancel cleanly instead.
        if phase == .began || phase == .ended || phase == .cancelled || momentum != .none {
            cancelPendingResample()
        }

        switch decision {
        case .pass:
            if allowResample && (abs(dx) + abs(dy)) >= 1.5 {
                apply(ScrollRewrite(phase: phase, momentum: momentum), to: event, canResample: true)
            }
            return Unmanaged.passUnretained(event)
        case .drop:
            cancelPendingResample()
            return nil
        case .rewrite(let r):
            let canSplit = allowResample && !r.swapAxes && r.momentum != .ended && r.phase != .ended && r.phase != .cancelled
            apply(r, to: event, canResample: canSplit)
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: 120Hz ProMotion Half-Step Resampler (runs exclusively on `tapRunLoop`)

    private func scheduleResampleHalfStep(dx: Double, dy: Double, template: CGEvent) {
        pendingResampleX = dx
        pendingResampleY = dy
        pendingResampleEvent = template.copy()
        if let existing = resampleTimer {
            CFRunLoopTimerInvalidate(existing)
            resampleTimer = nil
        }
        guard let rl = tapRunLoop else { return }
        // Fire 8.33ms later (exact 120Hz ProMotion midpoint between 60–90Hz Bluetooth packets).
        let fireDate = CFAbsoluteTimeGetCurrent() + (1.0 / 120.0)
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireDate, 0, 0, 0) { [weak self] _ in
            self?.emitPendingResample()
        }
        if let timer {
            resampleTimer = timer
            CFRunLoopAddTimer(rl, timer, .commonModes)
        }
    }

    private func emitPendingResample() {
        if let existing = resampleTimer {
            CFRunLoopTimerInvalidate(existing)
            resampleTimer = nil
        }
        let px = pendingResampleX
        let py = pendingResampleY
        let template = pendingResampleEvent
        pendingResampleX = 0
        pendingResampleY = 0
        pendingResampleEvent = nil
        guard let ev = template, abs(px) >= 0.05 || abs(py) >= 0.05 else { return }

        let isMomentum = ev.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
        let (emitX, emitY): (Int64, Int64) = withStateLock {
            var ex: Int64 = 0, ey: Int64 = 0
            if px != 0 {
                let tx = px + subpixelRemX; let rx = tx.rounded(); subpixelRemX = tx - rx; ex = Int64(rx)
            }
            if py != 0 {
                let ty = py + subpixelRemY; let ry = ty.rounded(); subpixelRemY = ty - ry; ey = Int64(ry)
            }
            if ex != 0 || ey != 0 {
                if isMomentum { resampledMomentumFrames += 1 } else { resampledActiveFrames += 1 }
            }
            return (ex, ey)
        }
        guard emitX != 0 || emitY != 0 else { return }

        // Posting a copy of the original hardware CGEvent preserves all private macOS fields
        // (including kCGScrollWheelEventDirectionInvertedFromDevice = 137 and gesture metadata)
        // so apps like WeChat/AppKit/Electron never flip scroll direction on resampled half-steps.
        ev.setIntegerValueField(.eventSourceUserData, value: TapController.syntheticScrollTag)
        ev.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64((py / 10.0).rounded()))
        ev.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64((px / 10.0).rounded()))
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: emitY)
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: emitX)
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: py / 10.0)
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: px / 10.0)
        ev.post(tap: .cghidEventTap)
    }

    private func flushPendingResample() {
        if pendingResampleX != 0 || pendingResampleY != 0 {
            emitPendingResample()
        } else if let existing = resampleTimer {
            CFRunLoopTimerInvalidate(existing)
            resampleTimer = nil
            pendingResampleEvent = nil
        }
    }

    private func cancelPendingResample() {
        if let existing = resampleTimer {
            CFRunLoopTimerInvalidate(existing)
            resampleTimer = nil
        }
        pendingResampleX = 0
        pendingResampleY = 0
        pendingResampleEvent = nil
    }

    /// Writes a rewrite back onto the CGEvent. Deltas exist in three parallel representations
    /// (line, point, fixed-point); apps read different ones, so all three must stay consistent.
    internal func apply(_ r: ScrollRewrite, to event: CGEvent, canResample: Bool = false) {
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Self.phaseRaw(r.phase))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Self.momentumRaw(r.momentum))

        var pointY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        var pointX = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        var lineY = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        var lineX = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        var fixedY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        var fixedX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)

        if let ox = r.overrideDeltaX {
            pointX = ox; fixedX = ox / 10.0; lineX = ox / 10.0
        }
        if let oy = r.overrideDeltaY {
            pointY = oy; fixedY = oy / 10.0; lineY = oy / 10.0
        }

        if r.swapAxes {
            swap(&pointX, &pointY); swap(&lineX, &lineY); swap(&fixedX, &fixedY)
        }
        if r.invert {
            pointX = -pointX; pointY = -pointY
            lineX = -lineX; lineY = -lineY
            fixedX = -fixedX; fixedY = -fixedY
        }
        if abs(r.scaleX - 1.0) > 1e-6 {
            pointX *= r.scaleX
            lineX *= r.scaleX
            fixedX *= r.scaleX
        }
        if abs(r.scaleY - 1.0) > 1e-6 {
            pointY *= r.scaleY
            lineY *= r.scaleY
            fixedY *= r.scaleY
        }
        if r.zeroX { pointX = 0; lineX = 0; fixedX = 0; withStateLock { subpixelRemX = 0 } }
        if r.zeroY { pointY = 0; lineY = 0; fixedY = 0; withStateLock { subpixelRemY = 0 } }
        if r.phase == .ended || r.phase == .cancelled || r.momentum == .ended {
            withStateLock { subpixelRemX = 0; subpixelRemY = 0 }
        }

        // 120Hz ProMotion half-step split: emit 55% now (0ms leading-edge latency) and schedule
        // the remaining 45% 8.33ms later so uneven 70–90Hz Bluetooth packets glide at 120Hz.
        if canResample {
            if pendingResampleX != 0 || pendingResampleY != 0 {
                pointX += pendingResampleX
                pointY += pendingResampleY
                pendingResampleX = 0
                pendingResampleY = 0
            }
            if abs(pointX) + abs(pointY) >= 1.5 {
                let halfX = pointX * 0.45
                let halfY = pointY * 0.45
                pointX -= halfX
                pointY -= halfY
                lineX = pointX / 10.0
                lineY = pointY / 10.0
                fixedX = pointX / 10.0
                fixedY = pointY / 10.0
                scheduleResampleHalfStep(dx: halfX, dy: halfY, template: event)
            }
        }

        // Sub-pixel remainder accumulation: carries fractional point deltas across frames so
        // slow precision scrolling (e.g. 0.4 pt/frame) and soft momentum tails glide smoothly
        // pixel-by-pixel instead of rounding down to 0.
        let (emitPointX, emitPointY): (Int64, Int64) = withStateLock {
            var ex: Int64 = 0, ey: Int64 = 0
            if pointY != 0 {
                let totalY = pointY + subpixelRemY
                let roundedY = totalY.rounded()
                subpixelRemY = totalY - roundedY
                ey = Int64(roundedY)
            }
            if pointX != 0 {
                let totalX = pointX + subpixelRemX
                let roundedX = totalX.rounded()
                subpixelRemX = totalX - roundedX
                ex = Int64(roundedX)
            }
            return (ex, ey)
        }

        // Write order matters: setting the *line* delta also overwrites the point delta (with
        // line × 8) and the fixed-point delta. Setting point or fixed-point touches only itself.
        // So line first, then point, then fixed — otherwise a swap or invert comes out 8x too big.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(lineY.rounded()))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(lineX.rounded()))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: emitPointY)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: emitPointX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedY)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixedX)

        if !r.addModifiers.isEmpty || !r.removeModifiers.isEmpty {
            var flags = event.flags
            flags.subtract(Self.flags(from: r.removeModifiers))
            flags.formUnion(Self.flags(from: r.addModifiers))
            event.flags = flags
        }
    }

    /// Rewrites a hardware `mouseMoved` into the `leftMouseDragged` the system would have
    /// produced had the button been physically held. Deltas and location are already right;
    /// only the type and button identity change.
    static func convertMovedToDragged(_ event: CGEvent, clickState: Int64) {
        event.type = .leftMouseDragged
        event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.setDoubleValueField(.mouseEventPressure, value: 1)
    }

    // MARK: Conversions

    private func seconds(_ event: CGEvent) -> TimeInterval {
        MachTime.seconds(event.timestamp)
    }

    private static func anyPhysicalButtonPressed() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left) ||
        CGEventSource.buttonState(.combinedSessionState, button: .right) ||
        CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    static func combo(from flags: CGEventFlags) -> ModifierCombo {
        var c: ModifierCombo = []
        if flags.contains(.maskCommand) { c.insert(.command) }
        if flags.contains(.maskAlternate) { c.insert(.option) }
        if flags.contains(.maskControl) { c.insert(.control) }
        if flags.contains(.maskShift) { c.insert(.shift) }
        return c
    }

    static func flags(from combo: ModifierCombo) -> CGEventFlags {
        var f: CGEventFlags = []
        if combo.contains(.command) { f.insert(.maskCommand) }
        if combo.contains(.option) { f.insert(.maskAlternate) }
        if combo.contains(.control) { f.insert(.maskControl) }
        if combo.contains(.shift) { f.insert(.maskShift) }
        return f
    }

    // CGScrollPhase / CGMomentumScrollPhase raw values.
    static func phase(_ raw: Int64) -> ScrollPhase {
        switch raw {
        case 1: return .began
        case 2: return .changed
        case 4: return .ended
        case 8: return .cancelled
        case 128: return .mayBegin
        default: return .none
        }
    }
    static func phaseRaw(_ p: ScrollPhase) -> Int64 {
        switch p {
        case .none: return 0
        case .began: return 1
        case .changed: return 2
        case .ended: return 4
        case .cancelled: return 8
        case .mayBegin: return 128
        }
    }
    static func momentum(_ raw: Int64) -> MomentumPhase {
        switch raw {
        case 1: return .began
        case 2: return .continued
        case 3: return .ended
        default: return .none
        }
    }
    static func momentumRaw(_ m: MomentumPhase) -> Int64 {
        switch m {
        case .none: return 0
        case .began: return 1
        case .continued: return 2
        case .ended: return 3
        }
    }
}
