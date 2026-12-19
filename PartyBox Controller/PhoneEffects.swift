import Foundation
import Observation
import PartyBoxCore
import UIKit

@MainActor
@Observable
final class PhoneEffects {
    struct DeviceCueDeliveryPolicy: Equatable {
        let playsHaptic: Bool
        let presentsColor: Bool
    }

    private(set) var currentDeviceCue: DeviceCue?
    @ObservationIgnored private var deviceCueTask: Task<Void, Never>?

    func reset() {
        currentDeviceCue = nil
        deviceCueTask?.cancel()
        deviceCueTask = nil
    }

    func play(_ pattern: HapticPattern, enabled: Bool) {
        guard enabled else { return }
        switch pattern {
        case .lightImpact: UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.65)
        case .heavyImpact: UIImpactFeedbackGenerator(style: .heavy).impactOccurred(intensity: 1)
        case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    func show(_ cue: DeviceCue, disabled: Bool, deviceEffectsEnabled: Bool, hapticsEnabled: Bool) {
        let policy = Self.deviceCueDeliveryPolicy(
            effectsGloballyDisabled: disabled,
            deviceEffectsEnabled: deviceEffectsEnabled,
            hapticsEnabled: hapticsEnabled,
            containsHaptic: cue.haptic != nil
        )
        if policy.playsHaptic, let haptic = cue.haptic { play(haptic, enabled: true) }
        guard policy.presentsColor else { return }
        currentDeviceCue = cue
        deviceCueTask?.cancel()
        deviceCueTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(cue.durationMilliseconds))
            guard !Task.isCancelled, self?.currentDeviceCue?.id == cue.id else { return }
            self?.currentDeviceCue = nil
            self?.deviceCueTask = nil
        }
    }

    static func deviceCueDeliveryPolicy(
        effectsGloballyDisabled: Bool,
        deviceEffectsEnabled: Bool,
        hapticsEnabled: Bool,
        containsHaptic: Bool
    ) -> DeviceCueDeliveryPolicy {
        DeviceCueDeliveryPolicy(
            playsHaptic: !effectsGloballyDisabled && hapticsEnabled && containsHaptic,
            presentsColor: !effectsGloballyDisabled && deviceEffectsEnabled
        )
    }
}
