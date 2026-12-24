import Foundation
import Observation
import OSLog
import PartyBoxCore
import PartyGameRuntime
import PartyGames
import PartyNet
import PartySession
import SpriteKit

struct ReactionBurst: Identifiable, Equatable {
    let id: UUID
    let emoji: String

    init(id: UUID = UUID(), emoji: String) {
        self.id = id
        self.emoji = emoji
    }

    var positionOffsets: (horizontal: Int, vertical: Int) {
        let bytes = id.uuid
        let horizontalSeed = (Int(bytes.0) << 8) | Int(bytes.1)
        let verticalSeed = (Int(bytes.8) << 8) | Int(bytes.9)
        return (horizontalSeed % 76, verticalSeed % 62)
    }
}

struct VoteTallyPresentation: Identifiable, Equatable {
    let id: String
    let title: String
    let count: Int
}

@MainActor
@Observable
final class HostCoordinator: DeliveryEndpoint {
    typealias DiagnosticsActivity = HostRecords.DiagnosticsActivity
    typealias DiagnosticsReport = HostRecords.DiagnosticsReport
    typealias DiagnosticsExporter = HostRecords.DiagnosticsExporter

    typealias DisplaySceneState = DisplayWakePolicy.Visibility
    typealias DisplayWake = DisplayWakePolicy.Decision

    let host: PartyHost
    let configuration: HostLaunchConfiguration
    private var wake = DisplayWakePolicy()
    var displaySceneState: DisplaySceneState {
        get { wake.visibility }
        set { wake.visibility = newValue }
    }
    private(set) var phase: HostPhase {
        get { flow.phase }
        set {
            wake.transition(from: flow.phase, to: newValue, at: ContinuousClock().now)
            flow.phase = newValue
        }
    }
    var turnOrder: TurnOrder { series.turnOrder }
    private(set) var statusMessage = "Starting local party…"
    private(set) var menuSelection: Int {
        get { flow.menuSelection }
        set { flow.menuSelection = newValue }
    }
    var currentScene: SKScene? { gameAdapter.scene }
    private var participation = Participation()
    var reactionBursts: [ReactionBurst] {
        participation.bursts.map { ReactionBurst(id: $0.id, emoji: $0.emoji) }
    }
    var voteTallies: [String: Int] { participation.tallies }
    var historyRecords: [MatchRecord] { records.historyRecords }
    var cupRecords: [CupRecord] { records.cupRecords }
    var matchHistoryPersistenceError: String? { records.matchHistoryPersistenceError }
    var cupHistoryPersistenceError: String? { records.cupHistoryPersistenceError }
    var historyPersistenceError: String? { records.historyPersistenceError }
    private(set) var historySelection: Int {
        get { records.historySelection }
        set { records.historySelection = newValue }
    }
    private(set) var confirmsHistoryClear: Bool {
        get { records.confirmsHistoryClear }
        set { records.confirmsHistoryClear = newValue }
    }
    var players: [PlayerInfo] { flow.roster.players }
    var captainID: PlayerID? { flow.roster.captainID }
    @ObservationIgnored private var membershipGap = false
    private(set) var readyPlayerIDs: Set<PlayerID> {
        get { flow.readyPlayerIDs }
        set { flow.readyPlayerIDs = newValue }
    }
    private(set) var botFillTarget: Int {
        get { botDirector.botFillTarget }
        set { botDirector.botFillTarget = newValue }
    }
    private(set) var botDifficultyChange: String? {
        get { botDirector.botDifficultyChange }
        set { botDirector.botDifficultyChange = newValue }
    }
    private(set) var cupSetupSelection = 0
    var selectedCupGameIDs: [String] { series.selection }
    var cupEventIndex: Int { series.cupEventIndex }
    var cupPoints: [ControllerID: Int] { series.cup?.cupPoints ?? [:] }
    private var cupParticipants: [GameParticipant] { series.cup?.cupParticipants ?? [] }
#if DEBUG
    @ObservationIgnored private var nextCupIDForTesting: UUID?
#endif

    @ObservationIgnored private let games: [any PartyGame]
    @ObservationIgnored private let menuLayout: HostMenuLayout
    @ObservationIgnored private var sounds: ArcadeSoundPlayer?
    private let records: HostRecords
    private var series = MatchSeries()
    private let botDirector: HostBotDirector
    private var flow = PartyNavigation()
    @ObservationIgnored private let logger = Logger(subsystem: "PartyBox", category: "HostCoordinator")
    private let gameAdapter = HostGameAdapter()
    private var currentSession: (any PartyGameSession)? { gameAdapter.session }
    private var bots: [ControllerID: PartyClient] { botDirector.bots }
    @ObservationIgnored private var hostEventsTask: Task<Void, Never>?
    @ObservationIgnored private var botInputTask: Task<Void, Never>?
    @ObservationIgnored private var botReconciliationOperation: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var soundPreparationTask: Task<Void, Never>?
    private var botsNeedReconciliation: Bool {
        get { botDirector.needsReconciliation }
        set { botDirector.needsReconciliation = newValue }
    }
    @ObservationIgnored private var reactionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let events = HostEventQueue()
    @ObservationIgnored private var lifetime = HostLifetime()
    private var isStarted: Bool { lifetime.running }
    private var lifecycleGeneration: UUID { lifetime.scope.run }
    @ObservationIgnored private var results = ResultSession()
    private var currentParticipants: [GameParticipant] {
        if let match = gameAdapter.match { return match.participants }
        if case .finishing(let pending) = results.progress { return pending.participants }
        return []
    }
    private var currentMatchID: UUID? { gameAdapter.match?.id.match }
    @ObservationIgnored private var controllerDeliveries: [ControllerID: ControllerDelivery] = [:]
    @ObservationIgnored private let presentationNow: @MainActor () -> ContinuousClock.Instant
    private var currentMatchSeed: UInt64 { gameAdapter.match?.seed ?? 1 }
    @ObservationIgnored private var pendingModifier: GameModifierDescriptor?
#if DEBUG
    @ObservationIgnored private(set) var layoutBroadcastRequestCountForTesting = 0
    var controllerDeliveryInProgressForTesting: Bool { !controllerDeliveries.isEmpty }
    func controllerDeliveryTaskForTesting(for controllerID: ControllerID) -> Task<Void, Never>? {
        controllerDeliveries[controllerID]?.task
    }
    func controllerDeliveryIDForTesting(for controllerID: ControllerID) -> UUID? {
        controllerDeliveries[controllerID]?.id
    }
    @ObservationIgnored private var startCheckpointForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored private var finishMatchCheckpointForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored private var finishCupCheckpointForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored private var botDrainFinishedForTesting: (@MainActor (UUID) -> Void)?
#endif

    var projection: PartyProjection {
        let options = games.indices.contains(menuSelection) && phase == .playing
            ? games[menuSelection].availableModifiers(participantCount: currentParticipants.count) : []
        return PartyProjection(
            flow: flow, series: series, games: games.map(\.descriptor), match: gameAdapter.match,
            participation: participation, modifiers: options, cupSetupSelection: cupSetupSelection,
            readyBots: readyBots, botFillTarget: botFillTarget, difficulty: currentBotDifficulty.title,
            botDifficultyChange: botDifficultyChange, nextModifier: pendingModifier?.title
        )
    }

    var menuItems: [String] { projection.menuItems }
    var menuDetails: [String] { projection.menuDetails }
    var cupEligibleGames: [GameDescriptor] { menuLayout.cupEligibleGames }
    var cupSetupItems: [String] { projection.cupSetupItems }
    var cupSetupDetails: [String] { projection.cupSetupDetails }
    var cupLeaderboard: [CupStandingRecord] { projection.cupLeaderboard }
    var currentGameTitle: String {
        games.indices.contains(menuSelection) ? games[menuSelection].descriptor.title : "PARTYBOX"
    }
    var leaderboard: [LeaderboardEntry] { records.leaderboard }
    var displayedVoteTallies: [VoteTallyPresentation] {
        let modifiers = games.indices.contains(menuSelection)
            ? games[menuSelection].availableModifiers(participantCount: currentParticipants.count)
            : []
        return voteTallies.keys.sorted().map { modifierID in
            VoteTallyPresentation(
                id: modifierID,
                title: modifiers.first(where: { $0.id == modifierID })?.title ?? modifierID,
                count: voteTallies[modifierID, default: 0]
            )
        }
    }
    var connectedCount: Int { players.filter(\.isConnected).count }
    private var readyBots: [ControllerID: PlayerID] { botDirector.readySeats }
    var connectedHumanCount: Int {
        players.filter { $0.isConnected && $0.kind == .human }.count
    }
    var activeBotCount: Int {
        players.filter { $0.isConnected && $0.kind == .bot }.count
    }
    var currentBotDifficulty: GameBotDifficulty {
        botDirector.difficulty(for: games.indices.contains(menuSelection)
            ? games[menuSelection].descriptor.id : nil)
    }
    var requiredReadyCount: Int { flow.requiredReadyCount }
    var readyCount: Int { flow.readyCount }
    var canStart: Bool { projection.canStart }

    init(
        configuration suppliedConfiguration: HostLaunchConfiguration? = nil,
        historyFileURL: URL? = nil,
        host suppliedHost: PartyHost? = nil,
        diagnosticsExporter: DiagnosticsExporter? = nil,
        botProvider: HostBotDirector.Provider? = nil,
        presentationNow: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock().now }
    ) {
        let configuration = suppliedConfiguration ?? .current
        self.configuration = configuration
        botDirector = HostBotDirector(provider: botProvider ?? configuration.botProvider)
        host = suppliedHost ?? PartyHost()
        self.presentationNow = presentationNow
        records = HostRecords(
            configuration: configuration,
            historyFileURL: historyFileURL,
            diagnosticsExporter: diagnosticsExporter
        )
        let loadedGames = PartyGames.all()
        games = loadedGames
        menuLayout = HostMenuLayout(games: loadedGames.map { $0.descriptor })
        sounds = nil
        botFillTarget = min(configuration.botCount, PartyNetConstants.maximumControllers)
    }

    func start() async {
        await start(preservingHostInstanceID: nil)
    }

    private func start(preservingHostInstanceID: UUID?) async {
        guard !isStarted else { return }
        let generation = lifetime.begin(recovering: preservingHostInstanceID != nil)
        results.changeScope(to: lifetime.scope)
#if DEBUG
        if let checkpoint = startCheckpointForTesting { await checkpoint() }
#endif
        await records.load { [self] in isCurrentLifecycle(generation) }
        guard isCurrentLifecycle(generation) else { return }
#if DEBUG
        if let scenario = configuration.scenario {
            applyFixture(scenario: scenario)
            statusMessage = "UI test fixture"
            return
        }
#endif
        let stream = host.updates { [weak self] in
            Task { @MainActor [weak self] in
                await self?.recoverFromHostEventStreamEnding(generation: generation, cancelConsumer: true)
            }
        }
        hostEventsTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.events.send { self.handle(event, generation: generation) }
            }
            await self?.recoverFromHostEventStreamEnding(generation: generation, cancelConsumer: false)
        }
        do {
            let name: String
            if let configuredName = configuration.hostName {
                name = configuredName
            } else {
                name = await Task.detached(priority: .utility) {
                    ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
                }.value + "'s PartyBox"
            }
            guard isStarted, lifecycleGeneration == generation else { return }
            _ = try await host.start(
                hostName: name,
                configuration: .partyBox,
                hostInstanceID: preservingHostInstanceID
            )
            guard isStarted, lifecycleGeneration == generation else { return }
            statusMessage = "Ready for controllers"
            prepareSounds(generation: generation)
            startBotInputLoop(generation: generation)
            requestBotReconciliation()
        } catch {
            await handleStartFailure(error, generation: generation) { [host] in
                await host.stop()
            }
        }
    }

    private func handleStartFailure(
        _ error: any Error,
        generation: UUID,
        cleanup: @MainActor () async -> Void
    ) async {
        guard lifecycleGeneration == generation else { return }
        let failureGeneration = lifetime.end(preservingParty: false)
        results.changeScope(to: nil)
        hostEventsTask?.cancel()
        hostEventsTask = nil
        await cleanup()
        guard !Task.isCancelled,
              !isStarted,
              lifecycleGeneration == failureGeneration else { return }
        statusMessage = "Could not start: \(error.localizedDescription)"
    }

    private var desiredBotCount: Int {
        flow.desiredBots(configuredCount: configuration.botCount, target: botFillTarget)
    }

    private func requestBotReconciliation() {
        botsNeedReconciliation = true
        guard isStarted, phase.holdsMatch == false, host.port != nil, botReconciliationOperation == nil else { return }
        let generation = lifecycleGeneration
        let operationID = UUID()
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainBotReconciliation(operationID: operationID, generation: generation)
        }
        botReconciliationOperation = (operationID, task)
    }

    private func drainBotReconciliation(operationID: UUID, generation: UUID) async {
        defer {
            if botReconciliationOperation?.id == operationID {
                botReconciliationOperation = nil
                if botsNeedReconciliation, phase.holdsMatch == false { requestBotReconciliation() }
            }
#if DEBUG
            botDrainFinishedForTesting?(operationID)
#endif
        }
        while botsNeedReconciliation,
              !Task.isCancelled,
              isStarted,
              lifecycleGeneration == generation,
              botReconciliationOperation?.id == operationID,
              phase.holdsMatch == false,
              let port = host.port {
            botsNeedReconciliation = false
            let result = await botDirector.reconcile(
                host: host, port: port, desired: desiredBotCount,
                isCurrentLifecycle: { [weak self] in
                    guard let self else { return false }
                    return !Task.isCancelled && self.isStarted
                        && self.lifecycleGeneration == generation
                        && self.botReconciliationOperation?.id == operationID
                },
                canChangeRoster: { [weak self] in
                    guard let self else { return false }
                    return self.phase.holdsMatch == false
                },
                isMatchParticipant: { [weak self] controllerID in
                    guard let self, self.phase == .playing else { return false }
                    return self.currentParticipants.contains { $0.controllerID == controllerID }
                }
            )
            guard !Task.isCancelled, isStarted, lifecycleGeneration == generation,
                  botReconciliationOperation?.id == operationID else { return }
            switch result {
            case .completed: break
            case .joinFailed: statusMessage = "A bot could not join"
            case .cancelled: return
            }
            requestLayoutBroadcast()
        }
    }

    private func startBotInputLoop(generation: UUID) {
        botInputTask?.cancel()
        botInputTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1.0 / 60.0)) }
                catch { return }
                guard let self,
                      self.isStarted,
                      self.lifecycleGeneration == generation else { return }
                self.driveBots(deltaTime: 1.0 / 60.0)
            }
        }
    }

    private func driveBots(deltaTime: TimeInterval) {
        guard phase == .playing, let currentSession else { return }
        botDirector.drive(
            session: currentSession, participants: currentParticipants,
            difficulty: currentBotDifficulty, deltaTime: deltaTime, localInputs: gameAdapter.localInputs
        )
    }

    func stop() async {
        lifetime.end(preservingParty: false)
        results.changeScope(to: nil)
#if DEBUG
        records.beforeInstallingHistoryForTesting = nil
#endif
        hostEventsTask?.cancel()
        hostEventsTask = nil
        let botsToStop = prepareRuntimeForShutdown()
        await host.stop()
        await stopBotsConcurrently(botsToStop)
    }

    func stopForApplicationTermination() async {
        await stop()
        await records.waitForPendingUpdates()
    }

    func displayWake(at now: ContinuousClock.Instant = ContinuousClock().now) -> DisplayWake {
        wake.decision(for: phase, at: now)
    }

    func runDisplayWakeGraceTimer(
        for deadline: ContinuousClock.Instant,
        now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock().now },
        sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        }
    ) async {
        while !Task.isCancelled, wake.deadline == deadline {
            let instant = now()
            if instant >= deadline {
                wake.expire(deadline, at: instant)
                return
            }
            do {
                try await sleepUntil(deadline)
            } catch {
                return
            }
        }
    }

    func perform(
        _ action: PartyBoxCore.MenuAction,
        source: HostInputSource = .local,
        now suppliedNow: ContinuousClock.Instant? = nil
    ) {
        events.send { [self] in
            applyMenuAction(action, source: source, now: suppliedNow)
        }
    }

    private func applyMenuAction(
        _ action: PartyBoxCore.MenuAction, source: HostInputSource, now suppliedNow: ContinuousClock.Instant?
    ) {
        // Screenshot fixtures can opt out of navigation caused by stray focus or keyboard events.
        if configuration.freezeScenario { return }
        let now = suppliedNow ?? ContinuousClock().now
        guard let intents = flow.apply(action, source: source, now: now, context: navigationContext) else { return }
        wake.acceptedActivity(in: phase, at: now)
        execute(intents)
    }

    private var navigationContext: PartyNavigation.Context {
        PartyNavigation.Context(
            menuLayout: menuLayout,
            cupSetupSelection: cupSetupSelection,
            selectedCupGameCount: selectedCupGameIDs.count,
            canStart: canStart,
            historySelection: historySelection,
            historyRecordCount: historyRecords.count
        )
    }

    private func applyReadiness(_ ready: Bool, from playerID: PlayerID, vote: PartyControlStatus.ReadyContext?) {
        guard !configuration.freezeScenario else { return }
        let intents = flow.setReady(ready, for: playerID, vote: vote, context: navigationContext)
        guard !intents.isEmpty else { return }
        wake.acceptedActivity(in: phase, at: ContinuousClock().now)
        execute(intents)
    }

    private func execute(_ intents: [PartyNavigation.Intent]) {
        for intent in intents {
            switch intent {
            case .requestLayout: requestLayoutBroadcast()
            case .reconcileBots: requestBotReconciliation()
            case .clearBotDifficulty: botDifficultyChange = nil
            case .clearCupSelection: resetCup()
            case .setCupSelection(let selection): cupSetupSelection = selection
            case .toggleCupGame(let index): toggleCupGame(at: index)
            case .startSelectedGame: startSelectedGame()
            case .startCup: startCup()
            case .startNextCupEvent: startNextCupEvent()
            case .resetCup: resetCup()
            case .clearPendingModifier: pendingModifier = nil
            case .setHistorySelection(let selection): historySelection = selection
            case .cancelHistoryClear: confirmsHistoryClear = false
            }
        }
    }

    private func toggleCupGame(at index: Int) {
        guard cupEligibleGames.indices.contains(index), series.toggle(cupEligibleGames[index]) else { return }
        clearReadiness()
        requestLayoutBroadcast()
    }

    private func startCup() {
        guard phase == .cupSetup, readyCount >= requiredReadyCount else { return }
#if DEBUG
        let id = nextCupIDForTesting ?? UUID()
        nextCupIDForTesting = nil
#else
        let id = UUID()
#endif
        startGame(.firstCupEvent(id))
    }

    private func startNextCupEvent() {
        guard case .cupStandings = phase else { return }
        startGame(.nextCupEvent)
    }

    private func clearReadiness() {
        flow.clearReadiness()
    }

    func requestHistoryClear() { records.confirmsHistoryClear = true }
    func cancelHistoryClear() { records.confirmsHistoryClear = false }

    func makeRedactedDiagnosticsFile() async throws -> DiagnosticsExport {
        let phaseName: String = switch phase {
        case .lobby: "lobby"
        case .gameMenu: "gameMenu"
        case .cupSetup: "cupSetup"
        case .playing: "playing"
        case .finishing: "finishing"
        case .gameOver: "gameOver"
        case .cupStandings: "cupStandings"
        case .cupComplete: "cupComplete"
        case .history: "history"
        }
        let generatedAt = Date()
        let report = DiagnosticsReport(
            generatedAt: generatedAt,
            role: "host",
            protocolVersion: PartyNetConstants.protocolVersion,
            phase: phaseName,
            connectedPlayers: connectedCount,
            connectedHumans: connectedHumanCount,
            activeBots: activeBotCount,
            currentGame: phase == .playing ? currentGameTitle : nil,
            inputActivity: host.inputs.activitySnapshot().map {
                DiagnosticsActivity(
                    acceptedFrames: $0.acceptedFrameCount,
                    minimumAxis: $0.minimumAxisX,
                    maximumAxis: $0.maximumAxisX
                )
            },
            historyPersistenceHealthy: historyPersistenceError == nil
        )
        return try await records.export(report)
    }

    func confirmHistoryClear(source: HostInputSource = .local) async {
        guard flow.mayClearHistory(from: source, confirmed: records.confirmsHistoryClear) else { return }
        await records.clear { [self] matches, cups in
            events.send { [self] in results.cleared(matches: matches, cups: cups) }
        }
    }

    private func handle(_ event: HostUpdate, generation: UUID) {
        guard isCurrentLifecycle(generation), !membershipGap else { return }
        switch event {
        case .membership(let commit):
            guard flow.roster.apply(commit) else {
                membershipGap = true
                Task { [weak self] in
                    await self?.recoverFromHostEventStreamEnding(generation: generation, cancelConsumer: true)
                }
                return
            }
            series.observe(commit)
            for change in commit.changes {
#if DEBUG
                if let old = change.previous, old.connectionID != change.current?.connectionID {
                    botDirector.decisionCounts[old.controllerID] = nil
                }
#endif
                if let old = change.previous, old.admissionID != change.current?.admissionID {
                    expire(old)
                }
                guard let member = change.current else { continue }
                let player = member.player
                if change.previous?.admissionID != member.admissionID {
                    statusMessage = player.kind == .bot
                        ? "\(player.displayName) is ready"
                        : "\(player.displayName) joined"
                } else if change.previous?.connectionID != member.connectionID {
                    statusMessage = player.isConnected
                        ? "\(player.displayName) reconnected"
                        : "Waiting 15 seconds for \(player.displayName)…"
                }
            }
            requestRosterBroadcast()
            requestLayoutBroadcast()
            requestBotReconciliation()
        case .command(let input):
            guard flow.roster.accepts(input),
                  host.applicationConnectionID(for: input.playerID) == input.connectionID,
                  let command = try? PartyBoxWireCodec.decode(ControllerCommand.self, from: input.payload)
            else { return }
            handle(command, from: input.playerID)
        case .failure(let message):
            statusMessage = message
        }
    }

    private func expire(_ old: HostMember) {
        let player = old.player
        let controllerID = old.controllerID
        results.expire(controllerID, keeping: flow.roster.admissionID(for: controllerID))
        participation.expireSeat(player.id)
        flow.forgetInput(from: player.id)
        if player.kind == .bot { _ = botDirector.retire(controllerID, host: host) }
        gameAdapter.forfeit(old)
        statusMessage = players.isEmpty ? "Ready for controllers" : "\(player.displayName) left the party"
    }

    private func handle(_ command: ControllerCommand, from playerID: PlayerID) {
        switch command {
        case .lobby(let action): handleLobbyAction(action, from: playerID)
        case .menu(let action): applyMenuAction(action, source: .controller(playerID), now: nil)
        case .setReady(let ready):
            applyReadiness(ready, from: playerID, vote: nil)
        case .vote(let ready, let context):
            applyReadiness(ready, from: playerID, vote: context)
        case .game(let envelope):
            guard let match = gameAdapter.match, participation.allowsGame(
                envelope.gameID, schema: envelope.schemaVersion, match: match, role: role(for: playerID)
            ) else { return }
            currentSession?.handle(action: envelope.action, from: playerID)
        case .spectator(let action):
            guard participation.allowsSpectator(role(for: playerID)) else { return }
            switch action {
            case .reaction(let emoji): addReaction(emoji, from: playerID)
            case .vote(let modifierID):
                guard storeVoteIfChanged(modifierID, from: playerID) else { return }
                requestLayoutBroadcast()
            }
        }
    }

    func handleLobbyAction(
        _ action: LobbyAction,
        from playerID: PlayerID,
        now: ContinuousClock.Instant = ContinuousClock().now
    ) {
        guard let request = flow.lobbyRequest(
            action, from: playerID, configuredCount: configuration.botCount, currentTarget: botFillTarget
        ) else { return }
        switch request {
        case .assignMark(let mark, let seat):
            guard host.updateMark(mark, for: seat) == .changed else { return }
        case .fill(let target):
            botFillTarget = target
            requestBotReconciliation()
        }
        wake.acceptedActivity(in: phase, at: now)
        clearReadiness()
        requestLayoutBroadcast()
    }

    private func startSelectedGame() {
        guard games.indices.contains(menuSelection) else { return }
        startGame(.freePlay(games[menuSelection].descriptor.id))
    }

    private func startGame(_ request: MatchSeries.Request) {
        let catalog = games
        let matchID = UUID()
        let roster = flow.roster
        let available = readyBots
        let candidate = pendingModifier
        var proposedSeries = series
        var proposedResults = results
        guard !phase.holdsMatch, let match = proposedSeries.start(
            request, id: FinishID(scope: lifetime.scope, match: matchID), at: Date(),
            seed: configuration.seed ?? UInt64.random(in: 1...UInt64.max),
            games: catalog.map(\.descriptor), roster: roster, readyBots: available,
            candidate: candidate, modifiers: { catalog[$0].availableModifiers(participantCount: $1) },
            results: &proposedResults
        ), let gameIndex = catalog.firstIndex(where: { $0.descriptor.id == match.gameID }) else { return }
        guard gameAdapter.attach(catalog[gameIndex], match: match, inputs: host.inputs,
                                 useLocalBots: botDirector.provider == .local, sink: {
            [weak self] id, batch in self?.handleGame(batch, id: id)
        }) else { return }
        series = proposedSeries
        results = proposedResults
        menuSelection = gameIndex
        pendingModifier = nil
        botDifficultyChange = nil
        clearReadiness()
        for delivery in controllerDeliveries.values { delivery.clearCues() }
        participation.beginMatch()
        phase = .playing
        statusMessage = "Match in progress"
        requestLayoutBroadcast()
        gameAdapter.activate(match.id)
    }

    private func handleGame(_ batch: [GameEvent], id: FinishID) {
        events.send { [self] in
            processGameEvents(batch, matchID: id.match, lifecycleGeneration: id.scope.run)
        }
    }

    private func processGameEvents(_ events: [GameEvent], matchID: UUID, lifecycleGeneration: UUID) {
        guard isCurrentMatch(matchID, lifecycleGeneration: lifecycleGeneration) else { return }
        var needsLayout = false
        var completion: GameOutcome?
        var haptics: [(PlayerID, HapticPattern)] = []
        var deviceCues: [(PlayerID, DeviceCue)] = []
        for event in events {
            switch event {
            case .audio(let cue):
                sounds?.play(cue)
            case let .haptic(playerID, pattern):
                haptics.append((playerID, pattern))
            case let .deviceCue(playerID, cue):
                deviceCues.append((playerID, cue))
            case .eliminated(let playerID):
                if let participant = currentParticipants.first(where: { $0.player.id == playerID }) {
                    participation.eliminate(participant.controllerID)
                }
                needsLayout = true
            case .completed(let outcome):
                if completion == nil { completion = outcome }
            }
        }
        for (playerID, pattern) in haptics {
            guard let participant = currentParticipants.first(where: { $0.player.id == playerID }),
                  livePlayer(for: participant)?.isConnected == true else { continue }
            enqueueCue(.haptic(pattern), to: playerID)
        }
        for (playerID, cue) in deviceCues {
            guard let participant = currentParticipants.first(where: { $0.player.id == playerID }),
                  livePlayer(for: participant)?.isConnected == true else { continue }
            enqueueCue(.deviceCue(cue), to: playerID)
        }
        if let completion {
            finishMatch(completion, matchID: matchID, lifecycleGeneration: lifecycleGeneration)
        } else if needsLayout {
            requestLayoutBroadcast()
        }
    }

    private func admissions(for participants: [GameParticipant]) -> [ControllerID: UUID] {
        participants.reduce(into: [:]) { map, participant in
            map[participant.controllerID] = flow.roster.admissionID(for: participant.controllerID)
        }
    }

    @discardableResult
    private func finishMatch(
        _ outcome: GameOutcome, matchID: UUID, lifecycleGeneration: UUID
    ) -> HistoryQueue.Ticket? {
        guard isCurrentMatch(matchID, lifecycleGeneration: lifecycleGeneration),
              games.indices.contains(menuSelection) else { return nil }
        let scope = lifetime.scope
        var livePlayers = liveCupPlayers()
        for participant in currentParticipants {
            if let live = livePlayer(for: participant) { livePlayers[participant.controllerID] = live }
        }
        guard let pending = results.finish(
            FinishID(scope: scope, match: matchID), outcome: outcome, endedAt: Date(), livePlayers: livePlayers
        ) else { return nil }

        pendingModifier = pending.ledger == nil ? resolveVote(in: games[menuSelection]) : nil
        phase = .finishing(outcome)
        gameAdapter.detach()
        requestLayoutBroadcast()
#if DEBUG
        let matchCheckpoint = finishMatchCheckpointForTesting
        let cupCheckpoint = finishCupCheckpointForTesting
#else
        let matchCheckpoint: (@MainActor () async -> Void)? = nil
        let cupCheckpoint: (@MainActor () async -> Void)? = nil
#endif
        return records.submit(
            pending.batch, afterMatch: matchCheckpoint, afterCup: cupCheckpoint,
            installMatch: { [self] in isCurrentLifecycle(scope.run) },
            installCup: { [self] in lifetime.scope.party == scope.party }
        ) { [self] receipt in
            events.send { [self] in applyReceipt(receipt) }
        }
    }

    private func applyReceipt(_ receipt: FinishReceipt) {
        let current = admissions(for: currentParticipants)
        for effect in results.receive(receipt, admissions: current) {
            switch effect {
            case .deliver(let live):
                for player in players where player.isConnected {
                    _ = delivery(for: player.id, live: live)
                }
            case .publishMatch(let pending):
                series.publish(pending, roster: flow.roster)
                updateBotDifficulty(
                    after: pending.outcome, participants: pending.participants, gameID: pending.batch.match.gameID
                )
                if pending.batch.cup == nil {
                    phase = pending.ledger == nil ? .gameOver(pending.outcome) : .cupStandings(pending.outcome)
                    refreshAfterMatch()
                }
            case .matchConflict:
                resetCup()
                pendingModifier = nil
                historySelection = historyRecords.firstIndex { $0.id == receipt.id.match } ?? 0
                phase = .history
                statusMessage = "This match already has a different result. Kept the saved result."
                refreshAfterMatch()
            case .publishCup(let record):
                phase = .cupComplete(record)
                let champions = record.champions
                statusMessage = champions.count > 1
                    ? "\(champions.count) players share the Party Cup title"
                    : champions.first.map { "\($0.displayName) won the Party Cup" } ?? "Party Cup complete"
                refreshAfterMatch()
            }
        }
    }

    private func refreshAfterMatch() {
        clearReadiness()
        requestLayoutBroadcast()
        requestBotReconciliation()
    }

    private func liveCupPlayers() -> [ControllerID: PlayerInfo] {
        Dictionary(uniqueKeysWithValues: cupParticipants.compactMap { participant in
            livePlayer(for: participant).map { (participant.controllerID, $0) }
        })
    }

    private func resetCup() {
        series.resetCup()
        cupSetupSelection = 0
    }

    private func updateBotDifficulty(
        after outcome: GameOutcome,
        participants: [GameParticipant],
        gameID: String
    ) {
        if let message = botDirector.updateDifficulty(after: outcome, participants: participants, gameID: gameID) {
            statusMessage = message
        }
    }

    private func isCurrentMatch(_ matchID: UUID, lifecycleGeneration: UUID) -> Bool {
        isStarted && self.lifecycleGeneration == lifecycleGeneration
            && currentMatchID == matchID && phase == .playing
    }

    private func isCurrentLifecycle(_ lifecycleGeneration: UUID) -> Bool {
        isStarted && self.lifecycleGeneration == lifecycleGeneration
    }

    private func livePlayer(for participant: GameParticipant) -> PlayerInfo? {
        guard let owner = flow.roster.member(for: participant.player.id),
              owner.controllerID == participant.controllerID else { return nil }
        if case .playing(let match) = results.progress,
           let admission = match.admissions[participant.controllerID], admission != owner.admissionID { return nil }
        if case .finishing(let finish) = results.progress,
           let admission = finish.admissions[participant.controllerID], admission != owner.admissionID { return nil }
        return owner.player
    }

    private func role(for playerID: PlayerID) -> PlayerRole? {
        guard phase == .playing, let match = gameAdapter.match else { return nil }
        return participation.role(of: playerID, in: match, roster: flow.roster, order: turnOrder)
    }

    private func resolveVote(in game: any PartyGame) -> GameModifierDescriptor? {
        participation.resolve(
            choices: game.availableModifiers(participantCount: currentParticipants.count), seed: currentMatchSeed
        )
    }

    private func addReaction(_ emoji: String, from playerID: PlayerID) {
        guard let burst = participation.react(emoji, from: playerID, id: UUID(), now: presentationNow()) else { return }
        reactionTasks[burst.id] = Task { [weak self] in
            do { try await Task.sleep(until: burst.expires, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.events.send {
                self.participation.expire(burst, now: ContinuousClock().now)
                self.reactionTasks.removeValue(forKey: burst.id)
            }
        }
    }

    @discardableResult
    func storeVoteIfChanged(
        _ modifierID: String, from playerID: PlayerID, now suppliedNow: ContinuousClock.Instant? = nil
    ) -> Bool {
        guard games.indices.contains(menuSelection) else { return false }
        let choices = games[menuSelection].availableModifiers(participantCount: currentParticipants.count)
        return participation.vote(modifierID, from: playerID, choices: choices, now: suppliedNow ?? ContinuousClock().now)
    }

    func layout(for playerID: PlayerID) -> PartyBoxCore.ControllerLayout {
        let snapshot = projection
        var capture: MatchScreen?
        if let id = snapshot.match?.id, snapshot.role(for: playerID) == .active,
           let owner = snapshot.flow.roster.member(for: playerID), gameAdapter.match?.id == id,
           let screen = currentSession?.controllerScreen(for: playerID) {
            capture = MatchScreen(match: id, revision: snapshot.flow.roster.revision, owner: owner, screen: screen)
        }
        return snapshot.layout(for: playerID, capture: capture)
    }

    private func encodedLayoutPresentation(_ layout: PartyBoxCore.ControllerLayout, for playerID: PlayerID) -> Data? {
        do {
            return try PartyBoxWireCodec.encode(HostPresentation.layout(layout))
        } catch {
            logger.error("Controller layout exceeded the application payload limit: \(error.localizedDescription, privacy: .public)")
            let fallback: PartyBoxCore.ControllerLayout
            if case .game(let envelope) = layout {
                fallback = projection.unavailableGameLayout(gameID: envelope.gameID)
            } else {
                fallback = projection.lobbyLayout(for: playerID)
            }
            do {
                return try PartyBoxWireCodec.encode(HostPresentation.layout(fallback))
            } catch {
                logger.fault("Could not encode the controller layout fallback: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    private func requestLayoutBroadcast() {
        guard isStarted else { return }
#if DEBUG
        layoutBroadcastRequestCountForTesting += 1
#endif
        for (controllerID, delivery) in controllerDeliveries
        where host.applicationConnectionID(for: delivery.playerID) != delivery.connectionID {
            controllerDeliveries.removeValue(forKey: controllerID)?.cancel()
        }
        for player in players where player.isConnected {
            delivery(for: player.id)?.needsLayout = true
        }
    }

    private func requestRosterBroadcast() {
        let roster = players
        for player in roster where player.isConnected {
            delivery(for: player.id)?.roster = roster
        }
    }

    private func enqueueCue(_ presentation: HostPresentation, to playerID: PlayerID) {
        delivery(for: playerID)?.enqueueCue(presentation)
    }

    private func matchPresentation(_ record: MatchRecord, for controllerID: ControllerID) -> HostPresentation {
        let personal = PersonalMatchRecord(record: record, controllerID: controllerID)
        return record.participants.contains { $0.outcome == .draw } ? .matchDrawn(personal) : .matchCompleted(personal)
    }

    private func delivery(for playerID: PlayerID, live: ResultReference? = nil) -> ControllerDelivery? {
        guard isStarted, let member = flow.roster.member(for: playerID),
              let connection = member.connectionID else { return nil }
        let controller = member.controllerID
        let recipient = ResultRecipient(controller: controller, admission: member.admissionID, connection: connection)
        if let current = controllerDeliveries[controller] {
            if current.recipient == recipient && current.generation == lifecycleGeneration {
                if live != nil { current.enqueue(results.claim(for: recipient), live: live) }
                return current
            }
            current.cancel()
        }
        let worker = ControllerDelivery(
            playerID: playerID, recipient: recipient, generation: lifecycleGeneration, now: presentationNow
        )
        worker.enqueue(results.claim(for: recipient), live: live)
        if worker.hasReplay {
            worker.roster = players
            worker.needsLayout = true
        }
        controllerDeliveries[controller] = worker
        worker.start(self)
        return worker
    }

    func owns(_ worker: ControllerDelivery) -> Bool {
        let recipient = worker.recipient
        guard isCurrentLifecycle(worker.generation),
              controllerDeliveries[recipient.controller] === worker,
              let owner = flow.roster.member(for: worker.playerID),
              owner.controllerID == recipient.controller, owner.admissionID == recipient.admission,
              owner.connectionID == recipient.connection else { return false }
        return host.applicationConnectionID(for: worker.playerID) == recipient.connection
    }

    func retire(_ worker: ControllerDelivery) {
        let controller = worker.recipient.controller
        if controllerDeliveries[controller] === worker { controllerDeliveries.removeValue(forKey: controller) }
    }

    func resolve(_ reference: ResultReference, for recipient: ResultRecipient) -> HostPresentation? {
        switch reference {
        case .match(let id):
            guard records.containsMatch(id: id),
                  let record = historyRecords.first(where: { $0.id == id }),
                  record.participants.contains(where: { $0.controllerID == recipient.controller }) else { return nil }
            return matchPresentation(record, for: recipient.controller)
        case .cup(let id):
            guard records.containsCup(id: id),
                  let record = cupRecords.first(where: { $0.id == id }),
                  let personal = PersonalCupRecord(record: record, controllerID: recipient.controller) else { return nil }
            return .cupCompleted(personal)
        }
    }

    func send(_ presentation: HostPresentation, through worker: ControllerDelivery) async -> Bool {
        let payload: Data?
        if case .layout(let layout) = presentation {
            payload = encodedLayoutPresentation(layout, for: worker.playerID)
        } else {
            payload = try? PartyBoxWireCodec.encode(presentation)
        }
        guard let payload else { return true }
        return await host.sendApplication(payload, to: worker.playerID, matchingConnectionID: worker.connectionID)
    }

    private func recoverFromHostEventStreamEnding(generation: UUID, cancelConsumer: Bool) async {
        guard isStarted, lifecycleGeneration == generation else { return }
        let preservedHostInstanceID = host.hostInstanceID
        let recoveryGeneration = lifetime.end(preservingParty: true)
        results.changeScope(to: lifetime.scope)
        let consumer = hostEventsTask
        hostEventsTask = nil
        if cancelConsumer { consumer?.cancel() }
        let botsToStop = prepareRuntimeForShutdown()
        statusMessage = "Restarting after a host event overload…"
        await host.stop()
        await stopBotsConcurrently(botsToStop)
        guard !isStarted, lifecycleGeneration == recoveryGeneration else { return }
        await start(preservingHostInstanceID: preservedHostInstanceID)
    }

    private func stopBotsConcurrently(_ bots: [PartyClient]) async {
        await withTaskGroup(of: Void.self) { group in
            for bot in bots {
                group.addTask { await bot.stop() }
            }
        }
    }

    private func prepareRuntimeForShutdown() -> [PartyClient] {
        botInputTask?.cancel()
        botInputTask = nil
        botReconciliationOperation?.task.cancel()
        botReconciliationOperation = nil
        soundPreparationTask?.cancel()
        soundPreparationTask = nil
        sounds?.shutdown()
        sounds = nil
        let botsToStop = botDirector.takeBotsForShutdown()
        resetRuntime()
        return botsToStop
    }

    private func resetRuntime() {
        flow.reset()
        membershipGap = false
        wake.stop()
        reactionTasks.values.forEach { $0.cancel() }
        reactionTasks.removeAll()
        for delivery in controllerDeliveries.values { delivery.cancel() }
        controllerDeliveries.removeAll()
        series = MatchSeries()
        gameAdapter.detach()
        statusMessage = "Starting local party…"
        resetCup()
        botsNeedReconciliation = false
        participation = Participation()
        pendingModifier = nil
        botDifficultyChange = nil
        confirmsHistoryClear = false
#if DEBUG
        startCheckpointForTesting = nil
        finishMatchCheckpointForTesting = nil
        finishCupCheckpointForTesting = nil
        botDirector.afterConnectForTesting = nil
        botDirector.afterFailedJoinStopForTesting = nil
        botDrainFinishedForTesting = nil
#endif
    }

    private func prepareSounds(generation: UUID) {
        guard !configuration.disableEffects,
              sounds == nil,
              soundPreparationTask == nil else { return }
        soundPreparationTask = Task { @MainActor [weak self] in
            let prepared = await ArcadeSoundPlayer.prepare()
            guard let self,
                  !Task.isCancelled,
                  self.isStarted,
                  self.lifecycleGeneration == generation else { return }
            self.sounds = prepared
            self.soundPreparationTask = nil
        }
    }

#if DEBUG
    func encodedLayoutPresentationForTesting(_ layout: PartyBoxCore.ControllerLayout, for playerID: PlayerID) -> Data? {
        encodedLayoutPresentation(layout, for: playerID)
    }

    func addReactionForTesting(_ emoji: String, from playerID: PlayerID) {
        addReaction(emoji, from: playerID)
    }

    func handleGameEventsForTesting(_ events: [GameEvent]) {
        guard let id = gameAdapter.match?.id else { return }
        handleGame(events, id: id)
    }

    private struct SimulatedStartFailure: LocalizedError {
        var errorDescription: String? { "Simulated start failure" }
    }

    func simulateSuspendedStartFailureForTesting(
        cleanup: @escaping @MainActor () async -> Void
    ) async {
        let generation = lifetime.begin(recovering: false)
        await handleStartFailure(
            SimulatedStartFailure(),
            generation: generation,
            cleanup: cleanup
        )
    }

    func simulateHostEventStreamEndingForTesting() async {
        await host.simulateTransportEventStreamOverflowForTesting()
    }

    func appendHistoryForTesting(_ record: MatchRecord) async {
        await records.appendMatch(record)
    }

    func appendCupHistoryForTesting(_ record: CupRecord) async {
        await records.appendCup(record)
    }

    var historyOperationIDForTesting: UUID? { records.historyOperationIDForTesting }

    func setBeforeInstallingHistoryForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        records.beforeInstallingHistoryForTesting = checkpoint
    }

    func setStartCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        startCheckpointForTesting = checkpoint
    }

    func decisionsForTesting(_ controller: ControllerID) -> UInt64 {
        botDirector.decisionCounts[controller, default: 0]
    }

    var hasHostEventConsumerForTesting: Bool {
        hostEventsTask != nil
    }

    func setFinishMatchCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        finishMatchCheckpointForTesting = checkpoint
    }

    func setFinishCupCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        finishCupCheckpointForTesting = checkpoint
    }

    func setBotConnectCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        botDirector.afterConnectForTesting = checkpoint
    }

    func setBotFailedJoinStopCheckpointForTesting(_ checkpoint: (@MainActor () async -> Void)?) {
        botDirector.afterFailedJoinStopForTesting = checkpoint
    }

    func setBotDrainFinishedForTesting(_ callback: (@MainActor (UUID) -> Void)?) {
        botDrainFinishedForTesting = callback
    }

    var botReconciliationIDForTesting: UUID? {
        botReconciliationOperation?.id
    }

    func setNextCupIDForTesting(_ id: UUID?) { nextCupIDForTesting = id }

    var matchStartForTesting: MatchStart? {
        guard case .playing(let match) = results.progress else { return nil }
        return match
    }

    func finishCurrentMatchForTesting(_ outcome: GameOutcome) async {
        guard let currentMatchID else { return }
        let ticket = finishMatch(outcome, matchID: currentMatchID, lifecycleGeneration: lifecycleGeneration)
        await ticket?.wait()
    }

    func isLiveParticipantForTesting(_ participant: GameParticipant) -> Bool {
        livePlayer(for: participant) != nil
    }

    func controlStatusForTesting(_ playerID: PlayerID) -> PartyControlStatus {
        projection.controlStatus(for: playerID)
    }

    func currentGameControllerScreenForTesting(_ playerID: PlayerID) -> ControllerScreen? {
        currentSession?.controllerScreen(for: playerID)
    }

    var botInputFramesSentForTesting: UInt64 {
        bots.values.reduce(0) { $0 + $1.inputFramesSent }
    }

    var botParticipantCountForTesting: Int {
        currentParticipants.count { $0.player.kind == .bot }
    }

    var readyBotClientCountForTesting: Int {
        bots.values.count { $0.player?.kind == .bot }
    }

    var botClientsForTesting: [PartyClient] {
        Array(bots.values)
    }

    var botInputFramesAppliedForTesting: UInt64 {
        let botIDs = Set(currentParticipants.filter { $0.player.kind == .bot }.map { $0.player.id })
        return host.inputs.activitySnapshot()
            .filter { botIDs.contains($0.playerID) }
            .reduce(0) { $0 + $1.acceptedFrameCount }
    }

    func updateBotDifficultyForTesting(
        outcome: GameOutcome,
        participants: [GameParticipant],
        gameID: String = "pong"
    ) {
        updateBotDifficulty(after: outcome, participants: participants, gameID: gameID)
    }

    func setBotDifficultyForTesting(_ difficulty: GameBotDifficulty, gameID: String = "pong") {
        botDirector.setDifficulty(difficulty, for: gameID)
    }

    private func applyFixture(scenario: String) {
        resetRuntime()
        let names = ["Ada", "Grace", "Katherine", "Bot 1"]
        let players = names.indices.map { index in
            let id = PlayerID(UInt8(index))
            return PlayerInfo(
                id: id,
                displayName: names[index],
                colorHex: PlayerPalette.color(for: id),
                kind: index == 3 ? .bot : .human
            )
        }
        let fixturePlayers = scenario == "empty-lobby" ? [] : players
        host.configureFixture(hostName: configuration.hostName ?? "UI Test PartyBox", players: fixturePlayers)
        botFillTarget = fixturePlayers.contains(where: { $0.kind == .bot }) ? 1 : 0
        let fixtureParticipants = fixturePlayers.map { player in
            GameParticipant(player: player, controllerID: ControllerID())
        }
        let members = fixtureParticipants.map {
            HostMember(player: $0.player, controllerID: $0.controllerID, admissionID: UUID(), connectionID: nil)
        }
        let commit = MembershipCommit(revision: 1, previous: [], members: members)
        flow.roster.apply(commit)
        series.observe(commit)
        readyPlayerIDs = Set(fixturePlayers.filter { $0.kind == .human && $0.id != captainID }.prefix(1).map(\.id))
        switch scenario {
        case "menu": phase = .gameMenu
        case "four-way-match", "snake-pit-match", "last-light-match", "bumper-brawl-match", "paint-rush-match",
             "sky-hop-match", "hot-fuse-match", "cash-chase-match", "cup-final-match":
            let gameID = [
                "four-way-match": "pong",
                "snake-pit-match": "snake-pit",
                "last-light-match": "last-light",
                "bumper-brawl-match": "bumper-brawl",
                "paint-rush-match": "paint-rush",
                "sky-hop-match": "sky-hop",
                "hot-fuse-match": "hot-fuse",
                "cash-chase-match": "cash-chase",
                "cup-final-match": "cash-chase",
            ][scenario]
            guard let gameID, let gameIndex = games.firstIndex(where: { $0.descriptor.id == gameID }) else {
                assertionFailure("Missing game for UI fixture \(scenario)")
                return
            }
            menuSelection = gameIndex
            if scenario == "cup-final-match" {
                let games = ["pong", "sky-hop", "cash-chase"]
                let ledger = CupLedger(id: UUID(), games: games, participants: fixtureParticipants)
                series.installFixture(games: games, ledger: ledger, event: 2)
            }
            let match = MatchStart(
                id: FinishID(scope: lifetime.scope, match: UUID()), gameID: gameID,
                title: games[gameIndex].descriptor.title, startedAt: Date(), modifier: nil,
                participants: fixtureParticipants, admissions: admissions(for: fixtureParticipants),
                cup: series.cup, eventIndex: cupEventIndex, seed: configuration.seed ?? 42
            )
            guard gameAdapter.attach(games[gameIndex], match: match, inputs: host.inputs, sink: { _, _ in }) else { return }
            results.start(match)
            phase = .playing
            gameAdapter.activate(match.id)
        case "cup-setup":
            series.installFixture(games: ["pong", "sky-hop"])
            cupSetupSelection = 2
            phase = .cupSetup
        case "cup-standings":
            let games = ["pong", "sky-hop", "cash-chase"]
            let ledger = CupLedger(
                id: UUID(), games: games, participants: fixtureParticipants,
                points: Dictionary(uniqueKeysWithValues: fixtureParticipants.enumerated().map {
                    ($0.element.controllerID, 8 - $0.offset)
                }),
                wins: Dictionary(uniqueKeysWithValues: fixtureParticipants.prefix(1).map { ($0.controllerID, 1) })
            )
            series.installFixture(games: games, ledger: ledger)
            phase = .cupStandings(.init(
                title: "EVENT 1 COMPLETE", subtitle: "Sky Hop complete",
                winner: fixturePlayers.first?.id,
                playerOutcomes: fixturePlayers.map {
                    .init(playerID: $0.id, outcome: $0.id == fixturePlayers.first?.id ? .won : .lost)
                },
                metrics: []
            ))
        case "cup-complete":
            menuSelection = menuLayout.cupMenuIndex
            botDifficultyChange = "BOT DIFFICULTY INCREASED TO HARD"
            let standings = fixtureParticipants.enumerated().map { index, participant in
                CupStandingRecord(
                    controllerID: participant.controllerID,
                    displayName: participant.player.displayName,
                    colorHex: participant.player.colorHex,
                    kind: participant.player.kind,
                    rank: index + 1,
                    points: 18 - (index * 3),
                    eventWins: index == 0 ? 2 : 0
                )
            }
            phase = .cupComplete(.init(
                endedAt: Date(),
                gameIDs: ["pong", "sky-hop", "cash-chase"],
                matchRecordIDs: [],
                standings: standings
            ))
        case "game-over":
            botDifficultyChange = "BOT DIFFICULTY INCREASED TO HARD"
            phase = .gameOver(.init(
                title: "P1 ADA WINS", subtitle: "Select to play again", winner: PlayerID(0),
                playerOutcomes: fixturePlayers.map { .init(playerID: $0.id, outcome: $0.id == PlayerID(0) ? .won : .lost) },
                metrics: [.init(id: "paddle-hits", label: "Paddle hits", value: "27")]
            ))
        case "history": phase = .history
        case "cup-history":
            records.installCupFixture(.init(endedAt: Date(), gameIDs: [], matchRecordIDs: [], standings: []))
            phase = .history
        default: phase = .lobby
        }
    }
#endif
}
