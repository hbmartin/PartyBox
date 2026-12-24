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
    typealias MotionRetryBackoff = PhoneInput.MotionRetryBackoff
    typealias MotionSampleTolerance = PhoneInput.MotionSampleTolerance
    static func motionRetryDelay(failureCount: Int) -> Duration {
        PhoneInput.motionRetryDelay(failureCount: failureCount)
    }
    static func deviceCueDeliveryPolicy(
        effectsGloballyDisabled: Bool, deviceEffectsEnabled: Bool, hapticsEnabled: Bool, containsHaptic: Bool
    ) -> PhoneEffects.DeviceCueDeliveryPolicy {
        PhoneEffects.deviceCueDeliveryPolicy(
            effectsGloballyDisabled: effectsGloballyDisabled, deviceEffectsEnabled: deviceEffectsEnabled,
            hapticsEnabled: hapticsEnabled, containsHaptic: containsHaptic
        )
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
    private var presentation = PhonePresentation()
    private let input: PhoneInput
    private let effects = PhoneEffects()
    private let controlTicker: any ControlTicking
    @ObservationIgnored private var tickLimiter = ControlTickLimiter()
    var controlTicksEnabled: Bool {
        didSet { defaults.set(controlTicksEnabled, forKey: "partybox.controlTicksEnabled") }
    }

    func controlEdges(_ edges: [ControlEdge]) {
        guard !edges.isEmpty, PhoneEffects.controlTickPolicy(
            effectsGloballyDisabled: configuration.disableEffects, hapticsEnabled: hapticsEnabled,
            controlTicksEnabled: controlTicksEnabled, sceneActive: isSceneActive
        ) else { return }
        for edge in edges where tickLimiter.accepts(edge, at: .now) {
            controlTicker.tick(edge)
        }
    }
    var roster: [PlayerInfo] { presentation.roster }
    var layout: ControllerLayout { presentation.layout }
    var controllerScreen: ControllerScreen? { presentation.controllerScreen }
    private(set) var personalHistory: [PersonalMatchRecord] = []
    private(set) var personalCupHistory: [PersonalCupRecord] = []
    private(set) var matchHistoryPersistenceError: String?
    private(set) var cupHistoryPersistenceError: String?
    var historyPersistenceError: String? {
        let failures = [matchHistoryPersistenceError, cupHistoryPersistenceError].compactMap { $0 }
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    var currentDeviceCue: DeviceCue? { effects.currentDeviceCue }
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
        input.available && requestedInputs.contains(.orientation)
            && controllerScreen?.components.contains {
                if case .axisSurface = $0 { true } else { false }
            } == true
    }
    var usesMotionSteering: Bool { motionControlEnabled && canUseMotionSteering }
    var touchGestureGeneration: Int { input.touchGestureGeneration }
    private var arrowPreference: Bool?

    func usesArrows(assistive: Bool) -> Bool { arrowPreference ?? assistive }

    var arrowPadEnabled: Bool {
        get { usesArrows(assistive: false) }
        set {
            guard arrowPreference != newValue else { return }
            arrowPreference = newValue
            defaults.set(arrowPadEnabled, forKey: "partybox.arrowPadEnabled")
            if controllerScreen?.components.contains(where: { if case .directionPad = $0 { true } else { false } }) == true {
                resetTouchGestures()
            }
        }
    }
    /// Swipe (trackpad) applies only to axis surfaces.
    var swipeControlsEnabled: Bool {
        didSet {
            guard oldValue != swipeControlsEnabled else { return }
            defaults.set(swipeControlsEnabled, forKey: "partybox.swipeControlsEnabled")
            if !usesMotionSteering, let controllerScreen, SwipeGestureInterpreter.offersTouchStyle(controllerScreen) {
                resetTouchGestures()
            }
        }
    }
    var deviceEffectsEnabled: Bool {
        didSet {
            defaults.set(deviceEffectsEnabled, forKey: "partybox.deviceEffectsEnabled")
            if !deviceEffectsEnabled { effects.reset() }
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
    var canCalibrateMotion: Bool { input.canCalibrateMotion }
    var motionCalibrationStatus: MotionCalibrationStatus { input.motionCalibrationStatus }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let historyStore: JSONRecordStore<PersonalMatchRecord>
    @ObservationIgnored private let cupHistoryStore: JSONRecordStore<PersonalCupRecord>
    @ObservationIgnored private let historyQueue = PersonalHistoryQueue()
    @ObservationIgnored private let diagnosticsExporter: DiagnosticsExporter
    @ObservationIgnored private let logger = Logger(subsystem: "PartyBoxController", category: "ControllerCoordinator")
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var eventGeneration: UUID?
    @ObservationIgnored private var discoveryHelpTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryHelpGeneration: UUID?
    @ObservationIgnored private var stopOperation: (id: UUID, task: Task<Void, Never>)?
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
        controlTicker: (any ControlTicking)? = nil,
        diagnosticsExporter: DiagnosticsExporter? = nil
    ) {
        let configuration = suppliedConfiguration ?? .current
        self.configuration = configuration
        self.controlTicker = controlTicker ?? PhoneControlTicker()
        let defaults = defaults
            ?? configuration.defaultsSuite.flatMap(UserDefaults.init(suiteName:))
            ?? .standard
        self.defaults = defaults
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
        arrowPreference = defaults.object(forKey: "partybox.arrowPadEnabled") as? Bool
        swipeControlsEnabled = defaults.bool(forKey: "partybox.swipeControlsEnabled")
        deviceEffectsEnabled = defaults.object(forKey: "partybox.deviceEffectsEnabled") as? Bool ?? true
        controlTicksEnabled = defaults.object(forKey: "partybox.controlTicksEnabled") as? Bool ?? true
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
        let partyClient = PartyClient(
            controllerID: controllerID,
            displayName: name,
            preferredMark: preferredMark,
            bonjourServiceType: PartyBoxNetwork.serviceType
        )
        self.client = partyClient
        input = PhoneInput(client: partyClient, sampler: motionSampler ?? CoreMotionSampler())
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
        input.settingsPresented(false)
        resetSessionPresentation(motionPolicy: .stop)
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
    func sendSelection(_ status: PartyControlStatus) async { await send(status.selectCommand) }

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
        input.resetTouch(keepButtons: true)
    }

    func sendSpectator(_ action: SpectatorAction) async { await send(.spectator(action)) }

    func calibrateMotion() {
        guard canCalibrateMotion, let orientation = input.latestMotionOrientation else { return }
        motionNeutralProjectionX = orientation.horizontalTiltProjection()
        motionNeutralProjectionY = orientation.verticalTiltProjection()
        defaults.set(Double(motionNeutralProjectionX), forKey: MotionCalibrationDefaults.projectionX)
        defaults.set(Double(motionNeutralProjectionY), forKey: MotionCalibrationDefaults.projectionY)
        defaults.set(
            MotionCalibrationDefaults.currentProjectionVersion,
            forKey: MotionCalibrationDefaults.projectionVersion
        )
        client.setAxes(axisX: 0, axisY: 0)
        updateMotionCapture()
        play(.success)
    }

    func motionSettingsPresentationChanged(isPresented: Bool) {
        input.settingsPresented(isPresented)
        updateMotionCapture()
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
            case .roster(let players): self.presentation.roster = players
            case .layout(let value):
                if self.presentation.install(value) {
                    input.resetTouch(keepButtons: false)
                    effects.reset()
                }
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
        let preserve = motionPolicy == .preserveSettingsCapture
        presentation = PhonePresentation()
        effects.reset()
        input.resetSession(keepCapture: preserve)
        if preserve { updateMotionCapture() }
    }

    private func play(_ pattern: HapticPattern) {
        effects.play(pattern, enabled: !configuration.disableEffects && hapticsEnabled)
    }

    private func show(_ cue: DeviceCue) {
        effects.show(cue, disabled: configuration.disableEffects,
                     deviceEffectsEnabled: deviceEffectsEnabled, hapticsEnabled: hapticsEnabled)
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
        input.update(
            active: isStarted && isSceneActive && isConnected && motionControlEnabled,
            steering: usesMotionSteering, requested: requestedInputs.contains(.orientation),
            neutralX: motionNeutralProjectionX, neutralY: motionNeutralProjectionY
        )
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
            requiredReadyCount: 2,
            readyMode: .freePlay
        )
        let memberControl = PartyControlStatus(
            captainID: currentPlayer.id,
            isCaptain: false,
            isReady: true,
            readyCount: 2,
            requiredReadyCount: 2,
            canToggleReady: true,
            captainStarts: true,
            readyMode: .freePlay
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
        presentation.roster = players
        // Fixtures fully determine the touch style so scenarios never leak into each other.
        swipeControlsEnabled = scenario.hasSuffix("-swipe")
        arrowPreference = scenario == "snake-pit-arrows" ? true : nil
        switch scenario {
        case "empty-picker": client.configureFixture(state: .browsing)
        case "populated-picker": client.configureFixture(state: .browsing, hosts: [host, incompatible].compactMap { $0 })
        case "connecting": client.configureFixture(state: .connecting("Living Room PartyBox"))
        case "lobby":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            presentation.layout = .lobby(captainLobby)
        case "lobby-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            presentation.layout = .lobby(memberLobby)
        case "menu":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            presentation.layout = .menu(.init(
                items: ["FOUR-WAY PONG", "SNAKE PIT", "LAST LIGHT", "BUMPER BRAWL", "PAINT RUSH", "SKY HOP", "HOT FUSE", "CASH CHASE", "PARTY CUP", "HISTORY & LEADERBOARD"],
                details: ["Pong, expanded", "Light cycles", "Dodge the red", "Shrinking ice", "Turf war", "Tap to flap", "Pass the bomb", "Grab cash and dodge police", "Three-event championship", "Your night"],
                selected: 0,
                control: captainControl
            ))
        case "menu-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            presentation.layout = .menu(.init(
                items: ["FOUR-WAY PONG", "SNAKE PIT", "LAST LIGHT", "BUMPER BRAWL", "PAINT RUSH", "SKY HOP", "HOT FUSE", "CASH CHASE", "PARTY CUP", "HISTORY & LEADERBOARD"],
                details: ["Pong, expanded", "Light cycles", "Dodge the red", "Shrinking ice", "Turf war", "Tap to flap", "Pass the bomb", "Grab cash and dodge police", "Three-event championship", "Your night"],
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
            presentation.layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "snake-pit", "snake-pit-arrows":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.snake-pit",
                accentColorHex: currentPlayer.colorHex,
                components: [
                    .text(.init(id: "snake.rule", text: "TURN • CUT THEM OFF • THREE LIVES", style: .caption)),
                    .directionPad(.init(id: "snake.direction", instruction: "TAP AN ARROW TO TURN")),
                ]
            )
            presentation.layout = .game(.init(gameID: "snake-pit", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "last-light", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "bumper-brawl", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "paint-rush", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "sky-hop", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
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
            presentation.layout = .game(.init(gameID: "hot-fuse", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "cash-chase":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let screen = ControllerScreen(
                accessibilityID: "controller.layout.cash-chase",
                accentColorHex: currentPlayer.colorHex,
                requestedInputs: .orientation,
                components: [
                    .text(.init(id: "chase.rule", text: "GRAB CASH • DODGE POLICE • MOST CASH WINS", style: .caption)),
                    .axisSurface(.init(id: "chase.steer", binding: .twoDimensional, instruction: "POINT WHERE TO DRIVE", swipe: .heading)),
                ]
            )
            presentation.layout = .game(.init(gameID: "cash-chase", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "spectator":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            let game = GameDescriptor(id: "pong", title: "Pong", summary: "Winner stays", minimumPlayers: 1, maximumPlayers: 4, modifiers: [
                .init(id: "fast-ball", title: "Fast Ball", detail: "+25% initial speed")
            ])
            let screen = SpectatorScreenFactory.make(game: game, state: .init(role: .waiting(position: 2), choices: game.modifiers, tallies: [:], selection: nil))
            presentation.layout = .game(.init(gameID: "pong", payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
        case "game-over":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            presentation.layout = .gameOver(.init(
                title: "P1 ADA WINS",
                subtitle: "Select to play again",
                control: captainControl,
                botDifficultyChange: "BOT DIFFICULTY INCREASED TO HARD"
            ))
        case "saving-results-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            presentation.layout = .gameOver(.init(
                title: "P1 ADA WINS", subtitle: "Saving results…",
                control: PartyControlStatus(
                    captainID: currentPlayer.id, isCaptain: false, isReady: false,
                    readyCount: 1, requiredReadyCount: 2, showsReadySummary: false
                )
            ))
        case "game-over-member":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: member)
            presentation.layout = .gameOver(.init(
                title: "P1 ADA WINS",
                subtitle: "Select to play again",
                control: memberControl,
                botDifficultyChange: "BOT DIFFICULTY INCREASED TO HARD"
            ))
        case "history", "cup-history", "cup-results":
            client.configureFixture(state: .connected("Living Room PartyBox"), player: currentPlayer)
            presentation.layout = .historyNavigation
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
            presentation.layout = .lobby(.waiting)
        }
    }
#endif
}
