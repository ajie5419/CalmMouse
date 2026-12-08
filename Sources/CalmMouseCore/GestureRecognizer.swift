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

    // Tunables
    public var twoFingerTapMaxDuration: TimeInterval = 0.32
    public var twoFingerTapMaxMovement: Double = 0.10
    public var twoFingerDoubleTapWindow: TimeInterval = 0.50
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
    private var cooldownUntil: TimeInterval = -.infinity

    // Two-finger tap tracking
    private var twoActive = false
    private var twoStartTime: TimeInterval = 0
    private var twoOrigins: [Int: (x: Double, y: Double)] = [:]
    private var twoInvalidated = false
    private var lastTwoFingerTapAt: TimeInterval = -.infinity

    // Two-finger vertical swipe tracking (per-finger origins so a resting finger + 1 scrolling
    // finger is never mistaken for a two-finger swipe).
    private var twoSwipeActive = false
    private var twoSwipeStartTime: TimeInterval = 0
    private var twoSwipeOrigins: [Int: (x: Double, y: Double)] = [:]
    private var twoSwipeFired = false
    /// True only while BOTH fingers are actively moving vertically together in the same direction.
    public private(set) var isTwoFingerVerticalSwiping = false

    public init(config: GestureConfig = GestureConfig()) {
        self.config = config
    }

    public func physicalButton(isDown: Bool, at t: TimeInterval) {
        buttonIsDown = isDown
        if isDown {
            twoInvalidated = true
            twoSwipeFired = true
        } else {
            lastButtonUp = t
        }
    }

    public func reset() {
        buttonIsDown = false
        twoActive = false
        twoOrigins.removeAll()
        twoInvalidated = false
        lastTwoFingerTapAt = -.infinity
        twoSwipeActive = false
        twoSwipeOrigins.removeAll()
        twoSwipeFired = false
        isTwoFingerVerticalSwiping = false
    }

    @discardableResult
    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> [BrowserGestureAction] {
        guard config.hasAnyAction else {
            if twoActive || twoSwipeActive { reset() }
            return []
        }
        if touches.isEmpty && !twoActive && !twoSwipeActive {
            return []
        }

        let swipeAction = updateTwoFingerVerticalSwipe(touches, at: t)
        if swipeAction != nil { twoInvalidated = true }
        let tapAction = updateTwoFingerDoubleTap(touches, at: t)
        if swipeAction == nil && tapAction == nil { return [] }
        var actions: [BrowserGestureAction] = []
        if let swipeAction { actions.append(swipeAction) }
        if let tapAction { actions.append(tapAction) }
        return actions
    }

    // MARK: Two-finger double-tap

    private func updateTwoFingerDoubleTap(_ touches: [TouchSample], at t: TimeInterval) -> BrowserGestureAction? {
        guard config.twoFingerDoubleTap != .none else {
            twoActive = false
            twoOrigins.removeAll()
            return nil
        }

        if !twoActive {
            guard touches.count == 2, !buttonIsDown, t >= cooldownUntil,
                  t - lastButtonUp >= 0.2 else { return nil }
            twoActive = true
            twoStartTime = t
            twoInvalidated = false
            twoOrigins = Dictionary(uniqueKeysWithValues: touches.map { ($0.id, ($0.x, $0.y)) })
            return nil
        }

        if buttonIsDown || touches.count > 2 || (t - twoStartTime) > config.twoFingerTapMaxDuration {
            twoInvalidated = true
        }

        var remainingCount = 0
        for touch in touches {
            if let origin = twoOrigins[touch.id] {
                remainingCount += 1
                let dx = touch.x - origin.x
                let dy = touch.y - origin.y
                if dx * dx + dy * dy > config.twoFingerTapMaxMovement * config.twoFingerTapMaxMovement {
                    twoInvalidated = true
                }
            }
        }

        if remainingCount == 0 {
            let valid = !twoInvalidated
                && !buttonIsDown
                && (t - twoStartTime) <= config.twoFingerTapMaxDuration
                && t >= cooldownUntil
            twoActive = false
            twoOrigins.removeAll()
            twoInvalidated = false
            guard valid else { return nil }

            if t - lastTwoFingerTapAt <= config.twoFingerDoubleTapWindow {
                lastTwoFingerTapAt = -.infinity
                cooldownUntil = t + config.cooldown
                return config.twoFingerDoubleTap
            } else {
                lastTwoFingerTapAt = t
                return nil
            }
        }
        return nil
    }

    // MARK: Two-finger vertical swipe

    private func updateTwoFingerVerticalSwipe(_ touches: [TouchSample], at t: TimeInterval) -> BrowserGestureAction? {
        guard config.twoFingerSwipeUp != .none || config.twoFingerSwipeDown != .none else {
            twoSwipeActive = false
            twoSwipeOrigins.removeAll()
            isTwoFingerVerticalSwiping = false
            return nil
        }

        guard touches.count == 2 else {
            if twoSwipeActive {
                twoSwipeActive = false
                twoSwipeOrigins.removeAll(keepingCapacity: true)
                twoSwipeFired = false
                isTwoFingerVerticalSwiping = false
            }
            return nil
        }

        let t0 = touches[0], t1 = touches[1]
        if !twoSwipeActive || twoSwipeOrigins[t0.id] == nil || twoSwipeOrigins[t1.id] == nil {
            twoSwipeActive = true
            twoSwipeStartTime = t
            twoSwipeOrigins = [t0.id: (t0.x, t0.y), t1.id: (t1.x, t1.y)]
            twoSwipeFired = buttonIsDown
            isTwoFingerVerticalSwiping = false
            return nil
        }

        guard let o0 = twoSwipeOrigins[t0.id], let o1 = twoSwipeOrigins[t1.id] else { return nil }
        let dx0 = t0.x - o0.x, dy0 = t0.y - o0.y
        let dx1 = t1.x - o1.x, dy1 = t1.y - o1.y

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
