import Foundation
import Observation
import PartyBoxCore
import PartyNet

/// Touch survives passive presentation changes. The settings view can keep
/// sampling through a network reset without sending orientation to the next game.
@MainActor
@Observable
final class PhoneInput {
    struct MotionRetryBackoff {
        static let recoverySampleThreshold = 60
        static let maximumRetryExponent = 4
        static let maximumFailureCount = maximumRetryExponent + 1

        private(set) var failureCount = 0
        private(set) var successfulSampleCount = 0

        mutating func recordFailure() -> Duration {
            successfulSampleCount = 0
            failureCount = min(failureCount + 1, Self.maximumFailureCount)
            return PhoneInput.motionRetryDelay(failureCount: failureCount)
        }

        mutating func recordSuccessfulSample() {
            guard failureCount > 0 else { return }
            successfulSampleCount += 1
            guard successfulSampleCount >= Self.recoverySampleThreshold else { return }
            reset()
        }

        mutating func reset() {
            failureCount = 0
            successfulSampleCount = 0
        }
    }

    struct MotionSampleTolerance {
        static let consecutiveMissingSampleLimit = 3

        private(set) var consecutiveMissingSamples = 0

        mutating func recordMissingSample() -> Bool {
            consecutiveMissingSamples += 1
            return consecutiveMissingSamples >= Self.consecutiveMissingSampleLimit
        }

        mutating func recordSuccessfulSample() {
            consecutiveMissingSamples = 0
        }

        mutating func reset() {
            consecutiveMissingSamples = 0
        }
    }

    private let client: PartyClient
    private let motionSampler: any MotionSampling
    var available: Bool { motionSampler.isAvailable }
    private(set) var canCalibrateMotion = false
    private(set) var motionCalibrationStatus: MotionCalibrationStatus = .initializing
    private(set) var touchGestureGeneration = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var usesMotionSteering = false
    @ObservationIgnored private var requestsMotion = false
    @ObservationIgnored private var motionNeutralProjectionX: Float = 0
    @ObservationIgnored private var motionNeutralProjectionY: Float = 0
    @ObservationIgnored private var motionCaptureGeneration: UUID?
    @ObservationIgnored private var motionRetryTask: Task<Void, Never>?
    @ObservationIgnored private var motionRetryBackoff = MotionRetryBackoff()
    @ObservationIgnored private var motionSampleTolerance = MotionSampleTolerance()
    @ObservationIgnored private(set) var latestMotionOrientation: OrientationQuaternion?
    @ObservationIgnored private var isMotionSettingsVisible = false
    @ObservationIgnored private var isPublishingMotionInput = false

    init(client: PartyClient, sampler: any MotionSampling) {
        self.client = client
        self.motionSampler = sampler
    }

    func update(active: Bool, steering: Bool, requested: Bool, neutralX: Float, neutralY: Float) {
        self.active = active
        usesMotionSteering = steering
        requestsMotion = requested
        motionNeutralProjectionX = neutralX
        motionNeutralProjectionY = neutralY
        updateMotionCapture()
    }

    func settingsPresented(_ presented: Bool) {
        if presented { isMotionSettingsVisible = true }
        else { resetMotionSettingsPresentation() }
        updateMotionCalibrationStatus()
    }

    func resetTouch(keepButtons: Bool) {
        touchGestureGeneration &+= 1
        if keepButtons { client.setAxes(axisX: 0, axisY: 0) }
        else { client.setInput(axisX: 0, axisY: 0, buttons: []) }
    }

    func resetSession(keepCapture: Bool) {
        resetTouch(keepButtons: false)
        if !keepCapture {
            active = false
            stopMotionCapture()
            return
        }
        motionSampleTolerance.reset()
        latestMotionOrientation = nil
        canCalibrateMotion = false
        stopPublishingMotionInput()
        updateMotionCalibrationStatus()
    }

    private func updateMotionCapture() {
        if !usesMotionSteering { stopPublishingMotionInput() }
        let shouldRun = active && (requestsMotion || isMotionSettingsVisible) && motionSampler.isAvailable
        guard shouldRun else {
            stopMotionCapture()
            return
        }
        guard !motionSampler.isActive else { return }
        guard motionRetryTask == nil else { return }
        let generation = UUID()
        motionCaptureGeneration = generation
        motionSampler.start { [weak self] sample in
            guard let self, self.motionCaptureGeneration == generation else { return }
            switch sample {
            case .failure:
                self.handleMotionCaptureFailure(generation: generation)
            case .missing:
                if self.motionSampleTolerance.recordMissingSample() {
                    self.handleMotionCaptureFailure(generation: generation)
                }
            case .orientation(let sampledOrientation):
                guard let orientation = sampledOrientation.normalized else {
                    if self.motionSampleTolerance.recordMissingSample() {
                        self.handleMotionCaptureFailure(generation: generation)
                    }
                    return
                }
                self.motionSampleTolerance.recordSuccessfulSample()
                self.motionRetryBackoff.recordSuccessfulSample()
                if self.isMotionSettingsVisible {
                    self.latestMotionOrientation = orientation
                    if !self.canCalibrateMotion {
                        self.canCalibrateMotion = true
                        self.motionCalibrationStatus = .ready
                    }
                }
                guard self.usesMotionSteering else { return }
                let axes = orientation.tiltAxes(
                    horizontalNeutral: self.motionNeutralProjectionX,
                    verticalNeutral: self.motionNeutralProjectionY
                )
                self.client.setAxes(
                    axisX: axes.horizontal,
                    axisY: axes.vertical
                )
                self.client.setOrientation(orientation)
                self.isPublishingMotionInput = true
            }
        }
    }

    private func stopMotionCapture() {
        motionCaptureGeneration = nil
        motionRetryTask?.cancel()
        motionRetryTask = nil
        motionRetryBackoff.reset()
        motionSampleTolerance.reset()
        if motionSampler.isActive { motionSampler.stop() }
        latestMotionOrientation = nil
        canCalibrateMotion = false
        stopPublishingMotionInput()
        updateMotionCalibrationStatus()
    }

    private func stopPublishingMotionInput() {
        if isPublishingMotionInput {
            client.setAxes(axisX: 0, axisY: 0)
            isPublishingMotionInput = false
        }
        client.setOrientation(.identity, available: false)
    }

    private func resetMotionSettingsPresentation() {
        isMotionSettingsVisible = false
        latestMotionOrientation = nil
        canCalibrateMotion = false
        motionCalibrationStatus = .initializing
    }

    private func updateMotionCalibrationStatus() {
        guard isMotionSettingsVisible else {
            motionCalibrationStatus = .initializing
            return
        }
        guard motionSampler.isAvailable else {
            motionCalibrationStatus = .unavailable
            return
        }
        if motionRetryTask != nil {
            motionCalibrationStatus = .retrying
        } else if canCalibrateMotion {
            motionCalibrationStatus = .ready
        } else {
            motionCalibrationStatus = .initializing
        }
    }

    private func handleMotionCaptureFailure(generation: UUID) {
        guard motionCaptureGeneration == generation else { return }
        motionCaptureGeneration = nil
        motionSampleTolerance.reset()
        if motionSampler.isActive { motionSampler.stop() }
        latestMotionOrientation = nil
        canCalibrateMotion = false
        stopPublishingMotionInput()
        guard motionRetryTask == nil else { return }
        let delay = motionRetryBackoff.recordFailure()
        motionRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.motionRetryTask = nil
            self.updateMotionCalibrationStatus()
            self.updateMotionCapture()
        }
        updateMotionCalibrationStatus()
    }

    static func motionRetryDelay(failureCount: Int) -> Duration {
        let exponent = min(max(failureCount - 1, 0), MotionRetryBackoff.maximumRetryExponent)
        return .seconds(1 << exponent)
    }
}
