import Foundation

/// What onboarding can find connected. A trackpad is never one of them.
public enum DeviceKind: String, CaseIterable, Sendable {
    case magicMouse
}

public enum OnboardingStep: String, CaseIterable, Sendable {
    case devices, detect, permission, preset, tryIt, done
}

/// The onboarding steps for what is connected.
public enum OnboardingRoute {
    public static func steps(for kinds: Set<DeviceKind>) -> [OnboardingStep] {
        var steps: [OnboardingStep] = [.devices, .detect, .permission]
        if kinds.contains(.magicMouse) { steps += [.preset, .tryIt] }
        return steps + [.done]
    }
}
