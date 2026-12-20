import CoreMotion
import Foundation
import Observation
import OSLog
import PartyBoxCore
import PartyNet
import UIKit

enum MotionSample: Sendable {
    case orientation(OrientationQuaternion)
    case missing
    case failure
}

enum MotionCalibrationStatus: Equatable {
    case unavailable
    case initializing
    case retrying
    case ready
}

enum SteeringSource: Hashable {
    case touch
    case motion
}

@MainActor
protocol MotionSampling: AnyObject {
    var isAvailable: Bool { get }
    var isActive: Bool { get }
    func start(_ handler: @escaping @MainActor (MotionSample) -> Void)
    func stop()
}

@MainActor
private final class CoreMotionSampler: MotionSampling {
    private let manager = CMMotionManager()

    var isAvailable: Bool { manager.isDeviceMotionAvailable }
    var isActive: Bool { manager.isDeviceMotionActive }

    func start(_ handler: @escaping @MainActor (MotionSample) -> Void) {
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { motion, error in
            MainActor.assumeIsolated {
                if error != nil {
                    handler(.failure)
                } else if let quaternion = motion?.attitude.quaternion {
                    handler(.orientation(.init(
                        x: Float(quaternion.x),
                        y: Float(quaternion.y),
                        z: Float(quaternion.z),
                        w: Float(quaternion.w)
                    )))
                } else {
                    handler(.missing)
                }
            }
        }
    }

    func stop() {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
    }
}

@MainActor
@Observable
final class ControllerCoordinator {
    struct MotionRetryBackoff {
        static let recoverySampleThreshold = 60
        static let maximumRetryExponent = 4
        static let maximumFailureCount = maximumRetryExponent + 1

        private(set) var failureCount = 0
        private(set) var successfulSampleCount = 0

        mutating func recordFailure() -> Duration {
            successfulSampleCount = 0
            failureCount = min(failureCount + 1, Self.maximumFailureCount)
            return ControllerCoordinator.motionRetryDelay(failureCount: failureCount)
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

    struct DeviceCueDeliveryPolicy: Equatable {
        let playsHaptic: Bool
        let presentsColor: Bool
    }

    private enum SessionMotionResetPolicy: Equatable {
        case stop
        case preserveSettingsCapture
    }

    nonisolated struct DiagnosticsReport: Codable, Sendable {
        let generatedAt: Date
        let role: String
        let protocolVersion: UInt16
        let connectionState: String
        let layout: String
        let rttMilliseconds: Double?
        let inputFramesSent: UInt64
        let motionEnabled: Bool
        let effectsEnabled: Bool
        let savedMatches: Int
        let savedCups: Int
        let historyPersistenceHealthy: Bool
    }

    typealias DiagnosticsExporter = @Sendable (DiagnosticsReport) async throws -> DiagnosticsExport

    private enum MotionCalibrationDefaults {
        static let projectionX = "partybox.motionNeutralProjectionX"
        static let projectionY = "partybox.motionNeutralProjectionY"
        static let legacyAxisX = "partybox.motionNeutralAxisX"
        static let legacyAxisY = "partybox.motionNeutralAxisY"
        static let projectionVersion = "partybox.motionNeutralProjectionVersion"
        static let currentProjectionVersion = 2
    }

    let client: PartyClient
    let configuration: ControllerLaunchConfiguration
    private static let defaultDisplayName = "Player"
    var displayNameDraft: String
    private(set) var savedDisplayName: String
    private(set) var discoveryHelpVisible = false
    private(set) var roster: [PlayerInfo] = []
    private(set) var layout: PartyBoxCore.ControllerLayout = .lobby(.waiting) {
        didSet {
            if case .game(let envelope) = layout {
                controllerScreen = envelope.validatedControllerScreen
            } else {
                controllerScreen = nil
            }
        }
    }
    private(set) var controllerScreen: ControllerScreen?
    private(set) var personalHistory: [PersonalMatchRecord] = []
    private(set) var personalCupHistory: [PersonalCupRecord] = []
    private(set) var matchHistoryPersistenceError: String?
    private(set) var cupHistoryPersistenceError: String?
    var historyPersistenceError: String? {
        let failures = [matchHistoryPersistenceError, cupHistoryPersistenceError].compactMap { $0 }
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    private(set) var currentDeviceCue: DeviceCue?
    var motionControlEnabled: Bool {
        didSet {
            guard oldValue != motionControlEnabled else { return }
            defaults.set(motionControlEnabled, forKey: "partybox.motionControlEnabled")
            if canUseMotionSteering { resetTouchGestures() }
            updateMotionCapture()
        }
    }
    var steeringSource: SteeringSource {
        get { motionControlEnabled ? .motion : .touch }
        set { motionControlEnabled = newValue == .motion }
    }
    var canUseMotionSteering: Bool {
        motionSampler.isAvailable && requestedInputs.contains(.orientation)
            && controllerScreen?.components.contains {
                if case .axisSurface = $0 { true } else { false }
            } == true
    }
    var usesMotionSteering: Bool { motionControlEnabled && canUseMotionSteering }
    private(set) var touchGestureGeneration = 0
    /// Swipe (trackpad) touch style: arrow pads become swipe pads and drag
    /// surfaces move relatively instead of jumping to the finger.
    var swipeControlsEnabled: Bool {
        didSet {
            guard oldValue != swipeControlsEnabled else { return }
            defaults.set(swipeControlsEnabled, forKey: "partybox.swipeControlsEnabled")
            if !usesMotionSteering { resetTouchGestures() }
        }
    }
    var deviceEffectsEnabled: Bool {
        didSet {
            defaults.set(deviceEffectsEnabled, forKey: "partybox.deviceEffectsEnabled")
            if !deviceEffectsEnabled {
                currentDeviceCue = nil
                deviceCueTask?.cancel()
                deviceCueTask = nil
            }
        }
    }
    var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: "partybox.hapticsEnabled") }
    }

    var personalStatistics: HistoryStatistics { HistoryAggregation.personal(personalHistory) }
    var soloStatistics: HistoryStatistics { HistoryAggregation.solo(personalHistory) }
    var cupStatistics: CupStatistics { HistoryAggregation.cups(personalCupHistory) }
    var currentPlayer: PlayerInfo? {
        guard let welcomedPlayer = client.player else { return nil }
        return roster.first(where: { $0.id == welcomedPlayer.id }) ?? welcomedPlayer
    }
    private(set) var motionNeutralProjectionX: Float
    private(set) var motionNeutralProjectionY: Float
    private(set) var canCalibrateMotion = false
    private(set) var motionCalibrationStatus: MotionCalibrationStatus = .initializing

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let historyStore: JSONRecordStore<PersonalMatchRecord>
    @ObservationIgnored private let cupHistoryStore: JSONRecordStore<PersonalCupRecord>
    @ObservationIgnored private let historyQueue = PersonalHistoryQueue()
    @ObservationIgnored private let motionSampler: any MotionSampling
    @ObservationIgnored private let diagnosticsExporter: DiagnosticsExporter
    @ObservationIgnored private let logger = Logger(subsystem: "PartyBoxController", category: "ControllerCoordinator")
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var eventGeneration: UUID?
    @ObservationIgnored private var discoveryHelpTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryHelpGeneration: UUID?
    @ObservationIgnored private var stopOperation: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var motionCaptureGeneration: UUID?
    @ObservationIgnored private var motionRetryTask: Task<Void, Never>?
    @ObservationIgnored private var motionRetryBackoff = MotionRetryBackoff()
    @ObservationIgnored private var motionSampleTolerance = MotionSampleTolerance()
    @ObservationIgnored private var latestMotionOrientation: OrientationQuaternion?
    @ObservationIgnored private var isMotionSettingsVisible = false
    @ObservationIgnored private var isPublishingMotionInput = false
    @ObservationIgnored private var deviceCueTask: Task<Void, Never>?
    @ObservationIgnored private var lifecycleGeneration: UUID?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isSceneActive = true
#if DEBUG
    @ObservationIgnored var writeCheckpointForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored private var startLoadCheckpointForTesting: (@MainActor () async -> Void)?
#endif

    init(
        defaults: UserDefaults? = nil,
        configuration suppliedConfiguration: ControllerLaunchConfiguration? = nil,
        historyFileURL: URL? = nil,
        motionSampler: (any MotionSampling)? = nil,
        diagnosticsExporter: DiagnosticsExporter? = nil
    ) {
        let configuration = suppliedConfiguration ?? .current
        self.configuration = configuration
        let defaults = defaults
            ?? configuration.defaultsSuite.flatMap(UserDefaults.init(suiteName:))
            ?? .standard
        self.defaults = defaults
        self.motionSampler = motionSampler ?? CoreMotionSampler()
        if let diagnosticsExporter {
            self.diagnosticsExporter = diagnosticsExporter
        } else if configuration.failDiagnosticsExport {
            self.diagnosticsExporter = { _ in throw CocoaError(.fileWriteNoPermission) }
        } else {
            self.diagnosticsExporter = { report in
                try await RedactedDiagnosticsExporter.write(report, role: .controller)
            }
        }
        Self.resetLegacyMotionCalibration(in: defaults)
        Self.migrateMotionCalibrationProjection(in: defaults)
        motionControlEnabled = defaults.bool(forKey: "partybox.motionControlEnabled")
        swipeControlsEnabled = defaults.bool(forKey: "partybox.swipeControlsEnabled")
        deviceEffectsEnabled = defaults.object(forKey: "partybox.deviceEffectsEnabled") as? Bool ?? true
        hapticsEnabled = defaults.object(forKey: "partybox.hapticsEnabled") as? Bool ?? true
        motionNeutralProjectionX = Float(defaults.double(forKey: MotionCalibrationDefaults.projectionX))
        motionNeutralProjectionY = Float(defaults.double(forKey: MotionCalibrationDefaults.projectionY))
        let controllerID: ControllerID
        if let configured = configuration.controllerID {
            controllerID = ControllerID(rawValue: configured)
            defaults.set(configured.uuidString, forKey: "partybox.controllerID")
        } else if let stored = defaults.string(forKey: "partybox.controllerID"), let uuid = UUID(uuidString: stored) {
            controllerID = ControllerID(rawValue: uuid)
        } else {
            controllerID = ControllerID()
            defaults.set(controllerID.rawValue.uuidString, forKey: "partybox.controllerID")
        }
        let name = DisplayName.sanitized(
            configuration.displayName ?? defaults.string(forKey: "partybox.displayName") ?? Self.defaultDisplayName,
            fallback: Self.defaultDisplayName
        )
        displayNameDraft = Self.editableName(name)
        savedDisplayName = name
        let preferredMark: PlayerMark
        if let rawMark = defaults.string(forKey: "partybox.preferredMark"),
           let storedMark = PlayerMark(rawValue: rawMark) {
            preferredMark = storedMark
        } else {
            preferredMark = PlayerMark.defaultMark(for: controllerID)
            defaults.set(preferredMark.rawValue, forKey: "partybox.preferredMark")
        }
        client = PartyClient(
            controllerID: controllerID,
            displayName: name,
            preferredMark: preferredMark,
            bonjourServiceType: PartyBoxNetwork.serviceType
        )
        let defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PartyBox Controller", isDirectory: true)
            .appendingPathComponent("history-\(controllerID.rawValue.uuidString)-v1.json")
        let resolvedHistoryURL = historyFileURL ?? defaultURL
        historyStore = JSONRecordStore(fileURL: configuration.isUITesting ? nil : resolvedHistoryURL)
        let cupURL = resolvedHistoryURL?.deletingLastPathComponent()
            .appendingPathComponent("cups-\(controllerID.rawValue.uuidString)-v1.json")
        cupHistoryStore = JSONRecordStore(fileURL: configuration.isUITesting ? nil : cupURL)
#if DEBUG
        if let scenario = configuration.scenario { applyFixture(scenario: scenario) }
#endif
    }

    func start() async {
        if let operation = stopOperation {
            await operation.task.value
            if stopOperation?.id == operation.id { stopOperation = nil }
        }
        guard !isStarted else { return }
        let generation = UUID()
        lifecycleGeneration = generation
        isStarted = true
        await historyQueue.submit { [self] in await loadPersonalHistory(generation: generation) }.value
        guard isStarted, lifecycleGeneration == generation else { return }
        // Accept results before the bounded presentation stream can drop them or retire.
        // The receipt handler stays installed across consumer replacements.
        client.onApplicationReceived = { [weak self] in self?.acceptPersonalResult($0) }
        startEventTask()
#if DEBUG
        if let scenario = configuration.scenario {
            applyFixture(scenario: scenario)
            setIdleTimer(connected: isConnected)
            updateMotionCapture()
            return
        }
        if let hostAddressError = configuration.hostAddressError {
            client.configureFixture(state: .disconnected(hostAddressError.localizedDescription))
            return
        }
#endif
        await client.startBrowsing()
        guard isStarted, lifecycleGeneration == generation else { return }
#if DEBUG
        if let address = configuration.hostAddress,
           let host = try? DiscoveredHost(host: address.host, port: address.port, name: "UI Test Host") {
            client.insertTestingHost(host)
        }
#endif
        armDiscoveryHelp(resetVisibility: true)
    }

    func stop() async {
        if let operation = stopOperation {
            await operation.task.value
            return
        }
        isStarted = false
        lifecycleGeneration = nil
        client.onApplicationReceived = nil
        eventGeneration = nil
        discoveryHelpTask?.cancel()
        discoveryHelpTask = nil
        discoveryHelpGeneration = nil
        eventTask?.cancel()
        eventTask = nil
        discoveryHelpVisible = false
        resetMotionSettingsPresentation()
        resetSessionPresentation(motionPolicy: .stop)
        deviceCueTask?.cancel()
        deviceCueTask = nil
        setIdleTimer(connected: false)
        let id = UUID()
        let task = Task { [client] in await client.stop() }
        stopOperation = (id, task)
        await task.value
        if stopOperation?.id == id { stopOperation = nil }
    }

    func connect(to host: DiscoveredHost) async {
        discoveryHelpTask?.cancel()
        discoveryHelpTask = nil
        discoveryHelpGeneration = nil
        discoveryHelpVisible = false
        resetSessionPresentation(motionPolicy: .stop)
        if displayNameDraft != Self.editableName(savedDisplayName) {
            await saveDisplayName()
        }
        await client.connect(to: host)
        setIdleTimer(connected: isConnected)
        updateMotionCapture()
    }

    func saveDisplayName() async {
        let name = DisplayName.sanitized(displayNameDraft, fallback: Self.defaultDisplayName)
        displayNameDraft = Self.editableName(name)
        defaults.set(name, forKey: "partybox.displayName")
        savedDisplayName = name
        await client.rename(to: name)
    }

    private static func editableName(_ name: String) -> String {
        name == defaultDisplayName ? "" : name
    }

    func returnToPicker() async {
        resetSessionPresentation(motionPolicy: .stop)
        await client.disconnect()
        guard isStarted else { return }
        await client.startBrowsing()
        guard isStarted else { return }
        armDiscoveryHelp(resetVisibility: true)
        setIdleTimer(connected: false)
    }

    func retryDiscovery() async {
        guard isStarted else { return }
        await client.restartBrowsing()
        guard isStarted else { return }
        armDiscoveryHelp(resetVisibility: true)
    }

    func sendMenu(_ action: PartyBoxCore.MenuAction) async { await send(.menu(action)) }

    func selectMark(_ mark: PlayerMark) async {
        defaults.set(mark.rawValue, forKey: "partybox.preferredMark")
        client.setPreferredMark(mark)
        await send(.lobby(.selectMark(mark)))
    }

    func setBotFillTarget(_ target: Int) async {
        await send(.lobby(.setBotFillTarget(target)))
    }

    func sendGameAction(id: String, value: ControllerActionValue, gameID: String) async {
        await sendGameAction(.init(id: id, value: value), gameID: gameID)
    }

    func sendGameAction(_ action: ControllerAction, gameID: String) async {
        await send(.game(.init(gameID: gameID, action: action)))
    }

    func gamePress(id: String, gameID: String) -> ControllerAction {
        let steering: ControllerSteering? = gameID == "bumper-brawl" && id == "bumper.dash"
            ? .init(axisX: client.inputAxisX, axisY: client.inputAxisY) : nil
        return .init(id: id, value: .trigger, steering: steering)
    }

    func setTouchAxes(axisX: Float, axisY: Float) {
        guard !usesMotionSteering, isSceneActive else { return }
        client.setAxes(axisX: axisX, axisY: axisY)
    }

    private func resetTouchGestures() {
        touchGestureGeneration &+= 1
        client.setAxes(axisX: 0, axisY: 0)
    }

    func sendSpectator(_ action: SpectatorAction) async { await send(.spectator(action)) }

    func calibrateMotion() {
        guard canCalibrateMotion, let orientation = latestMotionOrientation else { return }
        motionNeutralProjectionX = orientation.horizontalTiltProjection()
        motionNeutralProjectionY = orientation.verticalTiltProjection()
        defaults.set(Double(motionNeutralProjectionX), forKey: MotionCalibrationDefaults.projectionX)
        defaults.set(Double(motionNeutralProjectionY), forKey: MotionCalibrationDefaults.projectionY)
        defaults.set(
            MotionCalibrationDefaults.currentProjectionVersion,
            forKey: MotionCalibrationDefaults.projectionVersion
        )
        client.setAxes(axisX: 0, axisY: 0)
        play(.success)
    }

    func motionSettingsPresentationChanged(isPresented: Bool) {
        if isPresented { isMotionSettingsVisible = true }
        else { resetMotionSettingsPresentation() }
        updateMotionCapture()
        updateMotionCalibrationStatus()
    }

    func makeRedactedDiagnosticsFile() async throws -> DiagnosticsExport {
        let stateName: String = switch client.state {
        case .browsing: "browsing"
        case .connecting: "connecting"
        case .connected: "connected"
        case .reconnecting: "reconnecting"
        case .rejected: "rejected"
        case .disconnected: "disconnected"
        }
        let layoutName: String = switch layout {
        case .lobby: "lobby"
        case .menu: "menu"
        case .game: "game"
        case .gameOver: "gameOver"
        case .historyNavigation: "history"
        }
        let generatedAt = Date()
        let report = DiagnosticsReport(
            generatedAt: generatedAt,
            role: "controller",
            protocolVersion: PartyNetConstants.protocolVersion,
            connectionState: stateName,
            layout: layoutName,
            rttMilliseconds: client.rttMilliseconds,
            inputFramesSent: client.inputFramesSent,
            motionEnabled: motionControlEnabled,
            effectsEnabled: deviceEffectsEnabled,
            savedMatches: personalHistory.count,
            savedCups: personalCupHistory.count,
            historyPersistenceHealthy: historyPersistenceError == nil
        )
        do {
            return try await diagnosticsExporter(report)
        } catch {
            logger.error("Could not export diagnostics: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    func clearPersonalHistory() async {
        await historyQueue.submit { [self] in await clearSavedHistory() }.value
    }

    private func clearSavedHistory() async {
        do {
            try await historyStore.clear(rememberingRecordIDs: true)
            personalHistory = []
            matchHistoryPersistenceError = nil
        } catch {
            matchHistoryPersistenceError = "Match history could not be cleared: \(error.localizedDescription)"
        }
        do {
            try await cupHistoryStore.clear(rememberingRecordIDs: true)
            personalCupHistory = []
            cupHistoryPersistenceError = nil
        } catch {
            cupHistoryPersistenceError = "Party Cup history could not be cleared: \(error.localizedDescription)"
        }
    }

    func scenePhaseChanged(isActive: Bool) {
        if isSceneActive, !isActive { resetTouchGestures() }
        isSceneActive = isActive
        if isActive { client.reconnectAfterForeground() }
        updateMotionCapture()
    }

    func updateIdleTimer() {
        setIdleTimer(connected: isConnected)
        updateMotionCapture()
    }

    var isConnected: Bool {
        if case .connected = client.state { return true }
        if case .reconnecting = client.state { return true }
        return false
    }

    private func send(_ command: ControllerCommand) async {
        guard let payload = try? PartyBoxWireCodec.encode(command) else { return }
        _ = await client.sendApplication(payload)
    }

    private func setIdleTimer(connected: Bool) { UIApplication.shared.isIdleTimerDisabled = connected }

    private func acceptPersonalResult(_ payload: Data) {
        guard let presentation = try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload) else { return }
        switch presentation {
        case .matchCompleted(let record), .matchDrawn(let record):
            historyQueue.submit { [self] in await savePersonalMatch(record) }
        case .cupCompleted(let record):
            historyQueue.submit { [self] in await savePersonalCup(record) }
        case .roster, .layout, .haptic, .deviceCue:
            break
        }
    }

    private func handle(_ event: ClientEvent) {
        guard isStarted else { return }
        switch event {
        case let .application(payload):
            guard let presentation = try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload) else { return }
            switch presentation {
            case .roster(let players): roster = players
            case .layout(let value):
                if layout != value, layout.isGame || value.isGame {
                    touchGestureGeneration &+= 1
                    client.setInput(axisX: 0, axisY: 0, buttons: [])
                }
                layout = value
                updateMotionCapture()
            case .haptic(let pattern): play(pattern)
            case .deviceCue(let cue): show(cue)
            case .matchCompleted, .matchDrawn, .cupCompleted:
                break // Already accepted in receive order.
            }
        case let .hostsChanged(hosts):
            if hosts.isEmpty {
                if case .browsing = client.state { armDiscoveryHelp() }
            } else {
                discoveryHelpTask?.cancel()
                discoveryHelpTask = nil
                discoveryHelpGeneration = nil
                discoveryHelpVisible = false
            }
        case .sessionReset:
            resetSessionPresentation(motionPolicy: .preserveSettingsCapture)
        }
    }

    private func resetSessionPresentation(motionPolicy: SessionMotionResetPolicy) {
        if motionPolicy == .stop { stopMotionCapture() }
        resetTouchGestures()
        layout = .lobby(.waiting)
        roster = []
        currentDeviceCue = nil
        deviceCueTask?.cancel()
        deviceCueTask = nil
        guard motionPolicy == .preserveSettingsCapture else { return }
        motionSampleTolerance.reset()
        latestMotionOrientation = nil
        canCalibrateMotion = false
        stopPublishingMotionInput()
        updateMotionCalibrationStatus()
        updateMotionCapture()
    }

    private func play(_ pattern: HapticPattern) {
        guard !configuration.disableEffects, hapticsEnabled else { return }
        switch pattern {
        case .lightImpact: UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.65)
        case .heavyImpact: UIImpactFeedbackGenerator(style: .heavy).impactOccurred(intensity: 1)
        case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    private func show(_ cue: DeviceCue) {
        let policy = Self.deviceCueDeliveryPolicy(
            effectsGloballyDisabled: configuration.disableEffects,
            deviceEffectsEnabled: deviceEffectsEnabled,
            hapticsEnabled: hapticsEnabled,
            containsHaptic: cue.haptic != nil
        )
        if policy.playsHaptic, let haptic = cue.haptic { play(haptic) }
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

    private var requestedInputs: RequestedInputs {
        controllerScreen?.requestedInputs ?? []
    }

    private func loadPersonalHistory(generation: UUID) async {
        async let storedMatches = historyStore.all()
        async let storedCups = cupHistoryStore.all()
        let (matches, cups) = await (storedMatches, storedCups)
#if DEBUG
        if let checkpoint = startLoadCheckpointForTesting { await checkpoint() }
#endif
        guard isStarted, lifecycleGeneration == generation else { return }
        personalHistory = matches.sorted { $0.endedAt > $1.endedAt }
        personalCupHistory = cups.sorted { $0.endedAt > $1.endedAt }
    }

    private func savePersonalMatch(_ record: PersonalMatchRecord) async {
#if DEBUG
        if let checkpoint = writeCheckpointForTesting {
            writeCheckpointForTesting = nil
            await checkpoint()
        }
#endif
        let result = await historyStore.append(record)
        guard result.wasInserted else { return }
        if !personalHistory.contains(where: { $0.id == record.id }) {
            let index = personalHistory.firstIndex { $0.endedAt <= record.endedAt } ?? personalHistory.endIndex
            personalHistory.insert(record, at: index)
        }
        if let error = result.persistenceErrorDescription {
            matchHistoryPersistenceError = "This match is available for this session but could not be saved: \(error)"
        } else {
            matchHistoryPersistenceError = nil
        }
    }

    private func savePersonalCup(_ record: PersonalCupRecord) async {
#if DEBUG
        if let checkpoint = writeCheckpointForTesting {
            writeCheckpointForTesting = nil
            await checkpoint()
        }
#endif
        let result = await cupHistoryStore.append(record)
        guard result.wasInserted else { return }
        if !personalCupHistory.contains(where: { $0.id == record.id }) {
            let index = personalCupHistory.firstIndex { $0.endedAt <= record.endedAt } ?? personalCupHistory.endIndex
            personalCupHistory.insert(record, at: index)
        }
        if let error = result.persistenceErrorDescription {
            cupHistoryPersistenceError = "This Party Cup is available now but could not be saved: \(error)"
        } else {
            cupHistoryPersistenceError = nil
        }
    }

    private func updateMotionCapture() {
        let requestsMotion = requestedInputs.contains(.orientation)
        if !usesMotionSteering { stopPublishingMotionInput() }
        let shouldRun = isStarted && isSceneActive && isConnected
            && motionControlEnabled && (requestsMotion || isMotionSettingsVisible)
            && motionSampler.isAvailable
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

    private static func resetLegacyMotionCalibration(in defaults: UserDefaults) {
        let keys = MotionCalibrationDefaults.self
        guard defaults.object(forKey: keys.legacyAxisX) != nil
                || defaults.object(forKey: keys.legacyAxisY) != nil else { return }
        if defaults.object(forKey: keys.projectionX) == nil {
            defaults.set(0.0, forKey: keys.projectionX)
        }
        if defaults.object(forKey: keys.projectionY) == nil {
            defaults.set(0.0, forKey: keys.projectionY)
        }
        defaults.removeObject(forKey: keys.legacyAxisX)
        defaults.removeObject(forKey: keys.legacyAxisY)
    }

    private static func migrateMotionCalibrationProjection(in defaults: UserDefaults) {
        let keys = MotionCalibrationDefaults.self
        let storedVersion = defaults.integer(forKey: keys.projectionVersion)
        guard storedVersion < keys.currentProjectionVersion else { return }
        if storedVersion < 2, defaults.object(forKey: keys.projectionY) != nil {
            defaults.set(-defaults.double(forKey: keys.projectionY), forKey: keys.projectionY)
        }
        defaults.set(keys.currentProjectionVersion, forKey: keys.projectionVersion)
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

    private func startEventTask() {
        let generation = UUID()
        eventGeneration = generation
        let stream = client.eventStream { [weak self] in
            Task { @MainActor [weak self] in self?.restartEventTaskIfNeeded(generation: generation, cancelConsumer: true) }
        }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                guard self.eventGeneration == generation else { return }
                self.handle(event)
            }
            self?.restartEventTaskIfNeeded(generation: generation, cancelConsumer: false)
        }
    }

    private func restartEventTaskIfNeeded(generation: UUID, cancelConsumer: Bool) {
        guard isStarted, eventGeneration == generation else { return }
        eventGeneration = nil
        let consumer = eventTask
        eventTask = nil
        if cancelConsumer { consumer?.cancel() }
        startEventTask()
    }

    private func armDiscoveryHelp(resetVisibility: Bool = false) {
        if resetVisibility {
            discoveryHelpTask?.cancel()
            discoveryHelpTask = nil
            discoveryHelpGeneration = nil
            discoveryHelpVisible = false
        }
        guard isStarted, client.hosts.isEmpty, discoveryHelpTask == nil, !discoveryHelpVisible else { return }
        let generation = UUID()
        discoveryHelpGeneration = generation
        discoveryHelpTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, !Task.isCancelled, self.isStarted, self.discoveryHelpGeneration == generation else { return }
            self.discoveryHelpTask = nil
            self.discoveryHelpGeneration = nil
            guard self.client.hosts.isEmpty else { return }
            if case .browsing = self.client.state { self.discoveryHelpVisible = true }
        }
    }

#if DEBUG
    func appendPersonalHistoryForTesting(_ record: PersonalMatchRecord) async {
        await historyQueue.submit { [self] in await savePersonalMatch(record) }.value
    }

    func appendPersonalCupHistoryForTesting(_ record: PersonalCupRecord) async {
        await historyQueue.submit { [self] in await savePersonalCup(record) }.value
    }

    func setStartLoadCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        startLoadCheckpointForTesting = checkpoint
    }

    func refreshMotionCaptureForTesting() {
        updateMotionCapture()
    }

    func handleForTesting(_ event: ClientEvent) async {
        if case .application(let payload) = event { client.onApplicationReceived?(payload) }
        handle(event)
    }

    func replaceEventConsumerForTesting() -> Task<Void, Never>? {
        guard let generation = eventGeneration, let retired = eventTask else { return nil }
        restartEventTaskIfNeeded(generation: generation, cancelConsumer: true)
        return retired
    }

    func drainPersonalHistoryForTesting() async { await historyQueue.drain() }

    private func applyFixture(scenario: String) {
        let players = (0..<4).map { index in
            let id = PlayerID(UInt8(index))
            return PlayerInfo(
                id: id,
                displayName: ["Ada", "Grace", "Katherine", "Bot 1"][index],
                colorHex: PlayerPalette.color(for: id),
                isConnected: index != 2,
                kind: index == 3 ? .bot : .human
            )
        }
        let currentPlayer = players[0]
        let member = players[1]
        let captainControl = PartyControlStatus(
            captainID: currentPlayer.id,
            isCaptain: true,
            isReady: false,
            readyCount: 2,
            requiredReadyCount: 2
        )
        let memberControl = PartyControlStatus(
            captainID: currentPlayer.id,
            isCaptain: false,
            isReady: true,
            readyCount: 2,
            requiredReadyCount: 2,
            canToggleReady: true
        )
        let captainLobby = LobbyLayout(
            captainID: currentPlayer.id,
            isCaptain: true,
            botFillTarget: 2,
            activeBotCount: 1,
            maximumBotCount: PartyBoxRuntimeLimits.maximumLobbyBots,
            botDifficulty: "HARD"
        )
        let memberLobby = LobbyLayout(
            captainID: currentPlayer.id,
            isCaptain: false,
            botFillTarget: 2,
            activeBotCount: 1,
            maximumBotCount: PartyBoxRuntimeLimits.maximumLobbyBots,
            botDifficulty: "HARD"
        )
        let host = try? DiscoveredHost(host: "127.0.0.1", port: 49_999, name: "Living Room PartyBox", protocolVersion: PartyNetConstants.protocolVersion, instanceID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let incompatible = try? DiscoveredHost(host: "127.0.0.1", port: 49_998, name: "Old PartyBox", protocolVersion: 999, instanceID: UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        roster = players
        // Fixtures fully determine the touch style so scenarios never leak into each other.
        swipeControlsEnabled = scenario.hasSuffix("-swipe")
        switch scenario {
        case "empty-picker": client.configureFixture(state: .browsing)
        case "populated-picker": client.configureFixture(state: .browsing, hosts: [host, incompatible].compactMap { $0 })
        case "connecting": client.configureFixture(state: .connecting("Living Room PartyBox"))
        case "lobby":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            layout = .lobby(captainLobby)
        case "lobby-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            layout = .lobby(memberLobby)
        case "menu":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            layout = .menu(.init(
                items: ["FOUR-WAY PONG", "SNAKE PIT", "LAST LIGHT", "BUMPER BRAWL", "PAINT RUSH", "SKY HOP", "HOT FUSE", "TURBO LOOP", "PARTY CUP", "HISTORY & LEADERBOARD"],
                details: ["Pong, expanded", "Light cycles", "Dodge the red", "Shrinking ice", "Turf war", "Tap to flap", "Pass the bomb", "Five laps", "Three-event championship", "Your night"],
                selected: 0,
                control: captainControl
            ))
        case "menu-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            layout = .menu(.init(
                items: ["FOUR-WAY PONG", "SNAKE PIT", "LAST LIGHT", "BUMPER BRAWL", "PAINT RUSH", "SKY HOP", "HOT FUSE", "TURBO LOOP", "PARTY CUP", "HISTORY & LEADERBOARD"],
                details: ["Pong, expanded", "Light cycles", "Dodge the red", "Shrinking ice", "Turf war", "Tap to flap", "Pass the bomb", "Five laps", "Three-event championship", "Your night"],
                selected: 0,
                control: memberControl
            ))
        case "paddle-bottom", "paddle-top", "paddle-left", "paddle-right":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let edge = String(scenario.dropFirst("paddle-".count))
            let screen = ControllerScreen(accessibilityID: "controller.layout.paddle.\(edge)", accentColorHex: currentPlayer.colorHex, components: [
                .text(.init(id: "player", text: "P1 Ada", style: .headline)),
                .axisSurface(.init(id: "controller.paddle.track", binding: .horizontal, instruction: "DRAG TO MOVE")),
            ])
            layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "pong-bench":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.pong.bench",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "pong.bench.position", text: "ON DECK  #1", style: .title, tint: .success)),
                    .text(.init(id: "pong.bench.rule", text: "YOU'RE IN WHEN A PADDLE FALLS", style: .caption)),
                ]
            )
            layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "snake-pit", "snake-pit-swipe":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.snake-pit",
                accentColorHex: currentPlayer.colorHex,
                components: [
                    .text(.init(id: "snake.rule", text: "TURN • CUT THEM OFF • THREE LIVES", style: .caption)),
                    .directionPad(.init(id: "snake.direction", instruction: "TAP OR SWIPE TO TURN")),
                ]
            )
            layout = .game(.init(gameID: "snake-pit", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "last-light", "last-light-swipe":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.last-light",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "light.rule", text: "STAY IN THE LIGHT • DODGE THE RED", style: .caption)),
                    .axisSurface(.init(id: "light.steer", binding: .twoDimensional, instruction: "DRAG WHERE TO GO", swipe: .relative)),
                ]
            )
            layout = .game(.init(gameID: "last-light", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "bumper-brawl", "bumper-brawl-swipe":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.bumper-brawl",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "arcade.player", text: "\(currentPlayer.mark.glyph)  P\(currentPlayer.number) \(currentPlayer.displayName)", style: .headline, tint: .accent)),
                    .text(.init(id: "bumper.rule", text: "PUSH RIVALS OFF THE ICE • TAP DASH", style: .caption)),
                    .axisSurface(.init(id: "bumper.steer", binding: .twoDimensional, instruction: "DRAG TO PUSH", swipe: .heading)),
                    .actionButton(.init(id: "bumper.dash", label: "DASH", route: .game("bumper.dash"))),
                ]
            )
            layout = .game(.init(gameID: "bumper-brawl", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "paint-rush":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.paint-rush",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "paint.rule", text: "PAINT THE FLOOR • STEAL THEIR COLOR", style: .caption)),
                    .axisSurface(.init(id: "paint.steer", binding: .twoDimensional, instruction: "DRAG TO MOVE", swipe: .heading)),
                ]
            )
            layout = .game(.init(gameID: "paint-rush", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "sky-hop":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.sky-hop",
                accentColorHex: currentPlayer.colorHex,
                components: [
                    .text(.init(id: "sky.rule", text: "TAP TO FLAP • LAST ONE FLYING WINS", style: .caption)),
                    .actionButton(.init(id: "sky.flap", label: "FLAP", route: .game("sky.flap"))),
                ]
            )
            layout = .game(.init(gameID: "sky-hop", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "hot-fuse":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.hot-fuse",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "fuse.rule", text: "PASS THE BOMB • DON'T HOLD IT AT THE BOOM", style: .caption)),
                    .axisSurface(.init(id: "fuse.steer", binding: .twoDimensional, instruction: "DRAG TO RUN", swipe: .heading)),
                ]
            )
            layout = .game(.init(gameID: "hot-fuse", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "turbo-loop":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.turbo-loop",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "turbo.rule", text: "FIVE LAPS • HIT THE BOOST PADS", style: .caption)),
                    .axisSurface(.init(id: "turbo.steer", binding: .twoDimensional, instruction: "POINT WHERE TO DRIVE", swipe: .heading)),
                ]
            )
            layout = .game(.init(gameID: "turbo-loop", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "spectator":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let game = GameDescriptor(id: "pong", title: "Pong", summary: "Winner stays", minimumPlayers: 1, maximumPlayers: 4, modifiers: [
                .init(id: "fast-ball", title: "Fast Ball", detail: "+25% initial speed")
            ])
            let screen = SpectatorScreenFactory.make(game: game, state: .init(role: .waiting(position: 2), choices: game.modifiers, tallies: [:], selection: nil))
            layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "game-over":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            layout = .gameOver(.init(
                title: "P1 ADA WINS",
                subtitle: "Select to play again",
                control: captainControl,
                botDifficultyChange: "BOT DIFFICULTY INCREASED TO HARD"
            ))
        case "game-over-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            layout = .gameOver(.init(
                title: "P1 ADA WINS",
                subtitle: "Select to play again",
                control: memberControl,
                botDifficultyChange: "BOT DIFFICULTY INCREASED TO HARD"
            ))
        case "history", "cup-history", "cup-results":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            layout = .historyNavigation
            if scenario == "cup-history" {
                let id = ControllerID()
                let standings = zip([id, ControllerID()], players).map { id, player in
                    CupStandingRecord(
                        controllerID: id, displayName: player.displayName, colorHex: player.colorHex,
                        kind: player.kind, rank: 1, points: 22, eventWins: 1
                    )
                }
                let cup = CupRecord(endedAt: Date(), gameIDs: [], matchRecordIDs: [], standings: standings)
                if let record = PersonalCupRecord(record: cup, controllerID: id) { personalCupHistory = [record] }
            } else if scenario == "cup-results" {
                let standings = zip(players, [1, 1, 2, 3]).map { player, rank in
                    CupStandingRecord(
                        controllerID: ControllerID(), displayName: player.displayName, colorHex: player.colorHex,
                        kind: player.kind, rank: rank, points: 24 - rank * 3, eventWins: 0
                    )
                }
                let cup = CupRecord(endedAt: Date(), gameIDs: [], matchRecordIDs: [], standings: standings)
                let fourthPlace = standings.last.flatMap { PersonalCupRecord(record: cup, controllerID: $0.controllerID) }
                let malformedJSON = #"""
                    {"id":"00000000-0000-0000-0000-000000000001","endedAt":0,"gameIDs":[],
                    "rank":1,"points":22,"eventWins":1,"participantCount":4,"isChampion":true,"finishPosition":2}
                    """#
                let malformed = try? JSONDecoder().decode(PersonalCupRecord.self, from: Data(malformedJSON.utf8))
                personalCupHistory = [malformed, fourthPlace].compactMap { $0 }
            }
        case "reconnecting": client.configureFixture(state: .reconnecting("Connection interrupted"), player: currentPlayer)
        case "full-rejection": client.configureFixture(state: .rejected(RejectReason.full.message))
        case "version-rejection": client.configureFixture(state: .rejected(RejectReason.versionMismatch(hostVersion: 999).message))
        case "local-network-denial":
            client.configureFixture(state: .browsing, discoveryErrorMessage: "Local Network policy denied")
            discoveryHelpVisible = true
        case "connection-loss": client.configureFixture(state: .disconnected("The host is no longer reachable."), player: currentPlayer)
        default:
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            layout = .lobby(.waiting)
        }
    }
#endif
}
