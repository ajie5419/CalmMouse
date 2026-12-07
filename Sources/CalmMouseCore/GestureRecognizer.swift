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
    public var twoFingerSwipeThreshold: Double = 0.18
    public var twoFingerSwipeMaxDuration: TimeInterval = 0.50
    public var cooldown: TimeInterval = 0.40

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

    // Two-finger vertical swipe tracking
    private var twoSwipeActive = false
    private var twoSwipeStartTime: TimeInterval = 0
    private var twoSwipeStartCentroid: (x: Double, y: Double) = (0, 0)
    private var twoSwipeFired = false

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
        twoSwipeFired = false
    }

    @discardableResult
    public func handleFrame(_ touches: [TouchSample], at t: TimeInterval) -> [BrowserGestureAction] {
        guard config.hasAnyAction else {
            reset()
            return []
        }

        var actions: [BrowserGestureAction] = []
        if let swipeAction = updateTwoFingerVerticalSwipe(touches, at: t) {
            twoInvalidated = true
            actions.append(swipeAction)
        }
        if let tapAction = updateTwoFingerDoubleTap(touches, at: t) {
            actions.append(tapAction)
        }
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

        for touch in touches {
            if let origin = twoOrigins[touch.id] {
                let dist = hypot(touch.x - origin.x, touch.y - origin.y)
                if dist > config.twoFingerTapMaxMovement {
                    twoInvalidated = true
                }
            }
        }

        let remaining = touches.filter { twoOrigins[$0.id] != nil }
        if remaining.isEmpty {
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
            return nil
        }

        guard touches.count == 2 else {
            twoSwipeActive = false
            twoSwipeFired = false
            return nil
        }

        let cx = (touches[0].x + touches[1].x) * 0.5
        let cy = (touches[0].y + touches[1].y) * 0.5

        if !twoSwipeActive {
            twoSwipeActive = true
            twoSwipeStartTime = t
            twoSwipeStartCentroid = (cx, cy)
            twoSwipeFired = buttonIsDown
            return nil
        }

        guard !twoSwipeFired, !buttonIsDown, t >= cooldownUntil,
              (t - twoSwipeStartTime) <= config.twoFingerSwipeMaxDuration else { return nil }

        let dx = cx - twoSwipeStartCentroid.x
        let dy = cy - twoSwipeStartCentroid.y
        // Strict vertical dominance so macOS's native horizontal two-finger Space swipe never misfires.
        guard abs(dy) >= config.twoFingerSwipeThreshold, abs(dy) >= abs(dx) * 1.35 else { return nil }

        twoSwipeFired = true
        cooldownUntil = t + config.cooldown

        let towardFront = config.frontIsHighY ? (dy > 0) : (dy < 0)
        let action = towardFront ? config.twoFingerSwipeUp : config.twoFingerSwipeDown
        return action == .none ? nil : action
    }
}
