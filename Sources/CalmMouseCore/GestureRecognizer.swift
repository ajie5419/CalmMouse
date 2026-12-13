import Foundation

// MARK: - Browser Gesture Actions

public enum BrowserGestureAction: String, Codable, CaseIterable, Sendable {
    case none
    case closeTab
    case reopenClosedTab
    case previousTab
    case nextTab
    case newTab
    case reloadPage
    case back
    case forward

    public var label: String {
        switch self {
        case .none:            return "Off"
        case .closeTab:        return "Close tab (⌘W)"
        case .reopenClosedTab: return "Reopen closed tab (⇧⌘T)"
        case .previousTab:     return "Previous tab (⌃⇧Tab)"
        case .nextTab:         return "Next tab (⌃Tab)"
        case .newTab:          return "New tab (⌘T)"
        case .reloadPage:      return "Reload page (⌘R)"
        case .back:            return "Back (⌘[)"
        case .forward:         return "Forward (⌘])"
        }
    }
}

/// Common macOS web browsers, matched by bundle identifier so browser gestures never close
/// windows in editors or chat apps by accident when `browsersOnly` is enabled.
public enum BrowserApps {
    public static let bundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "company.thebrowser.Browser",   // Arc
        "company.thebrowser.dia",       // Dia
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "app.zen-browser.zen",          // Zen
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
        "com.vivaldi.Vivaldi",
        "com.kagi.kagimacOS",           // Orion
        "com.sigmaos.sigmaos.macos",    // SigmaOS
    ]

    public static func isBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }
}

// MARK: - Config

public struct GestureConfig: Equatable, Sendable {
    public var enabled: Bool = true
    public var browsersOnly: Bool = true
    public var frontIsHighY: Bool = true

    public var twoFingerDoubleTap: BrowserGestureAction = .closeTab
    public var twoFingerSwipeUp: BrowserGestureAction = .previousTab
    public var twoFingerSwipeDown: BrowserGestureAction = .nextTab

    // Tunables (balanced: rejects capacitive flickers & resting-finger rests while keeping intentional double-taps reliable)
    public var twoFingerTapMaxDuration: TimeInterval = 0.25
    public var twoFingerTapMaxMovement: Double = 0.07
    public var twoFingerDoubleTapWindow: TimeInterval = 0.45
    public var twoFingerDoubleTapMaxCentroidDistance: Double = 0.16
    public var scrollCooldown: TimeInterval = 0.22
    public var twoFingerSwipeThreshold: Double = 0.10
    public var twoFingerSwipeMaxDuration: TimeInterval = 0.65
    public var cooldown: TimeInterval = 0.30

    public var hasAnyAction: Bool {
        guard enabled else { return false }
        return twoFingerDoubleTap != .none
            || twoFingerSwipeUp != .none
            || twoFingerSwipeDown != .none
    }

    public init() {}
}

// MARK: - Recognizer

/// Pure multi-finger gesture recognizer for browser shortcuts:
/// - Two-finger double-tap (e.g. close tab ⌘W)
/// - Two-finger vertical swipes (e.g. previous/next tab, without conflicting with macOS horizontal Space swipes)
public final class GestureRecognizer {
    public var config: GestureConfig

    private var buttonIsDown = false
    private var lastButtonUp: TimeInterval = -.infinity
    private var lastScrollAt: TimeInterval = -.infinity
    private var cooldownUntil: TimeInterval = -.infinity

    // Two-finger tap tracking (inline 2-finger slots — zero heap allocations on 90Hz hot path)
    private var twoActive = false
    private var twoStartTime: TimeInterval = 0
    private var twoID0: Int = 0, twoOrig0X: Double = 0, twoOrig0Y: Double = 0
    private var twoID1: Int = 0, twoOrig1X: Double = 0, twoOrig1Y: Double = 0
    private var twoInvalidated = false
    private var prevTouchCount = 0
    private var firstFingerID: Int?
    private var firstFingerDownAt: TimeInterval = -.infinity
    private var lastTwoFingerTapAt: TimeInterval = -.infinity
    private var lastTapCentroidX: Double = 0
    private var lastTapCentroidY: Double = 0

    // Two-finger vertical swipe tracking (inline 2-finger slots — zero heap allocations)
    private var twoSwipeActive = false
    private var twoSwipeStartTime: TimeInterval = 0
    private var swipeID0: Int = 0, swipeOrig0X: Double = 0, swipeOrig0Y: Double = 0
    private var swipeID1: Int = 0, swipeOrig1X: Double = 0, swipeOrig1Y: Double = 0
    private var twoSwipeFired = false
    /// True only while BOTH fingers are actively moving vertically together in the same direction.
    public private(set) var isTwoFingerVerticalSwiping = false

    /// Optional diagnostic callback explaining why a candidate two-finger tap was rejected.
    public var onDoubleTapRejected: ((String) -> Void)?

    public init(config: GestureConfig = GestureConfig()) {
        self.config = config
    }

    public func physicalButton(isDown: Bool, at t: TimeInterval) {
        buttonIsDown = isDown
        if isDown {
            twoInvalidated = true
            twoSwipeFired = true
            lastTwoFingerTapAt = -.infinity
        } else {
            lastButtonUp = t
        }
    }

    /// Real scrolling vetoes two-finger double-tap so short scroll lifts never close a tab.
    public func noteScroll(deltaMagnitude: Double, at t: TimeInterval) {
        guard deltaMagnitude >= 6.0 else { return }
        lastScrollAt = t
        twoInvalidated = true
        lastTwoFingerTapAt = -.infinity
    }

    public func reset() {
        buttonIsDown = false
        lastScrollAt = -.infinity
        twoActive = false
        twoInvalidated = false
        prevTouchCount = 0
        firstFingerID = nil
        firstFingerDownAt = -.infinity
        lastTwoFingerTapAt = -.infinity
        twoSwipeActive = false
        twoSwipeFired = false
        isTwoFingerVerticalSwiping = false
    }

    @discardableResult
    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval, cursorMoving: Bool = false) -> [BrowserGestureAction] {
        handleFrame(rawTouches: touches, activeTouches: touches, at: t, cursorMoving: cursorMoving)
    }

    /// Processes a Multitouch frame:
    /// - `rawTouches` feeds two-finger vertical swipes (so edge-adjacent swipes never lose a finger)
    /// - `activeTouches` (edge-filtered) feeds two-finger double-tap (so a thumb/ring finger gripping
    ///   the side rim never turns a two-finger top tap into a 3-finger touch or blocks `0 -> 2 -> 0`).
    @discardableResult
    public func handleFrame(rawTouches: [TouchSample], activeTouches: [TouchSample], at t: TimeInterval, cursorMoving: Bool = false) -> [BrowserGestureAction] {
        guard config.hasAnyAction else {
            if twoActive || twoSwipeActive { reset() }
            return []
        }
        if rawTouches.isEmpty && activeTouches.isEmpty && !twoActive && !twoSwipeActive {
            prevTouchCount = 0
            firstFingerID = nil
            firstFingerDownAt = -.infinity
            return []
        }

        let swipeAction = updateTwoFingerVerticalSwipe(rawTouches, at: t)
        if swipeAction != nil { twoInvalidated = true }
        let tapAction = updateTwoFingerDoubleTap(activeTouches, at: t, cursorMoving: cursorMoving)
        if swipeAction == nil && tapAction == nil { return [] }
        var actions: [BrowserGestureAction] = []
        if let swipeAction { actions.append(swipeAction) }
        if let tapAction { actions.append(tapAction) }
        return actions
    }

    // MARK: Two-finger double-tap

    private func updateTwoFingerDoubleTap(_ touches: [TouchSample], at t: TimeInterval, cursorMoving: Bool) -> BrowserGestureAction? {
        defer { prevTouchCount = touches.count }
        guard config.twoFingerDoubleTap != .none else {
            twoActive = false
            return nil
        }

        if touches.isEmpty && !twoActive {
            firstFingerID = nil
            firstFingerDownAt = -.infinity
            return nil
        }

        if !twoActive {
            if touches.count == 1 {
                let id = touches[0].id
                if prevTouchCount == 0 || firstFingerID != id {
                    firstFingerID = id
                    firstFingerDownAt = t
                }
                return nil
            }
            // Require both fingers to land from an empty top surface: either directly 0 -> 2,
            // or staggered 0 -> 1 -> 2 within 110ms (rejects a finger that was resting > 110ms).
            let landedFromEmpty = (prevTouchCount == 0) || (prevTouchCount == 1 && (t - firstFingerDownAt) <= 0.11)
            guard touches.count == 2 else { return nil }
            guard landedFromEmpty else {
                if prevTouchCount < 2 { onDoubleTapRejected?("rested(\(Int((t - firstFingerDownAt)*1000))ms)") }
                return nil
            }
            guard !buttonIsDown, !cursorMoving, t >= cooldownUntil,
                  t - lastButtonUp >= 0.25,
                  t - lastScrollAt >= config.scrollCooldown else {
                if prevTouchCount < 2 {
                    if cursorMoving { onDoubleTapRejected?("cursorMoving") }
                    else if t - lastScrollAt < config.scrollCooldown { onDoubleTapRejected?("scrollCooldown") }
                }
                return nil
            }
            // Reject extreme side-rim grip pairs while keeping natural right-finger taps reliable.
            let t0 = touches[0], t1 = touches[1]
            let onTopSurface = t0.x >= 0.03 && t0.x <= 0.97 && t1.x >= 0.03 && t1.x <= 0.97
            let fingersTogether = abs(t0.x - t1.x) <= 0.80
            guard onTopSurface && fingersTogether else {
                if prevTouchCount < 2 { onDoubleTapRejected?("edgeOrWide") }
                return nil
            }

            twoActive = true
            twoStartTime = t
            twoInvalidated = false
            twoID0 = t0.id; twoOrig0X = t0.x; twoOrig0Y = t0.y
            twoID1 = t1.id; twoOrig1X = t1.x; twoOrig1Y = t1.y
            return nil
        }

        if buttonIsDown || cursorMoving || touches.count > 2 || (t - twoStartTime) > config.twoFingerTapMaxDuration {
            twoInvalidated = true
        }

        var remainingCount = 0
        let maxMoveSq = config.twoFingerTapMaxMovement * config.twoFingerTapMaxMovement
        for touch in touches {
            if touch.id == twoID0 {
                remainingCount += 1
                let dx = touch.x - twoOrig0X, dy = touch.y - twoOrig0Y
                if dx * dx + dy * dy > maxMoveSq { twoInvalidated = true }
            } else if touch.id == twoID1 {
                remainingCount += 1
                let dx = touch.x - twoOrig1X, dy = touch.y - twoOrig1Y
                if dx * dx + dy * dy > maxMoveSq { twoInvalidated = true }
            }
        }

        if remainingCount == 0 {
            let duration = t - twoStartTime
            let cx = (twoOrig0X + twoOrig1X) * 0.5
            let cy = (twoOrig0Y + twoOrig1Y) * 0.5

            // Require >= 15ms contact duration to reject 1-frame capacitive sensor flickers
            // while allowing crisp quick two-finger taps.
            let valid = !twoInvalidated
                && touches.isEmpty
                && !buttonIsDown
                && duration >= 0.015
                && duration <= config.twoFingerTapMaxDuration
                && (t - lastScrollAt) >= config.scrollCooldown
                && t >= cooldownUntil
            twoActive = false
            twoInvalidated = false
            firstFingerID = nil
            firstFingerDownAt = -.infinity
            guard valid else { return nil }

            let dcx = cx - lastTapCentroidX
            let dcy = cy - lastTapCentroidY
            let sameSpot = (dcx * dcx + dcy * dcy) <= config.twoFingerDoubleTapMaxCentroidDistance * config.twoFingerDoubleTapMaxCentroidDistance
            let gap = t - lastTwoFingerTapAt

            // Require >= 45ms gap between tap 1 and tap 2 to reject rapid capacitive bounce.
            if gap >= 0.045 && gap <= config.twoFingerDoubleTapWindow && sameSpot {
                lastTwoFingerTapAt = -.infinity
                cooldownUntil = t + config.cooldown
                return config.twoFingerDoubleTap
            } else {
                lastTwoFingerTapAt = t
                lastTapCentroidX = cx
                lastTapCentroidY = cy
                return nil
            }
        }
        return nil
    }

    // MARK: Two-finger vertical swipe

    private func updateTwoFingerVerticalSwipe(_ touches: [TouchSample], at t: TimeInterval) -> BrowserGestureAction? {
        guard config.twoFingerSwipeUp != .none || config.twoFingerSwipeDown != .none else {
            twoSwipeActive = false
            isTwoFingerVerticalSwiping = false
            return nil
        }

        guard touches.count == 2 else {
            if twoSwipeActive {
                twoSwipeActive = false
                twoSwipeFired = false
                isTwoFingerVerticalSwiping = false
            }
            return nil
        }

        let t0 = touches[0], t1 = touches[1]
        let matchedDirect = twoSwipeActive && t0.id == swipeID0 && t1.id == swipeID1
        let matchedSwapped = twoSwipeActive && t0.id == swipeID1 && t1.id == swipeID0
        if !matchedDirect && !matchedSwapped {
            twoSwipeActive = true
            twoSwipeStartTime = t
            swipeID0 = t0.id; swipeOrig0X = t0.x; swipeOrig0Y = t0.y
            swipeID1 = t1.id; swipeOrig1X = t1.x; swipeOrig1Y = t1.y
            twoSwipeFired = buttonIsDown
            isTwoFingerVerticalSwiping = false
            return nil
        }

        let dx0: Double, dy0: Double, dx1: Double, dy1: Double
        if matchedDirect {
            dx0 = t0.x - swipeOrig0X; dy0 = t0.y - swipeOrig0Y
            dx1 = t1.x - swipeOrig1X; dy1 = t1.y - swipeOrig1Y
        } else {
            dx0 = t0.x - swipeOrig1X; dy0 = t0.y - swipeOrig1Y
            dx1 = t1.x - swipeOrig0X; dy1 = t1.y - swipeOrig0Y
        }

        // BOTH fingers must move in the same vertical direction — a resting finger nudged
        // slightly (~0.02-0.03) while the other finger flicks (0.25) has low symmetry (< 0.25)
        // and stays a normal scroll, while real two-finger swipes (accounting for index/middle
        // finger length differences) trigger reliably.
        let sameVerticalDir = (dy0 > 0 && dy1 > 0) || (dy0 < 0 && dy1 < 0)
        let absY0 = abs(dy0), absY1 = abs(dy1)
        let minVert = min(absY0, absY1)
        let maxVert = max(absY0, absY1)
        let symmetric = maxVert > 0 && minVert >= maxVert * 0.28
        let avgDx = (dx0 + dx1) * 0.5
        let avgDy = (dy0 + dy1) * 0.5
        let verticallyDominant = abs(avgDy) >= abs(avgDx) * 1.15

        isTwoFingerVerticalSwiping = sameVerticalDir && symmetric && minVert >= 0.035 && verticallyDominant && !buttonIsDown

        guard !twoSwipeFired, !buttonIsDown, t >= cooldownUntil,
              (t - twoSwipeStartTime) <= config.twoFingerSwipeMaxDuration else { return nil }

        guard sameVerticalDir, symmetric, minVert >= 0.038,
              abs(avgDy) >= config.twoFingerSwipeThreshold,
              verticallyDominant else { return nil }

        twoSwipeFired = true
        cooldownUntil = t + config.cooldown

        let towardFront = config.frontIsHighY ? (avgDy > 0) : (avgDy < 0)
        let action = towardFront ? config.twoFingerSwipeUp : config.twoFingerSwipeDown
        return action == .none ? nil : action
    }
}
