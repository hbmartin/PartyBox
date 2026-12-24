import Dependencies
import Foundation
import Network
import PartyBoxCore
import PartyGameRuntime
import PartyGames
import PartySession
import SpriteKit
import Testing
@testable import PartyBox
@testable import PartyNet

@Suite("PartyBox host integration")
@MainActor
struct PartyBoxTests {
    private final class FixtureBundleMarker {}
    private let bottom = PlayerID(0)
    private let top = PlayerID(1)

    @Test func infoPlistDeclaresTheAdvertisedBonjourService() throws {
        let services = try #require(
            Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        )
        #expect(services.contains(PartyBoxNetwork.serviceType))
        #expect(PartyHostConfiguration.partyBox.bonjourServiceType == PartyBoxNetwork.serviceType)
    }

    @MainActor
    private final class CleanupGate {
        private(set) var isWaiting = false
        private var continuation: CheckedContinuation<Void, Never>?
        private var isReleased = false

        func wait() async {
            if isReleased { return }
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            isReleased = true
            continuation?.resume()
            continuation = nil
        }
    }

    private enum InjectedDiagnosticsError: Error {
        case failed
    }

    enum HistoryClearFailure: CaseIterable {
        case none, matches, cups
    }

    enum HistoryClearQueue: CaseIterable {
        case live, replay
    }

    enum CupReplayReturn: CaseIterable {
        case sameAdmission, memoryOnly, freshAdmission, overloadRecovery, explicitRestart, overloadDuringHistoryClear
    }

    enum CupSaveCheckpoint: CaseIterable {
        case finalMatch, cup
    }

    private actor LobbyLayoutWriteFault {
        private var isArmed = false
        private(set) var didFail = false

        func arm() { isArmed = true }

        func shouldFail(_ message: HostMessage) -> Bool {
            guard isArmed, case .application(let payload) = message,
                  let presentation = try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload),
                  case .layout(.lobby) = presentation else { return false }
            isArmed = false
            didFail = true
            return true
        }
    }

    private actor ControllerConnection {
        let displayName: String
        let welcomeNumber: Int
        private var welcomes = 0
        private var matchedConnection: ObjectIdentifier?

        init(displayName: String, welcomeNumber: Int = 1) {
            self.displayName = displayName
            self.welcomeNumber = welcomeNumber
        }

        func matches(_ connection: ObjectIdentifier, sending message: HostMessage) -> Bool {
            if case .welcome(let welcome) = message, welcome.player.displayName == displayName {
                welcomes += 1
                if welcomes == welcomeNumber { matchedConnection = connection }
            }
            return matchedConnection == connection
        }
    }

    @MainActor
    private final class PresentationLog {
        private(set) var presentations: [HostPresentation] = []

        var latest: ControllerLayout? {
            for case .layout(let layout) in presentations.reversed() { return layout }
            return nil
        }

        var menuSelections: [Int] {
            presentations.compactMap {
                guard case .layout(.menu(let menu)) = $0 else { return nil }
                return menu.selected
            }
        }

        var roster: [PlayerInfo]? {
            for case .roster(let players) in presentations.reversed() { return players }
            return nil
        }

        var resultIDs: [UUID] {
            presentations.compactMap {
                switch $0 {
                case .matchCompleted(let record), .matchDrawn(let record): record.id
                case .cupCompleted(let record): record.id
                default: nil
                }
            }
        }

        var cupResults: [PersonalCupRecord] {
            presentations.compactMap {
                guard case .cupCompleted(let record) = $0 else { return nil }
                return record
            }
        }

        var cueIDs: [UUID] {
            presentations.compactMap {
                guard case .deviceCue(let cue) = $0 else { return nil }
                return cue.id
            }
        }

        func observe(_ client: PartyClient) -> Task<Void, Never> {
            let events = client.events
            return Task { [weak self] in
                for await event in events {
                    guard case .application(let payload) = event,
                          let presentation = try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload) else { continue }
                    self?.presentations.append(presentation)
                }
            }
        }

        nonisolated static func menu(in message: HostMessage) -> MenuLayout? {
            guard case .layout(.menu(let menu))? = decode(message) else { return nil }
            return menu
        }

        nonisolated static func decode(_ message: HostMessage) -> HostPresentation? {
            guard case .application(let payload) = message else { return nil }
            return try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload)
        }
    }

    @Test func hostLaunchArgumentsAreDeterministicAndBounded() {
        let configuration = HostLaunchConfiguration(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "four-way-match",
            "--disable-animations", "--disable-effects", "--seed", "42",
            "--host-name", "Automation Host", "--bot-count", "99", "--fail-diagnostics-export",
        ])

        #expect(configuration.isUITesting)
        #expect(configuration.scenario == "four-way-match")
        #expect(configuration.disableAnimations)
        #expect(configuration.disableEffects)
        #expect(configuration.seed == 42)
        #expect(configuration.hostName == "Automation Host")
        #expect(configuration.botCount == PartyNetConstants.maximumControllers)
        #expect(configuration.failDiagnosticsExport)
    }

    @Test func inProcessBotsRequireOptInAndNeverOverrideLoopbackDiagnostics() {
        let defaults = HostLaunchConfiguration(arguments: ["PartyBox"])
        let local = HostLaunchConfiguration(arguments: ["PartyBox", "--local-bots"])
        let diagnostic = HostLaunchConfiguration(arguments: ["PartyBox", "--local-bots", "--bot-count", "8"])
        #expect(defaults.botProvider == .loopback)
        #expect(local.botProvider == .local)
        #expect(local.botCount == 0)
        #expect(diagnostic.botProvider == .loopback)
        #expect(diagnostic.botCount == 8)
    }

    @Test func hostLaunchArgumentsDoNotForceAProductionSeed() {
        let configuration = HostLaunchConfiguration(arguments: [
            "PartyBox", "--fail-diagnostics-export",
        ])
        #expect(configuration.seed == nil)
        #expect(!configuration.failDiagnosticsExport)
    }

    @Test func hostDiagnosticsExportPropagatesFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(
                configuration: .init(arguments: [
                    "PartyBox", "--ui-testing", "--disable-effects", "--fail-diagnostics-export",
                ]),
                diagnosticsExporter: { _ in throw InjectedDiagnosticsError.failed }
            )

            await #expect(throws: InjectedDiagnosticsError.self) {
                try await coordinator.makeRedactedDiagnosticsFile()
            }
            await coordinator.stop()
        }
    }

    @Test func hostDiagnosticsExportUsesTheDefaultExporter() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"])
            )
            let export = try await coordinator.makeRedactedDiagnosticsFile()
            defer { try? FileManager.default.removeItem(at: export.url) }

            #expect(FileManager.default.fileExists(atPath: export.url.path))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let report = try decoder.decode(
                HostCoordinator.DiagnosticsReport.self,
                from: Data(contentsOf: export.url)
            )
            #expect(report.role == "host")

            await export.release()
            await coordinator.stop()
        }
    }

    #if os(macOS)
    @Test func applicationLifecycleStopsTheHostFromAnUncancelledTask() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let lifecycle = PartyBoxApplicationLifecycle(coordinator: coordinator)
            await lifecycle.start().value
            #expect(coordinator.host.port != nil)

            await lifecycle.stop()

            #expect(coordinator.host.port == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: CupSaveCheckpoint.allCases)
    func applicationTerminationWaitsForFinalCupSave(checkpoint: CupSaveCheckpoint) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let matchArchive = directory.appendingPathComponent("history.json")
        let cupArchive = directory.appendingPathComponent("cups-v1.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let coordinator = HostCoordinator(
            configuration: .init(arguments: ["PartyBox", "--scenario", "cup-final-match", "--disable-effects"]),
            historyFileURL: matchArchive
        )
        let lifecycle = PartyBoxApplicationLifecycle(coordinator: coordinator)
        let pendingSave = CleanupGate()

        try await withHostCleanup(coordinator, gates: [pendingSave]) {
            await lifecycle.start().value
            try #require(coordinator.phase == .playing)
            let players = coordinator.host.players
            let winner = try #require(players.first?.id)
            switch checkpoint {
            case .finalMatch: coordinator.setFinishMatchCheckpointForTesting { await pendingSave.wait() }
            case .cup: coordinator.setFinishCupCheckpointForTesting { await pendingSave.wait() }
            }
            coordinator.handleGameEventsForTesting([.completed(gameOutcome(for: players, winner: winner))])
            try await waitUntil { pendingSave.isWaiting }

            let appendOperation = try #require(coordinator.historyOperationIDForTesting)
            let savedMatches = await JSONRecordStore<MatchRecord>(fileURL: matchArchive).all()
            try #require(savedMatches.count == 1)
            // The Cup checkpoint runs after its write, so quitting must still wait for the rest of the operation.
            let cupsBeforeQuit = await JSONRecordStore<CupRecord>(fileURL: cupArchive).all()
            try #require(cupsBeforeQuit.count == (checkpoint == .cup ? 1 : 0))

            let termination = ApplicationTerminationGate()
            var replyCount = 0
            var cupExistedAtReply = false
            #expect(termination.begin(
                timeout: .seconds(10),
                shutdown: { await lifecycle.stop() },
                reply: {
                    replyCount += 1
                    cupExistedAtReply = FileManager.default.fileExists(atPath: cupArchive.path)
                }
            ) == .started)
            try await waitUntil {
                if replyCount > 0 { return true }
                guard let operation = coordinator.historyOperationIDForTesting else { return false }
                return operation != appendOperation
            }
            #expect(replyCount == 0)

            pendingSave.release()
            try await waitUntil { replyCount > 0 && coordinator.historyOperationIDForTesting == nil }
            #expect(replyCount == 1)
            #expect(cupExistedAtReply)
            let savedCups = await JSONRecordStore<CupRecord>(fileURL: cupArchive).all()
            #expect(savedCups.map(\.matchRecordIDs) == [savedMatches.map(\.id)])
            // The stopped session keeps the saved Cup but must not install or announce it.
            #expect(coordinator.cupRecords.isEmpty)
            if case .cupComplete = coordinator.phase {
                Issue.record("A Cup saved during termination must not publish its completion")
            }
            // Using the gate here keeps it alive for its weakly captured tasks, and shows that it replied once.
            #expect(termination.begin(
                timeout: .seconds(1),
                shutdown: {},
                reply: { replyCount += 100 }
            ) == .alreadyFinished)
            #expect(replyCount == 1)
        }
    }

    @Test func applicationTerminationGateRepliesOnceAfterShutdown() async throws {
        let gate = ApplicationTerminationGate()
        let cleanup = CleanupGate()
        var replyCount = 0

        #expect(gate.begin(
            timeout: .seconds(1),
            shutdown: { await cleanup.wait() },
            reply: { replyCount += 1 }
        ) == .started)
        try await waitUntil { cleanup.isWaiting }
        #expect(gate.begin(
            timeout: .seconds(1),
            shutdown: {},
            reply: { replyCount += 100 }
        ) == .alreadyPending)

        cleanup.release()
        try await waitUntil { replyCount == 1 }
        #expect(gate.begin(
            timeout: .seconds(1),
            shutdown: {},
            reply: { replyCount += 100 }
        ) == .alreadyFinished)
        #expect(replyCount == 1)
    }

    @Test func applicationTerminationGateTimesOutHungShutdownAndRepliesOnce() async throws {
        let gate = ApplicationTerminationGate()
        let cleanup = CleanupGate()
        var replyCount = 0
        defer { cleanup.release() }

        #expect(gate.begin(
            timeout: .milliseconds(20),
            shutdown: { await cleanup.wait() },
            reply: { replyCount += 1 }
        ) == .started)
        try await waitUntil { cleanup.isWaiting }
        try await waitUntil { replyCount == 1 }

        cleanup.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(replyCount == 1)
    }
    #endif

    @Test func uiFixtureIsAppliedOnStartAndRestoredAfterRestart() async {
        let configuration = HostLaunchConfiguration(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "menu", "--disable-effects",
        ])
        let coordinator = HostCoordinator(configuration: configuration)

        #expect(coordinator.phase == .lobby)
        #expect(coordinator.host.players.isEmpty)

        await coordinator.start()
        #expect(coordinator.phase == .gameMenu)
        #expect(coordinator.host.players.count == 4)

        await coordinator.stop()
        #expect(coordinator.phase == .lobby)
        #expect(coordinator.host.players.isEmpty)

        await coordinator.start()
        #expect(coordinator.phase == .gameMenu)
        #expect(coordinator.host.players.count == 4)
        await coordinator.stop()
    }

    @Test func cupCompleteUIFixtureIgnoresNavigationInput() async {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-complete", "--freeze-scenario", "--disable-effects",
        ]))
        await coordinator.start()
        guard case .cupComplete = coordinator.phase else {
            Issue.record("Expected the Cup completion fixture")
            return
        }
        coordinator.perform(.back)
        coordinator.perform(.select)
        guard case .cupComplete = coordinator.phase else {
            Issue.record("Static UI fixture changed phase")
            return
        }
        await coordinator.stop()
    }

    @Test func unexpectedHostEventStreamEndingRestartsTheHost() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            await coordinator.start()
            let originalInstanceID = coordinator.host.hostInstanceID
            try #require(coordinator.host.port != nil)

            await coordinator.simulateHostEventStreamEndingForTesting()

            try await waitUntil {
                coordinator.host.port != nil
                    && coordinator.host.hostInstanceID == originalInstanceID
            }
            #expect(coordinator.statusMessage == "Ready for controllers")
            await coordinator.stop()
        }
    }

    @Test func stopDuringStartCannotInstallAStaleHostConsumer() async throws {
        let coordinator = isolatedHostCoordinator()
        let gate = CleanupGate()
        coordinator.setStartCheckpointForTesting { await gate.wait() }
        let start = Task { await coordinator.start() }
        defer {
            gate.release()
            start.cancel()
        }
        try await waitUntil { gate.isWaiting }

        await coordinator.stop()
        gate.release()
        await start.value

        #expect(coordinator.phase == .lobby)
        #expect(coordinator.host.port == nil)
        #expect(!coordinator.hasHostEventConsumerForTesting)
    }

    @Test func staleStartFailureCannotOverwriteANewerSuccessfulStart() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let gate = CleanupGate()
            let staleFailure = Task {
                await coordinator.simulateSuspendedStartFailureForTesting {
                    await gate.wait()
                }
            }
            defer { staleFailure.cancel() }
            try await waitUntil { gate.isWaiting }

            await coordinator.start()
            #expect(coordinator.host.port != nil)
            #expect(coordinator.statusMessage == "Ready for controllers")

            gate.release()
            await staleFailure.value
            #expect(coordinator.statusMessage == "Ready for controllers")
            await coordinator.stop()
        }
    }

    @Test func unchangedVotesDoNotRecomputeTalliesAndModifierTitlesAreResolved() {
        let coordinator = isolatedHostCoordinator()
        let playerID = PlayerID(7)
        let now = ContinuousClock().now

        #expect(coordinator.storeVoteIfChanged("fast-ball", from: playerID, now: now))
        #expect(!coordinator.storeVoteIfChanged("fast-ball", from: playerID, now: now))
        #expect(!coordinator.storeVoteIfChanged("unknown", from: playerID, now: now))
        #expect(!coordinator.storeVoteIfChanged(
            "big-paddles", from: playerID, now: now.advanced(by: .milliseconds(249))
        ))
        #expect(coordinator.voteTallies == ["fast-ball": 1])
        #expect(coordinator.displayedVoteTallies == [
            VoteTallyPresentation(id: "fast-ball", title: "FAST BALL", count: 1),
        ])

        #expect(coordinator.storeVoteIfChanged(
            "big-paddles", from: playerID, now: now.advanced(by: .milliseconds(250))
        ))
        #expect(coordinator.displayedVoteTallies == [
            VoteTallyPresentation(id: "big-paddles", title: "BIG PADDLES", count: 1),
        ])
    }

    @Test func reactionCoordinatesAreStableForEachBurstIdentity() throws {
        let id = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let burst = ReactionBurst(id: id, emoji: "🔥")

        #expect(burst.positionOffsets.horizontal == 66)
        #expect(burst.positionOffsets.vertical == 5)
    }

    @Test func retainedHistoryIndexesFollowLoadAppendAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let matchArchive = directory.appendingPathComponent("history.json")
        let cupArchive = directory.appendingPathComponent("cups-v1.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let matches = [10.0, 20.0].map { time in
            MatchRecord(gameID: "pong", gameTitle: "Pong", endedAt: Date(timeIntervalSince1970: time),
                        durationSeconds: 5, modifierTitle: nil, participants: [], metrics: [])
        }
        let cups = matches.map { match in
            CupRecord(endedAt: match.endedAt, gameIDs: [match.gameID], matchRecordIDs: [match.id], standings: [])
        }
        let savedMatch = await JSONRecordStore<MatchRecord>(fileURL: matchArchive).append(matches[0])
        let savedCup = await JSONRecordStore<CupRecord>(fileURL: cupArchive).append(cups[0])
        try #require(savedMatch.persistenceErrorDescription == nil && savedCup.persistenceErrorDescription == nil)
        let records = HostRecords(
            configuration: .init(arguments: ["PartyBox"]), historyFileURL: matchArchive, diagnosticsExporter: nil
        )
        await records.load()
        #expect(records.containsMatch(id: matches[0].id))
        #expect(records.containsCup(id: cups[0].id))
        #expect(!records.containsMatch(id: matches[1].id))
        #expect(!records.containsCup(id: cups[1].id))

        try FileManager.default.removeItem(at: matchArchive)
        try FileManager.default.createDirectory(at: matchArchive, withIntermediateDirectories: false)
        await records.appendMatch(matches[1])
        await records.appendCup(cups[1])
        #expect(records.matchHistoryPersistenceError != nil)
        #expect(records.cupHistoryPersistenceError == nil)
        #expect(records.containsMatch(id: matches[1].id))
        #expect(records.containsCup(id: cups[1].id))

        await records.clear()
        #expect(matches.allSatisfy { records.containsMatch(id: $0.id) })
        #expect(cups.allSatisfy { !records.containsCup(id: $0.id) })

        try FileManager.default.removeItem(at: matchArchive)
        await records.clear()
        #expect(matches.allSatisfy { !records.containsMatch(id: $0.id) })
    }

    @Test func hostKeepsMemoryOnlyHistoryVisibleAndReportsPersistenceFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blockedParent = directory.appendingPathComponent("not-a-directory")
        let url = blockedParent.appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: blockedParent)
        let coordinator = HostCoordinator(
            configuration: .init(arguments: ["PartyBox", "--disable-effects"]),
            historyFileURL: url
        )
        let record = MatchRecord(
            gameID: "pong",
            gameTitle: "Pong",
            endedAt: Date(timeIntervalSince1970: 10),
            durationSeconds: 5,
            modifierTitle: nil,
            participants: [],
            metrics: []
        )

        await coordinator.appendHistoryForTesting(record)
        await coordinator.appendHistoryForTesting(record)

        #expect(coordinator.historyRecords == [record])
        #expect(coordinator.historyPersistenceError?.isEmpty == false)

        coordinator.requestHistoryClear()
        await coordinator.confirmHistoryClear()

        #expect(coordinator.historyRecords == [record])
        #expect(coordinator.historyPersistenceError?.contains("could not be cleared") == true)
    }

    @Test func successfulCupPersistenceDoesNotHideAMatchPersistenceFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let historyURL = directory.appendingPathComponent("history.json", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: historyURL, withIntermediateDirectories: true)
        let coordinator = HostCoordinator(
            configuration: .init(arguments: ["PartyBox", "--disable-effects"]),
            historyFileURL: historyURL
        )
        let controllerID = ControllerID()
        let match = MatchRecord(
            gameID: "pong",
            gameTitle: "Pong",
            endedAt: Date(timeIntervalSince1970: 20),
            durationSeconds: 5,
            modifierTitle: nil,
            participants: [
                .init(
                    controllerID: controllerID,
                    displayName: "Ada",
                    colorHex: "#32E6FF",
                    outcome: .won
                ),
            ],
            metrics: []
        )
        let cup = CupRecord(
            endedAt: Date(timeIntervalSince1970: 21),
            gameIDs: ["pong"],
            matchRecordIDs: [match.id],
            standings: [
                .init(
                    controllerID: controllerID,
                    displayName: "Ada",
                    colorHex: "#32E6FF",
                    kind: .human,
                    rank: 1,
                    points: 8,
                    eventWins: 1
                ),
            ]
        )

        await coordinator.appendHistoryForTesting(match)
        #expect(coordinator.matchHistoryPersistenceError != nil)
        await coordinator.appendCupHistoryForTesting(cup)

        #expect(coordinator.matchHistoryPersistenceError != nil)
        #expect(coordinator.cupHistoryPersistenceError == nil)
        #expect(coordinator.historyPersistenceError?.contains("match") == true)
    }

    @Test func skippedHistoryPublicationStillReportsFailedWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blockedParent = directory.appendingPathComponent("not-a-directory")
        let matchArchive = blockedParent.appendingPathComponent("history.json")
        let cupArchive = blockedParent.appendingPathComponent("cups-v1.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: blockedParent)
        let records = HostRecords(
            configuration: .init(arguments: ["PartyBox"]), historyFileURL: matchArchive, diagnosticsExporter: nil
        )
        let match = MatchRecord(gameID: "pong", gameTitle: "Pong", endedAt: Date(), durationSeconds: 5,
                                modifierTitle: nil, participants: [], metrics: [])
        let cup = CupRecord(endedAt: match.endedAt, gameIDs: [match.gameID], matchRecordIDs: [match.id], standings: [])

        await records.appendMatch(match, shouldPublish: { false })
        #expect(records.matchHistoryPersistenceError != nil)
        #expect(records.cupHistoryPersistenceError == nil)
        await records.appendCup(cup, shouldPublish: { false })
        #expect(records.cupHistoryPersistenceError != nil)
        #expect(records.historyRecords.isEmpty && records.cupRecords.isEmpty)
        #expect(!records.containsMatch(id: match.id) && !records.containsCup(id: cup.id))

        await records.load()
        #expect(records.historyRecords == [match])
        #expect(records.cupRecords == [cup])
        #expect(records.matchHistoryPersistenceError != nil && records.cupHistoryPersistenceError != nil)
        #expect(await JSONRecordStore<MatchRecord>(fileURL: matchArchive).all().isEmpty)
        #expect(await JSONRecordStore<CupRecord>(fileURL: cupArchive).all().isEmpty)

        try FileManager.default.removeItem(at: blockedParent)
        let laterMatch = MatchRecord(gameID: "pong", gameTitle: "Pong", endedAt: Date(), durationSeconds: 5,
                                     modifierTitle: nil, participants: [], metrics: [])
        await records.appendMatch(laterMatch, shouldPublish: { false })
        #expect(records.matchHistoryPersistenceError == nil)
        #expect(records.cupHistoryPersistenceError != nil)
        #expect(!records.containsMatch(id: laterMatch.id))
    }

    @Test func historyLoadCheckpointIsConsumedBeforeTheNextLoad() async {
        let records = HostRecords(configuration: .init(arguments: ["PartyBox", "--ui-testing"]),
                                  historyFileURL: nil, diagnosticsExporter: nil)
        var checkpointCalls = 0
        records.beforeInstallingHistoryForTesting = {
            #expect(records.beforeInstallingHistoryForTesting == nil)
            checkpointCalls += 1
        }
        await records.load()
        await records.load()
        #expect(checkpointCalls == 1)
        records.beforeInstallingHistoryForTesting = nil
    }

    @Test func explicitStopDiscardsAnUnusedHistoryLoadCheckpoint() async {
        let coordinator = HostCoordinator(configuration: .init(arguments: ["PartyBox", "--ui-testing", "--scenario", "menu"]))
        await coordinator.start()
        coordinator.setBeforeInstallingHistoryForTesting { Issue.record("The stopped host's checkpoint ran") }
        await coordinator.stop()
        await coordinator.start()
        #expect(coordinator.phase == .gameMenu)
        await coordinator.stop()
    }

    @Test func historyFixturesDoNotRunMatchOrCupCompletionCheckpoints() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-final-match", "--disable-effects",
        ]))
        try await withHostCleanup(coordinator) {
            await coordinator.start()
            var matchCheckpointCalls = 0
            var cupCheckpointCalls = 0
            coordinator.setFinishMatchCheckpointForTesting { matchCheckpointCalls += 1 }
            coordinator.setFinishCupCheckpointForTesting { cupCheckpointCalls += 1 }
            let match = MatchRecord(gameID: "pong", gameTitle: "Pong", endedAt: Date(), durationSeconds: 5,
                                    modifierTitle: nil, participants: [], metrics: [])
            let cup = CupRecord(endedAt: match.endedAt, gameIDs: [match.gameID], matchRecordIDs: [match.id], standings: [])

            await coordinator.appendHistoryForTesting(match)
            await coordinator.appendCupHistoryForTesting(cup)
            #expect(coordinator.historyRecords == [match] && coordinator.cupRecords == [cup])
            #expect(matchCheckpointCalls == 0 && cupCheckpointCalls == 0)

            let players = coordinator.host.players
            let winner = try #require(players.first?.id)
            await coordinator.finishCurrentMatchForTesting(gameOutcome(for: players, winner: winner))
            #expect(matchCheckpointCalls == 1 && cupCheckpointCalls == 1)
        }
    }

    @Test func oversizedNestedControllerLayoutFallsBackToASendableScreen() throws {
        let coordinator = isolatedHostCoordinator()
        let oversized = ControllerScreen(
            accessibilityID: "oversized",
            accentColorHex: "#32E6FF",
            components: [.text(.init(
                id: "oversized.text",
                text: String(repeating: "x", count: 50_000),
                style: .body
            ))]
        )
        let screenPayload = try PartyBoxWireCodec.encode(oversized)
        let layout = PartyBoxCore.ControllerLayout.game(.init(gameID: "oversized-game", payload: screenPayload))
        #expect(throws: PartyBoxWireError.self) {
            try PartyBoxWireCodec.encode(HostPresentation.layout(layout))
        }

        let payload = try #require(coordinator.encodedLayoutPresentationForTesting(layout, for: bottom))
        let presentation = try PartyBoxWireCodec.decode(HostPresentation.self, from: payload)
        guard case .layout(.game(let envelope)) = presentation else {
            Issue.record("Expected a game controller fallback")
            return
        }
        #expect(envelope.gameID == "oversized-game")
        #expect(envelope.validatedControllerScreen?.accessibilityID == "controller.layout.unavailable")
        let screen = try #require(envelope.validatedControllerScreen)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(screen)
        if let output = ProcessInfo.processInfo.environment["PARTYBOX_GOLDEN_OUTPUT_DIR"] {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoded.write(to: directory.appendingPathComponent("unavailable-screen.json"))
            return
        }
        let url = try #require(Bundle(for: FixtureBundleMarker.self)
            .url(forResource: "unavailable-screen", withExtension: "json"))
        #expect(encoded == (try Data(contentsOf: url)))
    }

    @Test func oversizedMenuFallbackUsesTheRecipientsCaptainStatus() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "menu", "--disable-effects",
        ]))
        try await withHostCleanup(coordinator) {
            await coordinator.start()
            #expect(coordinator.captainID == bottom)
            let layout = ControllerLayout.menu(.init(items: [String(repeating: "x", count: 66_000)], details: [], selected: 0))
            #expect(throws: PartyBoxWireError.self) {
                try PartyBoxWireCodec.encode(HostPresentation.layout(layout))
            }
            for playerID in [bottom, top] {
                let payload = try #require(coordinator.encodedLayoutPresentationForTesting(layout, for: playerID))
                let presentation = try PartyBoxWireCodec.decode(HostPresentation.self, from: payload)
                guard case .layout(.lobby(let lobby)) = presentation else {
                    Issue.record("Expected a sendable lobby fallback")
                    continue
                }
                #expect(lobby.captainID == bottom)
                #expect(lobby.isCaptain == (playerID == bottom))
            }
        }
    }

    @Test func reactionCooldownResetsWhenTheHostRestarts() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let now = ContinuousClock().now
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                presentationNow: { now }
            )
            let original = PartyClient(displayName: "Original")
            let replacement = PartyClient(displayName: "Replacement")
            try await withHostCleanup(coordinator, clients: [original, replacement]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await original.connect(host: "127.0.0.1", port: port)
                let playerID = try #require(original.player?.id)
                let reaction = try #require(SpectatorScreenFactory.reactions.first)
                coordinator.addReactionForTesting(reaction, from: playerID)
                coordinator.addReactionForTesting(reaction, from: playerID)
                #expect(coordinator.reactionBursts.count == 1)

                await coordinator.stop()
                await original.stop()
                await coordinator.start()
                let restartedPort = try #require(coordinator.host.port)
                await replacement.connect(host: "127.0.0.1", port: restartedPort)
                let reusedPlayerID = try #require(replacement.player?.id)
                #expect(reusedPlayerID == playerID)
                #expect(coordinator.reactionBursts.isEmpty)

                coordinator.addReactionForTesting(reaction, from: reusedPlayerID)
                #expect(coordinator.reactionBursts.map(\.emoji) == [reaction])
            }
        }
    }

    @Test(arguments: ["four-way-match", "cup-final-match"])
    func matchAndResultsKeepDisplayAwakeWhileVisible(scenario: String) async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", scenario, "--disable-effects",
        ]))
        try await withHostCleanup(coordinator) {
            coordinator.displaySceneState = .active
            coordinator.perform(.select)
            #expect(coordinator.displayWake() == .off)

            await coordinator.start()
            #expect(coordinator.displayWake() == .match)
            coordinator.displaySceneState = .inactive
            #expect(coordinator.displayWake() == .match)
            coordinator.displaySceneState = .hidden
            #expect(coordinator.displayWake() == .off)
            coordinator.displaySceneState = .active
            #expect(coordinator.displayWake() == .match)

            let clock = ContinuousClock()
            let earliestDeadline = clock.now.advanced(by: .seconds(300))
            await coordinator.finishCurrentMatchForTesting(.init(
                title: "MATCH OVER", subtitle: "Done", winner: bottom,
                playerOutcomes: coordinator.host.players.map {
                    .init(playerID: $0.id, outcome: $0.id == bottom ? .won : .lost)
                },
                metrics: [],
                standings: coordinator.host.players.enumerated().map {
                    .init(playerID: $0.element.id, rank: $0.offset + 1, score: 100 - $0.offset)
                }
            ))
            let latestDeadline = clock.now.advanced(by: .seconds(300))
            guard case .grace(let deadline) = coordinator.displayWake() else {
                Issue.record("Expected a display grace deadline after \(scenario)")
                return
            }
            #expect((earliestDeadline...latestDeadline).contains(deadline))
            let justBeforeDeadline = deadline.advanced(by: .nanoseconds(-1))
            coordinator.displaySceneState = .inactive
            #expect(coordinator.displayWake(at: justBeforeDeadline) == .grace(until: deadline))
            #expect(coordinator.displayWake(at: deadline) == .off)
            coordinator.displaySceneState = .hidden
            #expect(coordinator.displayWake(at: justBeforeDeadline) == .off)
            coordinator.displaySceneState = .active
            #expect(coordinator.displayWake(at: justBeforeDeadline) == .grace(until: deadline))

            var timerNow = deadline.advanced(by: .seconds(-1))
            var wakeTimes = [justBeforeDeadline, deadline]
            await coordinator.runDisplayWakeGraceTimer(for: deadline, now: { timerNow }) { scheduledDeadline in
                #expect(scheduledDeadline == deadline)
                #expect(coordinator.displayWake(at: timerNow) == .grace(until: deadline))
                try #require(!wakeTimes.isEmpty)
                timerNow = wakeTimes.removeFirst()
            }
            #expect(wakeTimes.isEmpty)
            #expect(coordinator.displayWake(at: justBeforeDeadline) == .off)

            await coordinator.stop()
            #expect(coordinator.displayWake() == .off)
            await coordinator.start()
            #expect(coordinator.displayWake() == .match)
        }
    }

    @Test func cancelledDisplayGraceTimerLeavesItsDeadlineIntact() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "four-way-match", "--disable-effects",
        ]))
        try await withHostCleanup(coordinator) {
            await coordinator.start()
            coordinator.displaySceneState = .active
            await coordinator.finishCurrentMatchForTesting(.init(
                title: "MATCH OVER", subtitle: "Done", winner: bottom,
                playerOutcomes: [.init(playerID: bottom, outcome: .won)], metrics: []
            ))
            guard case .grace(let deadline) = coordinator.displayWake() else {
                Issue.record("Expected a display grace deadline after the match")
                return
            }

            let gate = CleanupGate()
            let beforeDeadline = deadline.advanced(by: .seconds(-1))
            let timer = Task {
                var timerNow = beforeDeadline
                await coordinator.runDisplayWakeGraceTimer(for: deadline, now: { timerNow }) { _ in
                    await gate.wait()
                    timerNow = deadline
                }
            }
            defer {
                timer.cancel()
                gate.release()
            }
            try await waitUntil { gate.isWaiting }
            timer.cancel()
            gate.release()
            await timer.value
            #expect(coordinator.displayWake(at: beforeDeadline) == .grace(until: deadline))
        }
    }

    @Test func menuActionsRenewOnlyAnUnexpiredActiveDisplayGrace() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "four-way-match", "--disable-effects",
        ]))
        try await withHostCleanup(coordinator) {
            await coordinator.start()
            coordinator.displaySceneState = .active
            await coordinator.finishCurrentMatchForTesting(.init(
                title: "MATCH OVER", subtitle: "Done", winner: bottom,
                playerOutcomes: [.init(playerID: bottom, outcome: .won)], metrics: []
            ))
            guard case .grace(let originalDeadline) = coordinator.displayWake() else {
                Issue.record("Expected a display grace deadline after the match")
                return
            }
            let menuActionTime = originalDeadline.advanced(by: .seconds(-60))
            coordinator.perform(.back, source: .controller(top), now: menuActionTime)
            #expect(coordinator.displayWake(at: menuActionTime) == .grace(until: originalDeadline))

            var timerNow = menuActionTime
            await coordinator.runDisplayWakeGraceTimer(for: originalDeadline, now: { timerNow }) { _ in
                try #require(timerNow == menuActionTime)
                coordinator.perform(.back, source: .controller(bottom), now: timerNow)
                timerNow = originalDeadline
            }
            let renewedDeadline = menuActionTime.advanced(by: .seconds(300))
            #expect(coordinator.phase == .gameMenu)
            #expect(coordinator.displayWake(at: originalDeadline) == .grace(until: renewedDeadline))

            let boundaryActionTime = originalDeadline.advanced(by: .seconds(1))
            #expect(coordinator.menuSelection == 0)
            coordinator.perform(.up, source: .controller(top), now: boundaryActionTime)
            #expect(coordinator.displayWake(at: boundaryActionTime) == .grace(until: renewedDeadline))

            coordinator.perform(.up, source: .controller(bottom), now: boundaryActionTime)
            let boundaryDeadline = boundaryActionTime.advanced(by: .seconds(300))
            #expect(coordinator.menuSelection == 0)
            #expect(coordinator.displayWake(at: boundaryActionTime) == .grace(until: boundaryDeadline))

            let cooldownActionTime = boundaryActionTime.advanced(by: .milliseconds(149))
            coordinator.perform(.up, source: .controller(bottom), now: cooldownActionTime)
            #expect(coordinator.displayWake(at: cooldownActionTime) == .grace(until: boundaryDeadline))

            let inactiveActionTime = boundaryActionTime.advanced(by: .seconds(2))
            coordinator.displaySceneState = .inactive
            coordinator.perform(.down, now: inactiveActionTime)
            #expect(coordinator.menuSelection == 1)
            #expect(coordinator.displayWake(at: inactiveActionTime) == .grace(until: boundaryDeadline))

            let hiddenActionTime = inactiveActionTime.advanced(by: .seconds(1))
            coordinator.displaySceneState = .hidden
            coordinator.perform(.up, now: hiddenActionTime)
            #expect(coordinator.displayWake(at: hiddenActionTime) == .off)
            coordinator.displaySceneState = .active
            #expect(coordinator.displayWake(at: hiddenActionTime) == .grace(until: boundaryDeadline))

            let localActionTime = boundaryDeadline.advanced(by: .seconds(-30))
            coordinator.perform(.up, now: localActionTime)
            let finalDeadline = localActionTime.advanced(by: .seconds(300))
            #expect(coordinator.displayWake(at: localActionTime) == .grace(until: finalDeadline))
            coordinator.perform(.down, now: finalDeadline)
            #expect(coordinator.displayWake(at: finalDeadline) == .off)
            await coordinator.runDisplayWakeGraceTimer(for: finalDeadline, now: { finalDeadline })
            #expect(coordinator.displayWake(at: localActionTime) == .off)
        }
    }

    @Test func lobbyChangesRenewOnlyAnUnexpiredActiveDisplayGrace() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain", preferredMark: .circle)
            let teammate = PartyClient(displayName: "Teammate", preferredMark: .square)
            try await withHostCleanup(coordinator, clients: [captain, teammate]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil { coordinator.captainID == captainID }
                await teammate.connect(host: "127.0.0.1", port: port)
                let teammateID = try #require(teammate.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 2 }

                var captainMark: PlayerMark? {
                    coordinator.host.players.first { $0.id == captainID }?.mark
                }
                coordinator.displaySceneState = .active
                coordinator.handleLobbyAction(.selectMark(.triangle), from: captainID)
                #expect(captainMark == .triangle)
                #expect(coordinator.displayWake() == .off)

                try await playMatchAndReturnToLobby(coordinator, winner: captainID)
                guard case .grace(let originalDeadline) = coordinator.displayWake() else {
                    Issue.record("Expected display grace after returning to the lobby")
                    return
                }
                let markTime = originalDeadline.advanced(by: .seconds(-60))
                coordinator.handleLobbyAction(.selectMark(.diamond), from: captainID, now: markTime)
                let markDeadline = markTime.advanced(by: .seconds(300))
                #expect(captainMark == .diamond)
                #expect(coordinator.displayWake(at: markTime) == .grace(until: markDeadline))
                try await waitUntil { !coordinator.controllerDeliveryInProgressForTesting }

                let ignoredTime = markTime.advanced(by: .seconds(1))
                coordinator.handleLobbyAction(.selectMark(.diamond), from: captainID, now: ignoredTime)
                #expect(!coordinator.controllerDeliveryInProgressForTesting)
                #expect(coordinator.displayWake(at: ignoredTime) == .grace(until: markDeadline))

                coordinator.handleLobbyAction(.selectMark(.square), from: captainID, now: ignoredTime)
                coordinator.handleLobbyAction(.setBotFillTarget(-1), from: captainID, now: ignoredTime)
                coordinator.handleLobbyAction(.setBotFillTarget(1), from: teammateID, now: ignoredTime)
                #expect(captainMark == .diamond)
                #expect(coordinator.botFillTarget == 0)
                #expect(coordinator.displayWake(at: ignoredTime) == .grace(until: markDeadline))

                let earlierMarkTime = markTime.advanced(by: .seconds(-1))
                coordinator.handleLobbyAction(.selectMark(.hexagon), from: captainID, now: earlierMarkTime)
                #expect(captainMark == .hexagon)
                #expect(coordinator.displayWake(at: markTime) == .grace(until: markDeadline))

                let botFillTime = markTime.advanced(by: .seconds(30))
                coordinator.handleLobbyAction(.setBotFillTarget(1), from: captainID, now: botFillTime)
                let botFillDeadline = botFillTime.advanced(by: .seconds(300))
                #expect(coordinator.botFillTarget == 1)
                #expect(coordinator.displayWake(at: botFillTime) == .grace(until: botFillDeadline))

                let inactiveTime = botFillTime.advanced(by: .seconds(1))
                coordinator.displaySceneState = .inactive
                coordinator.handleLobbyAction(.selectMark(.triangle), from: captainID, now: inactiveTime)
                #expect(captainMark == .triangle)
                #expect(coordinator.displayWake(at: inactiveTime) == .grace(until: botFillDeadline))

                let hiddenTime = inactiveTime.advanced(by: .seconds(1))
                coordinator.displaySceneState = .hidden
                coordinator.handleLobbyAction(.setBotFillTarget(0), from: captainID, now: hiddenTime)
                #expect(coordinator.botFillTarget == 0)
                #expect(coordinator.displayWake(at: hiddenTime) == .off)
                coordinator.displaySceneState = .active
                #expect(coordinator.displayWake(at: hiddenTime) == .grace(until: botFillDeadline))

                coordinator.handleLobbyAction(.selectMark(.diamond), from: captainID, now: botFillDeadline)
                #expect(captainMark == .diamond)
                #expect(coordinator.displayWake(at: botFillDeadline) == .off)

                let afterExpiry = botFillDeadline.advanced(by: .seconds(1))
                coordinator.handleLobbyAction(.setBotFillTarget(1), from: captainID, now: afterExpiry)
                #expect(coordinator.botFillTarget == 1)
                #expect(coordinator.displayWake(at: afterExpiry) == .off)
            }
        }
    }

    @Test func controllerLobbyChangesRenewDisplayGraceOverLoopback() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain", preferredMark: .circle)
            try await withHostCleanup(coordinator, clients: [captain]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil { coordinator.captainID == captainID }

                coordinator.displaySceneState = .active
                try await playMatchAndReturnToLobby(coordinator, winner: captainID)
                guard case .grace(let originalDeadline) = coordinator.displayWake() else {
                    Issue.record("Expected display grace after returning to the lobby")
                    return
                }

                let markChange = try PartyBoxWireCodec.encode(ControllerCommand.lobby(.selectMark(.triangle)))
                try #require(await captain.sendApplication(markChange))
                try await waitUntil {
                    coordinator.host.players.first { $0.id == captainID }?.mark == .triangle
                }
                guard case .grace(let markDeadline) = coordinator.displayWake() else {
                    Issue.record("Expected display grace after the controller changed its mark")
                    return
                }
                #expect(markDeadline > originalDeadline)

                let botFillChange = try PartyBoxWireCodec.encode(ControllerCommand.lobby(.setBotFillTarget(1)))
                try #require(await captain.sendApplication(botFillChange))
                try await waitUntil { coordinator.botFillTarget == 1 }
                guard case .grace(let botFillDeadline) = coordinator.displayWake() else {
                    Issue.record("Expected display grace after the controller changed bot fill")
                    return
                }
                #expect(botFillDeadline > markDeadline)
            }
        }
    }

    @Test func reconnectRestoresCurrentLobbyLayoutAfterTerminalWriteFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let writeFault = LobbyLayoutWriteFault()
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlSender: { connection, message in
                    if await writeFault.shouldFail(message) { throw POSIXError(.EPIPE) }
                    try await connection.send(message)
                })
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                host: host
            )
            let client = PartyClient(displayName: "Captain")
            let events = client.events
            var latestLayout: ControllerLayout?
            let layoutListener = Task { @MainActor in
                for await event in events {
                    guard case .application(let payload) = event,
                          let presentation = try? PartyBoxWireCodec.decode(HostPresentation.self, from: payload),
                          case .layout(let layout) = presentation else { continue }
                    latestLayout = layout
                }
            }
            defer { layoutListener.cancel() }

            try await withHostCleanup(coordinator, clients: [client]) {
                await coordinator.start()
                let port = try #require(host.port)
                await client.connect(host: "127.0.0.1", port: port)
                let playerID = try #require(client.player?.id)
                try await waitUntil {
                    guard case .lobby(let layout)? = latestLayout else { return false }
                    return layout.captainID == playerID && layout.isCaptain
                }

                coordinator.perform(.select)
                try await waitUntil {
                    if case .menu? = latestLayout { return true }
                    return false
                }

                await writeFault.arm()
                coordinator.perform(.back)
                try await waitUntil(timeout: .seconds(5)) {
                    guard case .lobby(let layout)? = latestLayout else { return false }
                    return coordinator.statusMessage == "Captain reconnected" &&
                        layout.captainID == playerID && layout.isCaptain
                }
                #expect(await writeFault.didFail)
                #expect(client.player?.id == playerID)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func stalledLayoutWriteDoesNotBlockHealthyOrReconnectingController() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let stalledWrite = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock, controlSender: { connection, message in
                    if let menu = PresentationLog.menu(in: message), menu.selected == 0, !menu.control.isCaptain {
                        await stalledWrite.wait()
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                })
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Stalled Peer")
            let captainLayouts = PresentationLog()
            let peerLayouts = PresentationLog()
            let captainListener = captainLayouts.observe(captain)
            let peerListener = peerLayouts.observe(peer)
            defer {
                captainListener.cancel()
                peerListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, peer], gates: [stalledWrite]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil { coordinator.captainID == captainID }
                await peer.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(peer.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 2 }

                coordinator.perform(.select)
                try await waitUntil { stalledWrite.isWaiting && captainLayouts.menuSelections.last == 0 }
                coordinator.perform(.down)
                try await waitUntil { captainLayouts.menuSelections.last == 1 }
                coordinator.perform(.down)
                try await waitUntil { captainLayouts.menuSelections.last == 2 }

                await captain.interruptForTesting()
                try await waitUntil { coordinator.captainID == peerID }
                captain.reconnectAfterForeground()
                try await waitUntil {
                    guard case .menu(let menu)? = captainLayouts.latest else { return false }
                    return coordinator.statusMessage == "Captain reconnected" &&
                        menu.selected == 2 && menu.control.captainID == peerID && !menu.control.isCaptain
                }
                #expect(captain.player?.id == captainID)
                #expect(peerLayouts.menuSelections.isEmpty)

                stalledWrite.release()
                try await waitUntil {
                    peerLayouts.menuSelections.last == 2 && !coordinator.controllerDeliveryInProgressForTesting
                }
                #expect(peerLayouts.menuSelections == [0, 2])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func stoppedLayoutDeliveryCannotConsumeUpdatesFromRestartedHost() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let oldWrite = CleanupGate()
            let newWrite = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock, controlSender: { connection, message in
                    if PresentationLog.menu(in: message)?.selected == 0 {
                        if await oldWrite.isWaiting {
                            await newWrite.wait()
                        } else {
                            await oldWrite.wait()
                        }
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                })
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                host: host
            )
            let controllerID = ControllerID()
            let original = PartyClient(controllerID: controllerID, displayName: "Captain")
            let reconnected = PartyClient(controllerID: controllerID, displayName: "Captain")
            let newLayouts = PresentationLog()
            let listener = newLayouts.observe(reconnected)
            defer { listener.cancel() }

            try await withHostCleanup(coordinator, clients: [original, reconnected], gates: [oldWrite, newWrite]) {
                await coordinator.start()
                let port = try #require(host.port)
                await original.connect(host: "127.0.0.1", port: port)
                let playerID = try #require(original.player?.id)
                try await waitUntil { coordinator.captainID == playerID }

                coordinator.perform(.select)
                try await waitUntil { oldWrite.isWaiting }
                let oldDelivery = try #require(coordinator.controllerDeliveryTaskForTesting(for: controllerID))
                coordinator.perform(.down)
                #expect(coordinator.menuSelection == 1)
                await coordinator.stop()
                #expect(oldDelivery.isCancelled)
                await original.stop()

                await coordinator.start()
                let reopenedPort = try #require(host.port)
                await reconnected.connect(host: "127.0.0.1", port: reopenedPort)
                try await waitUntil {
                    guard case .lobby(let lobby)? = newLayouts.latest else { return false }
                    return lobby.isCaptain
                }
                coordinator.perform(.select)
                try await waitUntil { newWrite.isWaiting }
                coordinator.perform(.down)
                coordinator.perform(.down)
                #expect(coordinator.menuSelection == 2)

                // Finish the old worker while the new worker still owns this controller's slot.
                oldWrite.release()
                await oldDelivery.value
                #expect(coordinator.controllerDeliveryTaskForTesting(for: controllerID) != nil)

                newWrite.release()
                try await waitUntil {
                    newLayouts.menuSelections.last == 2 && !coordinator.controllerDeliveryInProgressForTesting
                }
                #expect(newLayouts.menuSelections == [0, 2])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func stalledRosterAndResultWritesOnlyDelayTheirOwnController() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let rosterGate = CleanupGate()
            let resultGate = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let stalled = ControllerConnection(displayName: "Captain")
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if await stalled.matches(ObjectIdentifier(connection), sending: message) {
                        switch PresentationLog.decode(message) {
                        case .roster(let players) where players.contains(where: { $0.displayName == "First rename" }):
                            await rosterGate.wait()
                        case .matchCompleted:
                            await resultGate.wait()
                        default: break
                        }
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let captainLog = PresentationLog()
            let peerLog = PresentationLog()
            let captainListener = captainLog.observe(captain)
            let peerListener = peerLog.observe(peer)
            defer {
                captainListener.cancel()
                peerListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, peer], gates: [rosterGate, resultGate]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await peer.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    coordinator.captainID == captainID && captainLog.roster?.count == 2 && peerLog.roster?.count == 2
                }

                await captain.rename(to: "First rename")
                try await waitUntil { rosterGate.isWaiting }
                await captain.rename(to: "Second rename")
                try await waitUntil {
                    peerLog.roster?.contains(where: { $0.displayName == "Second rename" }) == true
                }
                await captain.rename(to: "Latest rename")
                try await waitUntil {
                    peerLog.roster?.contains(where: { $0.displayName == "Latest rename" }) == true
                }
                #expect(captainLog.roster?.contains(where: { $0.displayName == "Latest rename" }) == false)
                rosterGate.release()
                try await waitUntil { captainLog.roster == peerLog.roster }
                #expect(!captainLog.presentations.contains {
                    guard case .roster(let roster) = $0 else { return false }
                    return roster.contains(where: { $0.displayName == "Second rename" })
                })

                coordinator.perform(.select)
                let outcome = gameOutcome(for: host.players, winner: captainID)
                var recordIDs: [UUID] = []
                for _ in 0..<2 {
                    coordinator.perform(.select)
                    try #require(coordinator.phase == .playing)
                    let finishing = Task { await coordinator.finishCurrentMatchForTesting(outcome) }
                    defer { finishing.cancel() }
                    try await waitUntil {
                        guard resultGate.isWaiting, case .gameOver = coordinator.phase else { return false }
                        return true
                    }
                    await finishing.value
                    let recordID = try #require(coordinator.historyRecords.first?.id)
                    recordIDs.append(recordID)
                    try await waitUntil { [recordIDs] in peerLog.resultIDs == recordIDs }
                }
                #expect(captainLog.resultIDs.isEmpty)
                resultGate.release()
                try await waitUntil { captainLog.resultIDs == recordIDs }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func repeatedRostersLeaveRoomForTheGameLayout() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let firstRoster = CleanupGate()
            let nextRoster = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let stalled = ControllerConnection(displayName: "Captain")
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if await stalled.matches(ObjectIdentifier(connection), sending: message),
                       case .roster(let roster)? = PresentationLog.decode(message) {
                        if roster.contains(where: { $0.displayName == "First rename" }) { await firstRoster.wait() }
                        if roster.contains(where: { $0.displayName == "Second rename" }) { await nextRoster.wait() }
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let captainLog = PresentationLog()
            let peerLog = PresentationLog()
            let captainListener = captainLog.observe(captain)
            let peerListener = peerLog.observe(peer)
            defer {
                captainListener.cancel()
                peerListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, peer], gates: [firstRoster, nextRoster]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                await peer.connect(host: "127.0.0.1", port: port)
                try await waitUntil { peerLog.roster?.count == 2 && !coordinator.controllerDeliveryInProgressForTesting }

                await peer.rename(to: "First rename")
                try await waitUntil { firstRoster.isWaiting }
                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                await peer.rename(to: "Second rename")
                try await waitUntil { peerLog.roster?.contains(where: { $0.displayName == "Second rename" }) == true }
                firstRoster.release()
                try await waitUntil {
                    guard nextRoster.isWaiting, case .game? = captainLog.latest else { return false }
                    return true
                }

                await peer.rename(to: "Latest rename")
                try await waitUntil { peerLog.roster?.contains(where: { $0.displayName == "Latest rename" }) == true }
                nextRoster.release()
                try await waitUntil { captainLog.roster == peerLog.roster }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func reconnectReplaysOnlyRecentMatchesFromTheSameAdmission() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let heldLayout = CleanupGate()
            let heldReplay = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let oldPeerConnection = ControllerConnection(displayName: "Peer")
            let replayConnection = ControllerConnection(displayName: "Peer", welcomeNumber: 2)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    let connectionID = ObjectIdentifier(connection)
                    let presentation = PresentationLog.decode(message)
                    if await oldPeerConnection.matches(connectionID, sending: message),
                       case .layout(.game)? = presentation {
                        await heldLayout.wait()
                    }
                    if await replayConnection.matches(connectionID, sending: message),
                       case .matchCompleted? = presentation {
                        await heldReplay.wait()
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let controllerID = ControllerID()
            let original = PartyClient(controllerID: controllerID, displayName: "Peer")
            let returning = PartyClient(controllerID: controllerID, displayName: "Peer")
            let fresh = PartyClient(controllerID: controllerID, displayName: "Peer")
            let originalLog = PresentationLog()
            let returningLog = PresentationLog()
            let freshLog = PresentationLog()
            let originalListener = originalLog.observe(original)
            let returningListener = returningLog.observe(returning)
            let freshListener = freshLog.observe(fresh)
            defer {
                originalListener.cancel()
                returningListener.cancel()
                freshListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, original, returning, fresh], gates: [heldLayout, heldReplay]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await original.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(original.player?.id)
                try await waitUntil { originalLog.roster?.count == 2 }
                let admissionID = try #require(host.admissionID(for: controllerID))
                let outcome = gameOutcome(for: host.players, winner: captainID)

                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                try await waitUntil { heldLayout.isWaiting }
                await coordinator.finishCurrentMatchForTesting(outcome)
                for _ in 0..<9 {
                    coordinator.perform(.select)
                    try #require(coordinator.phase == .playing)
                    await coordinator.finishCurrentMatchForTesting(outcome)
                }

                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                await original.interruptForTesting()
                try await waitUntil { host.players.contains(where: { $0.id == peerID && !$0.isConnected }) }
                await coordinator.finishCurrentMatchForTesting(outcome)
                #expect(originalLog.resultIDs.isEmpty)
                try #require(coordinator.historyRecords.count == 11)
                let recentIDs = coordinator.historyRecords.prefix(8).reversed().map(\.id)

                await returning.connect(host: "127.0.0.1", port: port)
                #expect(returning.player?.id == peerID)
                #expect(host.admissionID(for: controllerID) == admissionID)
                try await waitUntil {
                    guard heldReplay.isWaiting, case .gameOver? = returningLog.latest else { return false }
                    return returningLog.roster?.contains { $0.id == peerID && $0.isConnected } == true
                }
                #expect(returningLog.resultIDs.isEmpty)
                heldReplay.release()
                try await waitUntil { returningLog.resultIDs == recentIDs }
                heldLayout.release()
                coordinator.perform(.back)
                try await waitUntil {
                    guard case .menu? = returningLog.latest else { return false }
                    return true
                }
                #expect(returningLog.resultIDs == recentIDs)

                await returning.stop()
                try await waitUntil { host.admissionID(for: controllerID) == nil }
                await fresh.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    guard case .menu? = freshLog.latest else { return false }
                    return true
                }
                let freshAdmission = try #require(host.admissionID(for: controllerID))
                #expect(freshAdmission != admissionID)
                #expect(freshLog.resultIDs.isEmpty)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func matchResultStaysWithOriginalAdmission(remainsConnectedAtFinish: Bool) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost()
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let controllerID = ControllerID()
            let captain = PartyClient(displayName: "Captain")
            let original = PartyClient(controllerID: controllerID, displayName: "Peer")
            let readmitted = PartyClient(controllerID: controllerID, displayName: "Peer")
            let returning = PartyClient(controllerID: controllerID, displayName: "Peer")
            let others = [PartyClient(displayName: "Beta"), PartyClient(displayName: "Gamma")]
            let readmittedLog = PresentationLog()
            let listener = readmittedLog.observe(remainsConnectedAtFinish ? readmitted : returning)
            defer { listener.cancel() }

            let clients = [captain, original] + others + [readmitted, returning]
            try await withHostCleanup(coordinator, clients: clients) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await original.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(original.player?.id)
                for client in others { await client.connect(host: "127.0.0.1", port: port) }
                try await waitUntil { coordinator.connectedHumanCount == 4 && coordinator.captainID == captainID }
                let originalAdmission = try #require(host.admissionID(for: controllerID))
                let outcome = gameOutcome(for: host.players, winner: captainID)
                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)

                await original.stop()
                try await waitUntil {
                    host.admissionID(for: controllerID) == nil && coordinator.connectedHumanCount == 3
                }
                await readmitted.connect(host: "127.0.0.1", port: port)
                try #require(readmitted.player?.id == peerID)
                try await waitUntil { coordinator.connectedHumanCount == 4 }
                let newAdmission = try #require(host.admissionID(for: controllerID))
                try #require(newAdmission != originalAdmission)
                if !remainsConnectedAtFinish {
                    await readmitted.interruptForTesting()
                    try await waitUntil { host.players.contains { $0.id == peerID && !$0.isConnected } }
                }
                try #require(coordinator.phase == .playing)
                await coordinator.finishCurrentMatchForTesting(outcome)
                let oldResult = try #require(coordinator.historyRecords.first)
                #expect(oldResult.participants.contains { $0.controllerID == controllerID })

                if !remainsConnectedAtFinish { await returning.connect(host: "127.0.0.1", port: port) }
                try #require(host.admissionID(for: controllerID) == newAdmission)
                try await waitUntil {
                    guard case .gameOver? = readmittedLog.latest else { return false }
                    return coordinator.controllerDeliveryIDForTesting(for: controllerID) == nil
                }

                // A result from the next match lets the client read all earlier results on this connection.
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                await coordinator.finishCurrentMatchForTesting(outcome)
                try #require(coordinator.historyRecords.count == 2)
                let newResult = try #require(coordinator.historyRecords.first?.id)
                try await waitUntil { readmittedLog.resultIDs.contains(newResult) }
                #expect(readmittedLog.resultIDs == [newResult])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func replayingACupResultDoesNotBlockHostEvents() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let replayGate = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let replayConnection = ControllerConnection(displayName: "Peer", welcomeNumber: 2)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if await replayConnection.matches(ObjectIdentifier(connection), sending: message),
                       case .cupCompleted? = PresentationLog.decode(message) {
                        await replayGate.wait()
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let arrival = PartyClient(displayName: "Arrival")
            let captainLog = PresentationLog()
            let peerLog = PresentationLog()
            let captainListener = captainLog.observe(captain)
            let peerListener = peerLog.observe(peer)
            defer {
                captainListener.cancel()
                peerListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, peer, arrival], gates: [replayGate]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await peer.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(peer.player?.id)
                try await waitUntil { coordinator.captainID == captainID && captainLog.roster?.count == 2 }

                try selectThreeCupEvents(coordinator)
                let outcome = gameOutcome(for: host.players, winner: captainID)
                let readyTime = ContinuousClock().now
                for event in 0..<3 {
                    coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    await coordinator.finishCurrentMatchForTesting(outcome)
                }
                guard case .cupComplete(let cup) = coordinator.phase else {
                    Issue.record("Expected the completed Cup")
                    return
                }
                let results = cup.matchRecordIDs + [cup.id]
                try await waitUntil {
                    captainLog.resultIDs == results && peerLog.resultIDs == results &&
                        !coordinator.controllerDeliveryInProgressForTesting
                }
                let reconnectPresentationStart = peerLog.presentations.count

                await peer.interruptForTesting()
                try await waitUntil { host.players.contains { $0.id == peerID && !$0.isConnected } }
                await peer.connect(host: "127.0.0.1", port: port)
                try #require(peer.player?.id == peerID)
                let resultsBeforeCupReplay = results + cup.matchRecordIDs
                try await waitUntil {
                    let reconnectPresentations = peerLog.presentations.dropFirst(reconnectPresentationStart)
                    let hasRoster = reconnectPresentations.contains { presentation in
                        guard case .roster(let players) = presentation else { return false }
                        return players.contains { $0.id == peerID && $0.isConnected }
                    }
                    let hasLayout = reconnectPresentations.contains { presentation in
                        if case .layout(.gameOver) = presentation { return true }
                        return false
                    }
                    return replayGate.isWaiting && hasRoster && hasLayout && peerLog.resultIDs == resultsBeforeCupReplay
                }
                await arrival.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    coordinator.statusMessage == "Arrival joined" &&
                        captainLog.roster?.contains(where: { $0.displayName == "Arrival" }) == true
                }
                #expect(peerLog.resultIDs == resultsBeforeCupReplay)

                replayGate.release()
                try await waitUntil { peerLog.resultIDs == results + results }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: HistoryClearFailure.allCases, HistoryClearQueue.allCases)
    func queuedResultsOnlySendHistoryRetainedAfterAClear(failure: HistoryClearFailure, queue: HistoryClearQueue) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let matchArchive = directory.appendingPathComponent("history.json")
            let cupArchive = directory.appendingPathComponent("cups-v1.json")
            defer { try? FileManager.default.removeItem(at: directory) }

            let heldLayout = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let heldConnection = ControllerConnection(displayName: "Peer", welcomeNumber: queue == .live ? 1 : 2)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if await heldConnection.matches(ObjectIdentifier(connection), sending: message) {
                        switch (queue, PresentationLog.decode(message)) {
                        case (.live, .layout(.game)?), (.replay, .layout(.gameOver)?): await heldLayout.wait()
                        default: break
                        }
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--disable-effects"]), historyFileURL: matchArchive, host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let arrival = PartyClient(displayName: "Arrival")
            let peerLog = PresentationLog()
            let peerListener = peerLog.observe(peer)
            defer { peerListener.cancel() }

            try await withHostCleanup(coordinator, clients: [captain, peer, arrival], gates: [heldLayout]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await peer.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(peer.player?.id)
                try await waitUntil { coordinator.captainID == captainID && peerLog.roster?.count == 2 }
                try selectThreeCupEvents(coordinator)
                let outcome = gameOutcome(for: host.players, winner: captainID)
                let draw = GameOutcome(
                    title: "DRAW", subtitle: "", winner: nil,
                    playerOutcomes: host.players.map { .init(playerID: $0.id, outcome: .draw) }, metrics: []
                )
                let readyTime = ContinuousClock().now
                for event in 0..<3 {
                    coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    if queue == .live && event == 0 {
                        try await waitUntil { heldLayout.isWaiting }
                    }
                    await coordinator.finishCurrentMatchForTesting(event == 0 ? draw : outcome)
                }
                guard case .cupComplete(let cup) = coordinator.phase else {
                    Issue.record("Expected the completed Cup")
                    return
                }
                let resultsBeforeClear = queue == .replay ? cup.matchRecordIDs + [cup.id] : []
                if queue == .replay {
                    try await waitUntil {
                        peerLog.resultIDs == resultsBeforeClear && !coordinator.controllerDeliveryInProgressForTesting
                    }
                    await peer.interruptForTesting()
                    try await waitUntil { host.players.contains { $0.id == peerID && !$0.isConnected } }
                    await peer.connect(host: "127.0.0.1", port: port)
                    try await waitUntil { heldLayout.isWaiting && coordinator.statusMessage == "Peer reconnected" }
                }
                try #require(peerLog.resultIDs == resultsBeforeClear)
                try #require(coordinator.historyPersistenceError == nil)

                if failure != .none {
                    let blockedArchive = failure == .matches ? matchArchive : cupArchive
                    try FileManager.default.removeItem(at: blockedArchive)
                    try FileManager.default.createDirectory(at: blockedArchive, withIntermediateDirectories: false)
                }
                coordinator.perform(.back)
                try #require(coordinator.phase == .gameMenu)
                coordinator.perform(.down)
                coordinator.perform(.select)
                try #require(coordinator.phase == .history)
                coordinator.requestHistoryClear()
                await coordinator.confirmHistoryClear()
                let retainedMatches = failure == .matches ? cup.matchRecordIDs : []
                let retainedCups = failure == .cups ? [cup.id] : []
                #expect(coordinator.historyRecords.reversed().map(\.id) == retainedMatches)
                #expect(coordinator.cupRecords.map(\.id) == retainedCups)
                #expect((coordinator.historyPersistenceError != nil) == (failure != .none))

                heldLayout.release()
                try await waitUntil { coordinator.controllerDeliveryIDForTesting(for: peer.controllerID) == nil }
                // The next roster reaches the peer after any results sent from the held queue.
                await arrival.connect(host: "127.0.0.1", port: port)
                try await waitUntil { peerLog.roster?.contains(where: { $0.displayName == "Arrival" }) == true }
                #expect(peerLog.resultIDs == resultsBeforeClear + retainedMatches + retainedCups)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: CupReplayReturn.allCases)
    func missedCupResultReplayFollowsTheHostSessionLifecycle(route: CupReplayReturn) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let heldLayout = CleanupGate()
            let heldHistoryLoad = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let originalConnection = ControllerConnection(displayName: "Peer")
            let reconnectGrace = route == .freshAdmission ? .zero : PartyNetConstants.reconnectGrace
            let host = PartyHost(reconnectGrace: reconnectGrace) { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if await originalConnection.matches(ObjectIdentifier(connection), sending: message),
                       case .layout(.game)? = PresentationLog.decode(message) {
                        await heldLayout.wait()
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            }
            let sameAdmission = route == .sameAdmission || route == .memoryOnly
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { if route == .memoryOnly { try? FileManager.default.removeItem(at: parent) } }
            if route == .memoryOnly { try Data("blocked".utf8).write(to: parent) }
            let archive = parent.appendingPathComponent("history-v1.json")
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--disable-effects"] +
                    (route == .memoryOnly ? [] : ["--ui-testing"])),
                historyFileURL: archive, host: host
            )
            let controllerID = ControllerID()
            let captain = PartyClient(displayName: "Captain")
            let original = PartyClient(controllerID: controllerID, displayName: "Peer")
            let returning = PartyClient(controllerID: controllerID, displayName: "Peer")
            let outsider = PartyClient(displayName: "Arrival")
            let captainLog = PresentationLog()
            let originalLog = PresentationLog()
            let returningLog = PresentationLog()
            let outsiderLog = PresentationLog()
            let listeners = [captainLog.observe(captain), originalLog.observe(original),
                             returningLog.observe(returning), outsiderLog.observe(outsider)]
            defer { listeners.forEach { $0.cancel() } }

            try await withHostCleanup(coordinator, clients: [captain, original, returning, outsider],
                                      gates: [heldLayout, heldHistoryLoad]) {
                await coordinator.start()
                let port = try #require(host.port)
                let hostInstanceID = host.hostInstanceID
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await original.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(original.player?.id)
                try await waitUntil { coordinator.captainID == captainID && originalLog.roster?.count == 2 }
                let originalAdmission = try #require(host.admissionID(for: controllerID))
                try selectThreeCupEvents(coordinator)
                let outcome = gameOutcome(for: host.players, winner: captainID)
                let readyTime = ContinuousClock().now
                for event in 0..<3 {
                    coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    if event == 0 { try await waitUntil { heldLayout.isWaiting } }
                    await coordinator.finishCurrentMatchForTesting(outcome)
                }
                let cup = try #require(coordinator.cupRecords.first)
                try await waitUntil { captainLog.cupResults.map(\.id) == [cup.id] }
                #expect(originalLog.resultIDs.isEmpty)
                coordinator.perform(.back)
                try #require(coordinator.phase == .gameMenu)
                if route == .memoryOnly {
                    #expect(coordinator.matchHistoryPersistenceError != nil)
                    #expect(coordinator.cupHistoryPersistenceError != nil)
                    #expect(!FileManager.default.fileExists(atPath: archive.path))
                    #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("cups-v1.json").path))
                }
                if !sameAdmission && route != .freshAdmission {
                    await original.stop()
                    await captain.stop()
                }
                switch route {
                case .sameAdmission, .memoryOnly, .freshAdmission:
                    await original.interruptForTesting()
                    try await waitUntil {
                        host.applicationConnectionID(for: peerID) == nil &&
                            (sameAdmission || host.admissionID(for: controllerID) == nil)
                    }
                case .overloadRecovery, .overloadDuringHistoryClear:
                    if route == .overloadDuringHistoryClear {
                        coordinator.setBeforeInstallingHistoryForTesting { await heldHistoryLoad.wait() }
                    }
                    await coordinator.simulateHostEventStreamEndingForTesting()
                    if route == .overloadDuringHistoryClear {
                        try await waitUntil { heldHistoryLoad.isWaiting }
                        let loadOperation = try #require(coordinator.historyOperationIDForTesting)
                        let clear = Task {
                            coordinator.requestHistoryClear()
                            await coordinator.confirmHistoryClear()
                        }
                        defer { clear.cancel() }
                        try await waitUntil {
                            guard let operation = coordinator.historyOperationIDForTesting else { return false }
                            return operation != loadOperation
                        }
                        heldHistoryLoad.release()
                        await clear.value
                    }
                    try await waitUntil(timeout: .seconds(5)) {
                        coordinator.phase == .lobby && coordinator.statusMessage == "Ready for controllers" &&
                            host.port != nil && host.admissionID(for: controllerID) == nil
                    }
                case .explicitRestart:
                    await coordinator.stop()
                    await coordinator.start()
                }
                heldLayout.release()
                let expectedHistory = route == .overloadDuringHistoryClear ? [] : [cup.id]
                try #require(coordinator.cupRecords.map(\.id) == expectedHistory)
                #expect((host.hostInstanceID != hostInstanceID) == (route == .explicitRestart))

                let returnPort = try #require(host.port)
                await returning.connect(host: "127.0.0.1", port: returnPort)
                try await waitUntil {
                    returningLog.latest != nil &&
                        coordinator.controllerDeliveryIDForTesting(for: controllerID) == nil
                }
                let admission = try #require(host.admissionID(for: controllerID))
                #expect((admission == originalAdmission) == sameAdmission)

                // Trigger more work after the first worker exits, then wait for a later layout on both connections.
                await outsider.connect(host: "127.0.0.1", port: returnPort)
                try await waitUntil {
                    returningLog.roster?.contains { $0.displayName == "Arrival" } == true &&
                        outsiderLog.roster?.contains { $0.displayName == "Peer" } == true &&
                        !coordinator.controllerDeliveryInProgressForTesting
                }
                coordinator.perform(coordinator.phase == .lobby ? .select : .down)
                try #require(coordinator.phase == .gameMenu)
                try await waitUntil {
                    returningLog.menuSelections.last == coordinator.menuSelection &&
                        outsiderLog.menuSelections.last == coordinator.menuSelection
                }
                let expectedMatches = sameAdmission ? cup.matchRecordIDs : []
                let expectedCups = route == .explicitRestart ? [] : expectedHistory
                #expect(returningLog.resultIDs == expectedMatches + expectedCups)
                #expect(outsiderLog.resultIDs.isEmpty)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: CupSaveCheckpoint.allCases, [false, true])
    func cupSaveOverlappingRestartReplaysOnlyWithinTheSameHostSession(
        checkpoint: CupSaveCheckpoint, explicitRestart: Bool
    ) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let matchArchive = directory.appendingPathComponent("history.json")
            let cupArchive = directory.appendingPathComponent("cups-v1.json")
            defer { try? FileManager.default.removeItem(at: directory) }
            let pendingSave = CleanupGate()
            let host = PartyHost()
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--disable-effects"]), historyFileURL: matchArchive, host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let original = PartyClient(displayName: "Peer")
            let returning = PartyClient(controllerID: original.controllerID, displayName: "Peer")
            let originalLog = PresentationLog()
            let returningLog = PresentationLog()
            let listeners = [originalLog.observe(original), returningLog.observe(returning)]
            defer { listeners.forEach { $0.cancel() } }

            try await withHostCleanup(coordinator, clients: [captain, original, returning], gates: [pendingSave]) {
                await coordinator.start()
                let port = try #require(host.port)
                let hostInstanceID = host.hostInstanceID
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await original.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(original.player?.id)
                try await waitUntil { coordinator.captainID == captainID && originalLog.roster?.count == 2 }
                try selectThreeCupEvents(coordinator)
                let gameIDs = coordinator.selectedCupGameIDs
                let outcome = gameOutcome(for: host.players, winner: captainID)
                let readyTime = ContinuousClock().now
                for event in 0..<2 {
                    coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    await coordinator.finishCurrentMatchForTesting(outcome)
                }
                coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(2)))
                try #require(coordinator.phase == .playing)
                switch checkpoint {
                case .finalMatch: coordinator.setFinishMatchCheckpointForTesting { await pendingSave.wait() }
                case .cup: coordinator.setFinishCupCheckpointForTesting { await pendingSave.wait() }
                }
                coordinator.handleGameEventsForTesting([.completed(outcome)])
                try await waitUntil { pendingSave.isWaiting }
                let appendOperation = try #require(coordinator.historyOperationIDForTesting)
                let savedMatches = await JSONRecordStore<MatchRecord>(fileURL: matchArchive).all()
                try #require(savedMatches.map(\.gameID) == gameIDs)
                let matchIDs = savedMatches.map(\.id)
                let savedCupIDs = await JSONRecordStore<CupRecord>(fileURL: cupArchive).all().map(\.id)
                try #require(savedCupIDs.count == (checkpoint == .cup ? 1 : 0))
                #expect(coordinator.phase == .finishing(outcome))
                #expect(coordinator.currentScene == nil)
                #expect(!coordinator.canStart)
                coordinator.perform(.select)
                #expect(coordinator.phase == .finishing(outcome))
                let publishedIDs = checkpoint == .finalMatch ? Array(matchIDs.prefix(2)) : matchIDs
                #expect(coordinator.historyRecords.reversed().map(\.id) == publishedIDs)
                #expect(coordinator.cupRecords.isEmpty)
                #expect(originalLog.cupResults.isEmpty)
                await original.stop()
                await captain.stop()

                var restart: Task<Void, Never>?
                if explicitRestart {
                    await coordinator.stop()
                    restart = Task { await coordinator.start() }
                } else {
                    coordinator.setBeforeInstallingHistoryForTesting {
                        // Recovery must load after the final match operation finishes both writes.
                        let cups = await JSONRecordStore<CupRecord>(fileURL: cupArchive).all()
                        #expect(cups.map(\.matchRecordIDs) == [matchIDs])
                    }
                    await coordinator.simulateHostEventStreamEndingForTesting()
                }
                try await waitUntil {
                    guard let operation = coordinator.historyOperationIDForTesting else { return false }
                    return operation != appendOperation && host.port == nil
                }
                pendingSave.release()
                await restart?.value
                try await waitUntil { coordinator.statusMessage == "Ready for controllers" && host.port != nil }
                #expect((host.hostInstanceID != hostInstanceID) == explicitRestart)
                try #require(coordinator.phase == .lobby)
                #expect(coordinator.historyRecords.reversed().map(\.id) == matchIDs)
                let persistedCups = await JSONRecordStore<CupRecord>(fileURL: cupArchive).all()
                #expect(coordinator.cupRecords.map(\.id) == persistedCups.map(\.id))
                // A stop at either save still keeps the finished Cup; only its replay is tied to the session.
                try #require(persistedCups.count == 1)
                let persistedCup = try #require(persistedCups.first)
                if checkpoint == .cup { #expect([persistedCup.id] == savedCupIDs) }
                #expect(persistedCup.matchRecordIDs == matchIDs)
                #expect(coordinator.cupRecords.first?.matchRecordIDs == matchIDs)
                #expect(persistedCup.gameIDs == gameIDs)
                #expect(persistedCup.standings.map(\.controllerID) == [captain.controllerID, original.controllerID])
                #expect(persistedCup.standings.map(\.points) == [24, 18])
                #expect(persistedCup.standings.map(\.eventWins) == [3, 0])
                #expect(coordinator.cupRecords.first?.standings == persistedCup.standings)

                let returnPort = try #require(host.port)
                await returning.connect(host: "127.0.0.1", port: returnPort)
                try await waitUntil {
                    returningLog.latest != nil && coordinator.captainID != nil &&
                        coordinator.controllerDeliveryIDForTesting(for: returning.controllerID) == nil
                }
                // A later layout acts as a wire barrier for the new connection's replay.
                coordinator.perform(.select)
                try await waitUntil { returningLog.menuSelections.last == coordinator.menuSelection }
                #expect(returningLog.resultIDs == (explicitRestart ? [] : persistedCups.map(\.id)))
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func cupReplayKeepsOnlyTheEightMostRecentDistinctCups() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost()
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let peerLog = PresentationLog()
            let listener = peerLog.observe(peer)
            defer { listener.cancel() }

            try await withHostCleanup(coordinator, clients: [captain, peer]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await peer.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(peer.player?.id)
                try await waitUntil { coordinator.captainID == captainID && peerLog.roster?.count == 2 }

                let outcome = gameOutcome(for: host.players, winner: captainID)
                // The duplicate Cup gets a different champion, so the screen shows which record won.
                let duplicateOutcome = gameOutcome(for: host.players, winner: peerID)
                let readyTime = ContinuousClock().now
                var completedCupIDs: [UUID] = []
                for cupIndex in 0..<10 {
                    let duplicateID = cupIndex == 9 ? try #require(completedCupIDs.first) : nil
                    coordinator.setNextCupIDForTesting(duplicateID)
                    try selectThreeCupEvents(coordinator)
                    for event in 0..<3 {
                        let now = readyTime.advanced(by: .seconds(cupIndex * 3 + event))
                        coordinator.perform(.select, source: .controller(peerID), now: now)
                        try #require(coordinator.phase == .playing)
                        await coordinator.finishCurrentMatchForTesting(
                            duplicateID == nil ? outcome : duplicateOutcome
                        )
                    }
                    guard case .cupComplete(let cup) = coordinator.phase else {
                        Issue.record("Expected the Cup completion screen")
                        return
                    }
                    if let duplicateID {
                        // A duplicate ID shows the Cup already in history, not the unsaved one.
                        let storedCup = try #require(coordinator.cupRecords.first { $0.id == duplicateID })
                        #expect(cup == storedCup)
                        #expect(cup.champions.map(\.controllerID) == [captain.controllerID])
                        #expect(coordinator.statusMessage == "Captain won the Party Cup")
                    } else {
                        completedCupIDs.append(cup.id)
                    }
                    #expect(coordinator.cupRecords.reversed().map(\.id) == completedCupIDs)
                    coordinator.perform(.back)
                    try #require(coordinator.phase == .gameMenu)
                }
                try await waitUntil {
                    peerLog.cupResults.map(\.id) == completedCupIDs && !coordinator.controllerDeliveryInProgressForTesting
                }
                await peer.interruptForTesting()
                try await waitUntil { host.applicationConnectionID(for: peerID) == nil }
                await peer.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    coordinator.statusMessage == "Peer reconnected" && !coordinator.controllerDeliveryInProgressForTesting
                }
                coordinator.perform(.down)
                try await waitUntil { peerLog.menuSelections.last == coordinator.menuSelection }
                #expect(peerLog.cupResults.map(\.id) == completedCupIDs + completedCupIDs.dropFirst())
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func cupPointsAndFinalResultFollowTheControllerAcrossAdmissions() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost()
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let captain = PartyClient(displayName: "Captain")
            let controllerID = ControllerID()
            let original = PartyClient(controllerID: controllerID, displayName: "Peer")
            let readmitted = PartyClient(controllerID: controllerID, displayName: "Peer")
            let peerLog = PresentationLog()
            let peerListener = peerLog.observe(readmitted)
            defer { peerListener.cancel() }

            try await withHostCleanup(coordinator, clients: [captain, original, readmitted]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await original.connect(host: "127.0.0.1", port: port)
                let originalID = try #require(original.player?.id)
                // Receiving a welcome can precede the host's membership commit.
                try await waitUntil { coordinator.captainID == captainID && coordinator.connectedHumanCount == 2 }
                let originalAdmission = try #require(host.admissionID(for: controllerID))
                try selectThreeCupEvents(coordinator)

                coordinator.perform(.select, source: .controller(originalID))
                try #require(coordinator.phase == .playing)
                await coordinator.finishCurrentMatchForTesting(gameOutcome(for: host.players, winner: originalID))
                let openingPoints = try #require(coordinator.cupPoints[controllerID])
                #expect(openingPoints == 8)

                await original.stop()
                try await waitUntil {
                    host.admissionID(for: controllerID) == nil && coordinator.connectedHumanCount == 1
                }
                await readmitted.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(readmitted.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 2 }
                let newAdmission = try #require(host.admissionID(for: controllerID))
                try #require(newAdmission != originalAdmission)
                let outcome = gameOutcome(for: host.players, winner: captainID)
                let readyTime = ContinuousClock().now
                for event in 1..<3 {
                    coordinator.perform(.select, source: .controller(peerID), now: readyTime.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    await coordinator.finishCurrentMatchForTesting(outcome)
                }
                guard case .cupComplete(let cup) = coordinator.phase else {
                    Issue.record("Expected the completed Cup")
                    return
                }
                try await waitUntil { peerLog.cupResults.count == 1 }
                let liveResult = try #require(peerLog.cupResults.first)
                #expect(liveResult.id == cup.id)
                #expect(liveResult.points == openingPoints + 12)
                #expect(liveResult.eventWins == 1)

                await readmitted.interruptForTesting()
                try await waitUntil { host.players.contains { $0.id == peerID && !$0.isConnected } }
                await readmitted.connect(host: "127.0.0.1", port: port)
                try #require(host.admissionID(for: controllerID) == newAdmission)
                try await waitUntil { peerLog.cupResults.count == 2 }
                #expect(peerLog.cupResults == [liveResult, liveResult])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func queuedCuesDropExpiredAndExcessEffectsInOrder() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let expiryGate = CleanupGate()
            let capacityGate = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let firstCue = DeviceCue(colorHex: "#FF9F0A")
            let secondCue = DeviceCue(colorHex: "#FF9F0A")
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if case .deviceCue(let cue)? = PresentationLog.decode(message) {
                        if cue.id == firstCue.id { await expiryGate.wait() }
                        if cue.id == secondCue.id { await capacityGate.wait() }
                    }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            var now = ContinuousClock().now
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                host: host, presentationNow: { now }
            )
            let captain = PartyClient(displayName: "Captain")
            let peer = PartyClient(displayName: "Peer")
            let captainLog = PresentationLog()
            let peerLog = PresentationLog()
            let captainListener = captainLog.observe(captain)
            let peerListener = peerLog.observe(peer)
            defer {
                captainListener.cancel()
                peerListener.cancel()
            }

            try await withHostCleanup(coordinator, clients: [captain, peer], gates: [expiryGate, capacityGate]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await peer.connect(host: "127.0.0.1", port: port)
                let peerID = try #require(peer.player?.id)
                try await waitUntil { coordinator.captainID == captainID && captainLog.roster?.count == 2 }
                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)

                let expired = DeviceCue(colorHex: "#FF0000")
                let expiryMarker = DeviceCue(colorHex: "#FFFFFF")
                coordinator.handleGameEventsForTesting([
                    .deviceCue(peerID, firstCue), .deviceCue(peerID, expired), .deviceCue(captainID, expiryMarker),
                ])
                try await waitUntil { expiryGate.isWaiting && captainLog.cueIDs.contains(expiryMarker.id) }

                now = now.advanced(by: .milliseconds(250))
                let fresh = DeviceCue(colorHex: "#00FF00")
                coordinator.handleGameEventsForTesting([.deviceCue(peerID, fresh)])
                expiryGate.release()
                try await waitUntil { peerLog.cueIDs.contains(fresh.id) }
                #expect(!peerLog.cueIDs.contains(expired.id))

                coordinator.handleGameEventsForTesting([.deviceCue(peerID, secondCue)])
                try await waitUntil { capacityGate.isWaiting }
                let burst = (0..<10).map { _ in DeviceCue(colorHex: "#0000FF") }
                let burstMarker = DeviceCue(colorHex: "#FFFFFF")
                coordinator.handleGameEventsForTesting(
                    burst.map { .deviceCue(peerID, $0) } + [.deviceCue(captainID, burstMarker)]
                )
                try await waitUntil { captainLog.cueIDs.contains(burstMarker.id) }
                capacityGate.release()
                let burstIDs = burst.map(\.id)
                try await waitUntil { peerLog.cueIDs.contains(burstIDs[9]) }
                #expect(peerLog.cueIDs.filter { burstIDs.contains($0) } == Array(burstIDs.suffix(8)))
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func failedStartLetsTheOldControllerWorkerRemoveItsEntry() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = CleanupGate()
            let writeClock = AnyClock(TestClock())
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlWriteClock: writeClock) { connection, message in
                    if PresentationLog.menu(in: message) != nil { await gate.wait() }
                    try Task.checkCancellation()
                    try await connection.send(message)
                }
            })
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]), host: host
            )
            let controllerID = ControllerID()
            let client = PartyClient(controllerID: controllerID, displayName: "Captain")
            try await withHostCleanup(coordinator, clients: [client], gates: [gate]) {
                await coordinator.start()
                let port = try #require(host.port)
                await client.connect(host: "127.0.0.1", port: port)
                let playerID = try #require(client.player?.id)
                try await waitUntil { coordinator.captainID == playerID }
                coordinator.perform(.select)
                try await waitUntil { gate.isWaiting }
                let workerID = try #require(coordinator.controllerDeliveryIDForTesting(for: controllerID))

                await coordinator.simulateSuspendedStartFailureForTesting {}
                try #require(coordinator.controllerDeliveryIDForTesting(for: controllerID) == workerID)
                gate.release()
                try await waitUntil { coordinator.controllerDeliveryIDForTesting(for: controllerID) == nil }
            }
        }
    }

    @Test func stoppedCoordinatorCannotBeRevivedBySuspendedMatchCompletion() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "four-way-match", "--disable-effects",
        ]))
        await coordinator.start()
        let gate = CleanupGate()
        coordinator.setFinishMatchCheckpointForTesting { await gate.wait() }
        let outcome = GameOutcome(
            title: "MATCH OVER", subtitle: "Done", winner: bottom,
            playerOutcomes: [.init(playerID: bottom, outcome: .won)], metrics: []
        )
        let completion = Task { await coordinator.finishCurrentMatchForTesting(outcome) }
        defer {
            gate.release()
            completion.cancel()
        }
        try await waitUntil { gate.isWaiting }

        await coordinator.stop()
        gate.release()
        await completion.value

        #expect(coordinator.phase == .lobby)
        #expect(coordinator.currentScene == nil)
        coordinator.displaySceneState = .active
        #expect(coordinator.displayWake() == .off)
    }

    @Test func stoppedCoordinatorCannotBeRevivedBySuspendedCupCompletion() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-final-match", "--disable-effects",
        ]))
        await coordinator.start()
        let gate = CleanupGate()
        coordinator.setFinishCupCheckpointForTesting { await gate.wait() }
        let players = coordinator.host.players
        let outcome = GameOutcome(
            title: "CUP COMPLETE",
            subtitle: "Done",
            winner: players.first?.id,
            playerOutcomes: players.map {
                .init(playerID: $0.id, outcome: $0.id == players.first?.id ? .won : .lost)
            },
            metrics: [],
            standings: players.enumerated().map {
                .init(playerID: $0.element.id, rank: $0.offset + 1, score: 100 - $0.offset)
            }
        )
        let completion = Task { await coordinator.finishCurrentMatchForTesting(outcome) }
        defer {
            gate.release()
            completion.cancel()
        }
        try await waitUntil { gate.isWaiting }

        await coordinator.stop()
        gate.release()
        await completion.value

        #expect(coordinator.phase == .lobby)
        #expect(coordinator.currentScene == nil)
        #expect(coordinator.cupRecords.isEmpty)
    }

    @Test func conflictingFinalMatchShowsSavedResultWithoutRotatingOrScoring() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-final-match", "--disable-effects",
        ]))
        await coordinator.start()
        let start = try #require(coordinator.matchStartForTesting)
        let players = start.participants.map(\.player)
        let originalOrder = coordinator.turnOrder
        var previous = MatchProgress.playing(start)
        let finish = previous.finish(
            start.id, outcome: gameOutcome(for: players, winner: bottom),
            endedAt: start.startedAt.addingTimeInterval(1), livePlayers: [:]
        )
        let saved = try #require(finish?.batch.match)
        await coordinator.appendHistoryForTesting(saved)
        await coordinator.finishCurrentMatchForTesting(gameOutcome(for: players, winner: top))

        #expect(coordinator.phase == .history)
        #expect(coordinator.historyRecords == [saved])
        #expect(coordinator.historySelection == 0)
        #expect(coordinator.turnOrder == originalOrder)
        #expect(coordinator.selectedCupGameIDs.isEmpty)
        #expect(coordinator.cupRecords.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func duplicateCupCompletionScoresTheMatchOnce() async throws {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-final-match", "--disable-effects",
        ]))
        await coordinator.start()
        let gate = CleanupGate()
        coordinator.setFinishMatchCheckpointForTesting { await gate.wait() }
        let players = coordinator.host.players
        let winner = try #require(players.first?.id)
        let outcome = gameOutcome(for: players, winner: winner)
        let first = Task { await coordinator.finishCurrentMatchForTesting(outcome) }
        defer {
            gate.release()
            first.cancel()
        }
        try await waitUntil { gate.isWaiting }

        // A second finisher arriving while the first one saves must return without scoring again.
        @MainActor final class Flag { var isSet = false }
        let duplicateReturned = Flag()
        let duplicate = Task {
            await coordinator.finishCurrentMatchForTesting(outcome)
            duplicateReturned.isSet = true
        }
        defer { duplicate.cancel() }
        try await waitUntil { duplicateReturned.isSet }
        gate.release()
        await first.value

        let match = try #require(coordinator.historyRecords.first)
        #expect(coordinator.historyRecords.count == 1)
        let cup = try #require(coordinator.cupRecords.first)
        #expect(coordinator.cupRecords.count == 1)
        #expect(cup.matchRecordIDs == [match.id])
        #expect(cup.standings.map(\.eventWins).reduce(0, +) == 1)
        #expect(coordinator.phase == .cupComplete(cup))
    }

    @Test(arguments: CupSaveCheckpoint.allCases)
    func finalCupSurvivesOneFailedArchiveWrite(blocked: CupSaveCheckpoint) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let matchURL = directory.appendingPathComponent("history-v1.json")
        let cupURL = directory.appendingPathComponent("cups-v1.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = HostCoordinator(
            configuration: .init(arguments: ["PartyBox", "--scenario", "cup-final-match", "--disable-effects"]),
            historyFileURL: matchURL
        )
        try await withHostCleanup(coordinator) {
            await coordinator.start()
            // A directory at exactly one archive path makes that file replacement fail.
            let matchBlocked = blocked == .finalMatch
            try FileManager.default.createDirectory(at: matchBlocked ? matchURL : cupURL, withIntermediateDirectories: true)
            let players = coordinator.host.players
            let winner = try #require(players.first?.id)
            await coordinator.finishCurrentMatchForTesting(gameOutcome(for: players, winner: winner))

            let match = try #require(coordinator.historyRecords.first)
            let cup = try #require(coordinator.cupRecords.first)
            #expect(coordinator.phase == .cupComplete(cup))
            #expect(cup.matchRecordIDs == [match.id])
            let winnerID = try #require(match.participants.first { $0.outcome == .won }?.controllerID)
            #expect(cup.champions.map(\.controllerID) == [winnerID])
            #expect((coordinator.matchHistoryPersistenceError != nil) == matchBlocked)
            #expect((coordinator.cupHistoryPersistenceError != nil) == !matchBlocked)

            let savedMatches = await JSONRecordStore<MatchRecord>(fileURL: matchURL).all()
            let savedCups = await JSONRecordStore<CupRecord>(fileURL: cupURL).all()
            #expect(savedMatches.map(\.id) == (matchBlocked ? [] : [match.id]))
            #expect(savedCups.map(\.id) == (matchBlocked ? [cup.id] : []))
            #expect(savedCups.first?.matchRecordIDs == (matchBlocked ? [match.id] : nil))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func clearQueuedAtFinalMatchRunsAfterBothCupWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let matchURL = directory.appendingPathComponent("history-v1.json")
        let cupURL = directory.appendingPathComponent("cups-v1.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = HostCoordinator(
            configuration: .init(arguments: ["PartyBox", "--scenario", "cup-final-match", "--disable-effects"]),
            historyFileURL: matchURL
        )
        let pendingSave = CleanupGate()
        try await withHostCleanup(coordinator, gates: [pendingSave]) {
            await coordinator.start()
            let players = coordinator.host.players
            let winner = try #require(players.first?.id)
            coordinator.setFinishMatchCheckpointForTesting { await pendingSave.wait() }
            var writtenCups: [CupRecord] = []
            coordinator.setFinishCupCheckpointForTesting {
                writtenCups = await JSONRecordStore<CupRecord>(fileURL: cupURL).all()
            }
            coordinator.handleGameEventsForTesting([.completed(gameOutcome(for: players, winner: winner))])
            try await waitUntil { pendingSave.isWaiting }
            let appendID = try #require(coordinator.historyOperationIDForTesting)
            let matches = await JSONRecordStore<MatchRecord>(fileURL: matchURL).all()
            try #require(matches.count == 1)

            coordinator.requestHistoryClear()
            let clear = Task { await coordinator.confirmHistoryClear() }
            // Establish that clear has joined the queue before releasing the match write.
            try await waitUntil { coordinator.historyOperationIDForTesting.map { $0 != appendID } == true }
            pendingSave.release()
            await clear.value

            #expect(writtenCups.map(\.matchRecordIDs) == [matches.map(\.id)])
            #expect(coordinator.historyRecords.isEmpty && coordinator.cupRecords.isEmpty)
            #expect(coordinator.historyPersistenceError == nil)
            #expect(await JSONRecordStore<MatchRecord>(fileURL: matchURL).all().isEmpty)
            #expect(await JSONRecordStore<CupRecord>(fileURL: cupURL).all().isEmpty)
        }
    }

    @Test func failedCupEventStartDoesNotAdvanceTheEventIndex() async {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-standings", "--disable-effects",
        ]))
        await coordinator.start()
        #expect(coordinator.cupEventIndex == 0)

        coordinator.perform(.select)

        #expect(coordinator.cupEventIndex == 0)
        guard case .cupStandings = coordinator.phase else {
            Issue.record("A failed event start must leave the Cup on its standings screen")
            await coordinator.stop()
            return
        }
        await coordinator.stop()
    }

    @Test func centralizedGameStartEligibilityEnforcesMinimumAndMaximumPlayers() {
        let descriptor = GameDescriptor(
            id: "two-player", title: "Two Player", summary: "Test",
            minimumPlayers: 2, maximumPlayers: 2
        )
        let participants = (0..<3).map { index in
            let player = PlayerInfo(
                id: PlayerID(UInt8(index)),
                displayName: "P\(index)",
                colorHex: PlayerPalette.color(for: PlayerID(UInt8(index)))
            )
            return GameParticipant(player: player, controllerID: ControllerID())
        }

        #expect(MatchSeries.participantsForStart(
            Array(participants.prefix(1)), descriptor: descriptor
        ) == nil)
        #expect(MatchSeries.participantsForStart(
            participants, descriptor: descriptor
        ) == Array(participants.prefix(2)))
    }

    @Test func selectedPongModifierAppliesToBenchMatchesToo() throws {
        let game = try #require(PartyGames.all().first)
        #expect(game.descriptor.id == "pong")
        let fastBall = try #require(game.descriptor.modifiers.first)
        #expect(MatchSeries.applicableModifier(fastBall, available: game.availableModifiers(participantCount: 4)) == fastBall)
        #expect(MatchSeries.applicableModifier(fastBall, available: game.availableModifiers(participantCount: 8)) == fastBall)
        let foreign = GameModifierDescriptor(id: "not-a-pong-modifier", title: "NOPE", detail: "")
        #expect(MatchSeries.applicableModifier(foreign, available: game.availableModifiers(participantCount: 4)) == nil)
    }

    @Test func captainCanBuildAThreeEventCupAndScoreTheFirstEvent() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            await coordinator.start()
            let port = try #require(coordinator.host.port)
            let captain = PartyClient(displayName: "Captain")
            let teammate = PartyClient(displayName: "Teammate")
            await captain.connect(host: "127.0.0.1", port: port)
            await teammate.connect(host: "127.0.0.1", port: port)
            try await waitUntil { coordinator.connectedHumanCount == 2 }
            let teammateID = try #require(teammate.player?.id)

            coordinator.perform(.select)
            let cupIndex = try #require(coordinator.menuItems.firstIndex(of: "PARTY CUP"))
            for _ in 0..<cupIndex { coordinator.perform(.down) }
            #expect(coordinator.menuItems[coordinator.menuSelection] == "PARTY CUP")
            #expect(!coordinator.controlStatusForTesting(teammateID).canToggleReady)
            coordinator.perform(.select)
            #expect(coordinator.phase == .cupSetup)
            #expect(!coordinator.controlStatusForTesting(teammateID).canToggleReady)

            coordinator.perform(.select)
            coordinator.perform(.down)
            coordinator.perform(.select)
            coordinator.perform(.down)
            coordinator.perform(.select)
            #expect(coordinator.selectedCupGameIDs.count == 3)
            #expect(coordinator.controlStatusForTesting(teammateID).canToggleReady)
            #expect(coordinator.controlStatusForTesting(teammateID).captainStarts)
            moveToCupStart(coordinator)
            #expect(!coordinator.controlStatusForTesting(teammateID).captainStarts)
            coordinator.perform(.select, source: .controller(teammateID))
            #expect(coordinator.phase == .playing)

            let players = coordinator.host.players
            let standings = players.enumerated().map {
                GameStanding(playerID: $0.element.id, rank: $0.offset + 1, score: 100 - $0.offset)
            }
            let winner = try #require(players.first?.id)
            coordinator.displaySceneState = .active
            await coordinator.finishCurrentMatchForTesting(.init(
                title: "EVENT COMPLETE",
                subtitle: "Done",
                winner: winner,
                playerOutcomes: players.map { .init(playerID: $0.id, outcome: $0.id == winner ? .won : .lost) },
                metrics: [],
                standings: standings
            ))
            guard case .cupStandings = coordinator.phase else {
                Issue.record("Expected cup standings after the first event")
                return
            }
            #expect(coordinator.cupLeaderboard.first?.points == 8)
            if case .grace(let deadline) = coordinator.displayWake() {
                coordinator.perform(.select, source: .controller(teammateID), now: deadline)
                #expect(coordinator.displayWake(at: deadline) == .match)
            } else {
                Issue.record("Expected a display grace deadline between Cup events")
            }
            await teammate.stop()
            await captain.stop()
            await coordinator.stop()
        }
    }

    @Test func rejectedFourthCupEventKeepsReadyVotes() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let clients = (1...4).map { PartyClient(displayName: "Human \($0)") }
            try await withHostCleanup(coordinator, clients: clients) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                for client in clients { await client.connect(host: "127.0.0.1", port: port) }
                try await waitUntil { coordinator.connectedHumanCount == 4 }
                let ids = try clients.map { try #require($0.player?.id) }

                enterCupSetup(coordinator)
                for index in 0..<3 {
                    coordinator.perform(.select)
                    if index < 2 { coordinator.perform(.down) }
                }
                let selected = coordinator.selectedCupGameIDs
                #expect(selected.count == 3)
                #expect(coordinator.requiredReadyCount == 3)

                coordinator.perform(.select, source: .controller(ids[1]))
                #expect(coordinator.readyPlayerIDs == [ids[1]])
                coordinator.perform(.down)
                try await waitUntil { !coordinator.controllerDeliveryInProgressForTesting }
                let broadcastsBeforeRejection = coordinator.layoutBroadcastRequestCountForTesting
                coordinator.perform(.select)
                #expect(coordinator.selectedCupGameIDs == selected)
                #expect(coordinator.readyPlayerIDs == [ids[1]])
                #expect(coordinator.layoutBroadcastRequestCountForTesting == broadcastsBeforeRejection)

                moveToCupStart(coordinator)
                #expect(coordinator.readyPlayerIDs == [ids[1]])
                coordinator.perform(.select, source: .controller(ids[2]))
                #expect(coordinator.phase == .playing)
                #expect(coordinator.readyPlayerIDs.isEmpty)
            }
        }
    }

    @Test func leavingACompletedCupRestoresThePartyCupMenuSelection() async {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "cup-complete", "--disable-effects",
        ]))
        await coordinator.start()
        guard case .cupComplete = coordinator.phase else {
            Issue.record("Expected the completed Party Cup fixture")
            return
        }

        coordinator.perform(.back)

        #expect(coordinator.phase == .gameMenu)
        #expect(coordinator.menuItems[coordinator.menuSelection] == "PARTY CUP")
        #expect(coordinator.botDifficultyChange == nil)
        await coordinator.stop()
    }

    @Test func leavingGameOverClearsTheBotDifficultyChange() async {
        let coordinator = HostCoordinator(configuration: .init(arguments: [
            "PartyBox", "--ui-testing", "--scenario", "game-over", "--disable-effects",
        ]))
        await coordinator.start()
        guard case .gameOver = coordinator.phase else {
            Issue.record("Expected the game-over fixture")
            return
        }
        #expect(coordinator.botDifficultyChange != nil)

        coordinator.perform(.back)

        #expect(coordinator.phase == .gameMenu)
        #expect(coordinator.botDifficultyChange == nil)
        await coordinator.stop()
    }

    @Test func mixedMatchDifficultyMovesOneStepAndClamps() {
        let coordinator = isolatedHostCoordinator()
        let human = PlayerInfo(id: bottom, displayName: "Ada", colorHex: "#32E6FF")
        let bot = PlayerInfo(
            id: top, displayName: "Bot", colorHex: "#FF4FD8", kind: .bot
        )
        let participants = [human, bot].map {
            GameParticipant(player: $0, controllerID: ControllerID())
        }
        func outcome(winner: PlayerID?) -> GameOutcome {
            GameOutcome(title: "Done", subtitle: "", winner: winner, playerOutcomes: [], metrics: [])
        }

        coordinator.updateBotDifficultyForTesting(outcome: outcome(winner: bottom), participants: participants)
        #expect(coordinator.currentBotDifficulty == .hard)
        coordinator.updateBotDifficultyForTesting(outcome: outcome(winner: bottom), participants: participants)
        #expect(coordinator.currentBotDifficulty == .hard)
        coordinator.updateBotDifficultyForTesting(outcome: outcome(winner: top), participants: participants)
        #expect(coordinator.currentBotDifficulty == .normal)
        coordinator.setBotDifficultyForTesting(.easy)
        coordinator.updateBotDifficultyForTesting(outcome: outcome(winner: top), participants: participants)
        #expect(coordinator.currentBotDifficulty == .easy)
        coordinator.updateBotDifficultyForTesting(outcome: outcome(winner: nil), participants: participants)
        #expect(coordinator.currentBotDifficulty == .easy)
        coordinator.updateBotDifficultyForTesting(
            outcome: outcome(winner: bottom),
            participants: [participants[0]]
        )
        #expect(coordinator.currentBotDifficulty == .easy)
    }

    @Test func activeDepartureKeepsSurvivorEdgesAndNewMatchStartsNeutral() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            await coordinator.start()
            let port = try #require(coordinator.host.port)
            let clients = [
                PartyClient(displayName: "Bottom"),
                PartyClient(displayName: "Top"),
                PartyClient(displayName: "Left"),
            ]
            for client in clients {
                await client.connect(host: "127.0.0.1", port: port)
            }
            try await waitUntil { coordinator.turnOrder.players.count == 3 }

            clients[0].setAxes(axisX: 0.75)
            try await waitUntil { coordinator.host.inputs.snapshot()[PlayerID(0)]?.axisX == 0.75 }
            coordinator.perform(.select)
            coordinator.perform(.select)

            #expect(coordinator.currentScene != nil)
            #expect(coordinator.host.inputs.snapshot()[PlayerID(0)]?.axisX == 0)
            try await waitUntil {
                self.paddleLayoutID(of: PlayerID(1), coordinator: coordinator) == "controller.layout.paddle.top"
                    && self.paddleLayoutID(of: PlayerID(2), coordinator: coordinator) == "controller.layout.paddle.left"
            }
            await clients[0].disconnect()
            try await waitUntil { coordinator.turnOrder.players.count == 2 }

            #expect(paddleLayoutID(of: PlayerID(1), coordinator: coordinator) == "controller.layout.paddle.top")
            #expect(paddleLayoutID(of: PlayerID(2), coordinator: coordinator) == "controller.layout.paddle.left")
            for client in clients.dropFirst() { await client.disconnect() }
            await coordinator.stop()
        }
    }

    @Test func captainAuthorizationCooldownsAndStrictMajorityReadiness() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            await coordinator.start()
            let port = try #require(coordinator.host.port)
            let clients = (1...4).map { PartyClient(displayName: "Human \($0)") }
            for client in clients { await client.connect(host: "127.0.0.1", port: port) }
            try await waitUntil { coordinator.connectedHumanCount == 4 && coordinator.captainID != nil }
            let ids = try clients.map { try #require($0.player?.id) }
            #expect(coordinator.captainID == ids[0])
            #expect(coordinator.requiredReadyCount == 3)

            let now = ContinuousClock().now
            coordinator.perform(.select, source: .controller(ids[1]), now: now)
            #expect(coordinator.phase == .lobby)
            coordinator.perform(.select, source: .controller(ids[0]), now: now)
            #expect(coordinator.phase == .gameMenu)

            coordinator.perform(.down, source: .controller(ids[0]), now: now)
            #expect(coordinator.menuSelection == 1)
            coordinator.perform(.up, source: .controller(ids[0]), now: now.advanced(by: .milliseconds(149)))
            #expect(coordinator.menuSelection == 1)
            coordinator.perform(.up, source: .controller(ids[0]), now: now.advanced(by: .milliseconds(150)))
            #expect(coordinator.menuSelection == 0)

            coordinator.perform(.back, source: .controller(ids[1]), now: now.advanced(by: .seconds(1)))
            #expect(coordinator.phase == .gameMenu)
            coordinator.perform(.select, source: .controller(ids[1]), now: now.advanced(by: .seconds(1)))
            #expect(coordinator.readyCount == 2)
            #expect(coordinator.phase == .gameMenu)
            coordinator.perform(.select, source: .controller(ids[1]), now: now.advanced(by: .seconds(1.749)))
            #expect(coordinator.readyCount == 2)
            coordinator.perform(.select, source: .controller(ids[1]), now: now.advanced(by: .seconds(1.750)))
            #expect(coordinator.readyCount == 1)

            coordinator.perform(.down, source: .controller(ids[0]), now: now.advanced(by: .seconds(2)))
            #expect(coordinator.readyPlayerIDs.isEmpty)
            coordinator.perform(.up, source: .controller(ids[0]), now: now.advanced(by: .seconds(2.2)))
            #expect(coordinator.menuSelection == 0)
            coordinator.perform(.select, source: .controller(ids[1]), now: now.advanced(by: .seconds(3)))
            #expect(coordinator.readyCount == 2)

            let newcomer = PartyClient(displayName: "Human 5")
            await newcomer.connect(host: "127.0.0.1", port: port)
            try await waitUntil { coordinator.connectedHumanCount == 5 }
            #expect(coordinator.readyPlayerIDs.isEmpty)
            #expect(coordinator.requiredReadyCount == 3)
            #expect(coordinator.phase == .gameMenu)

            coordinator.perform(.select, source: .controller(ids[1]), now: now.advanced(by: .seconds(4)))
            coordinator.perform(.select, source: .controller(ids[2]), now: now.advanced(by: .seconds(4)))
            #expect(coordinator.readyCount == coordinator.requiredReadyCount)
            #expect(coordinator.phase == .gameMenu)
            coordinator.perform(.select, source: .controller(ids[0]), now: now.advanced(by: .seconds(5)))
            #expect(coordinator.phase == .playing)
            #expect(coordinator.readyPlayerIDs.isEmpty)

            await newcomer.stop()
            for client in clients { await client.stop() }
            await coordinator.stop()
        }
    }

    @Test func guestReadyDoesNotStartAGameWhileTheCaptainIsChoosing() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain")
            let guest = PartyClient(displayName: "Guest")
            try await withHostCleanup(coordinator, clients: [captain, guest]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                await guest.connect(host: "127.0.0.1", port: port)
                let guestID = try #require(guest.player?.id)
                try await waitUntil { coordinator.captainID == captainID && coordinator.connectedHumanCount == 2 }

                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                let outcome = gameOutcome(for: coordinator.host.players, winner: captainID)
                await coordinator.finishCurrentMatchForTesting(outcome)
                try #require(coordinator.phase == .gameOver(outcome))

                coordinator.perform(.back, source: .controller(captainID))
                try #require(coordinator.phase == .gameMenu)
                let ready = try PartyBoxWireCodec.encode(coordinator.controlStatusForTesting(guestID).selectCommand)
                try #require(await guest.sendApplication(ready))
                try await waitUntil { coordinator.readyPlayerIDs == [guestID] }
                #expect(coordinator.readyCount == coordinator.requiredReadyCount)
                #expect(coordinator.phase == .gameMenu)

                let cancel = try PartyBoxWireCodec.encode(coordinator.controlStatusForTesting(guestID).selectCommand)
                try #require(await guest.sendApplication(cancel))
                try await waitUntil { coordinator.readyPlayerIDs.isEmpty }
                try #require(await guest.sendApplication(ready))
                try await waitUntil { coordinator.readyPlayerIDs == [guestID] }

                coordinator.perform(.down)
                #expect(coordinator.readyPlayerIDs.isEmpty)
                coordinator.perform(.select)
                #expect(coordinator.phase == .playing)
                #expect(coordinator.menuSelection == 1)
            }
        }
    }

    @Test func staleGuestReadinessCannotStartAfterPromotion() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain")
            let guest = PartyClient(displayName: "Guest")
            try await withHostCleanup(coordinator, clients: [captain, guest]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                await guest.connect(host: "127.0.0.1", port: port)
                let guestID = try #require(guest.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 2 }
                coordinator.perform(.select)
                let stale = coordinator.controlStatusForTesting(guestID).selectCommand
                guard case .vote(true, _) = stale else {
                    Issue.record("Expected contextual READY")
                    return
                }
                await captain.interruptForTesting()
                try await waitUntil { coordinator.captainID == guestID }
                // Ordered TCP delivery makes the direction a barrier for both stale commands.
                for command in [stale, .setReady(false), .menu(.down)] {
                    let payload = try PartyBoxWireCodec.encode(command)
                    try #require(await guest.sendApplication(payload))
                }
                try await waitUntil { coordinator.menuSelection == 1 }
                #expect(coordinator.phase == .gameMenu)
                #expect(coordinator.readyPlayerIDs.isEmpty)
                let select = try PartyBoxWireCodec.encode(ControllerCommand.menu(.select))
                try #require(await guest.sendApplication(select))
                try await waitUntil { coordinator.phase == .playing }
            }
        }
    }

    @Test func loneCaptainRegainsControlAfterReconnect() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let client = PartyClient(displayName: "Captain")

            try await withHostCleanup(coordinator, clients: [client]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await client.connect(host: "127.0.0.1", port: port)
                let playerID = try #require(client.player?.id)
                try await waitUntil { coordinator.captainID == playerID }

                await client.interruptForTesting()
                try await waitUntil {
                    coordinator.captainID == nil && coordinator.host.players.contains {
                        $0.id == playerID && !$0.isConnected
                    }
                }

                client.reconnectAfterForeground()
                try await waitUntil(timeout: .seconds(5)) {
                    guard case .connected = client.state else { return false }
                    return coordinator.statusMessage == "\(client.displayName) reconnected"
                }
                #expect(client.player?.id == playerID)
                #expect(coordinator.captainID == playerID)

                let command = try PartyBoxWireCodec.encode(ControllerCommand.menu(.select))
                #expect(await client.sendApplication(command))
                try await waitUntil { coordinator.phase == .gameMenu }
            }
        }
    }

    @Test func firstVisibleHumanCanSelectImmediately() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain")
            try await withHostCleanup(coordinator, clients: [captain]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let seat = try #require(captain.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 1 }
                #expect(coordinator.players.map(\.id) == [seat])
                #expect(coordinator.captainID == seat)
                coordinator.perform(.select, source: .controller(seat))
                #expect(coordinator.phase == .gameMenu)
            }
        }
    }

    @Test func captainTransfersOnInterruptionAndPromotionSurvivesReconnect() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let first = PartyClient(displayName: "First")
            let second = PartyClient(displayName: "Second")
            let third = PartyClient(displayName: "Third")
            let fourth = PartyClient(displayName: "Fourth")
            try await withHostCleanup(coordinator, clients: [first, second, third, fourth]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await first.connect(host: "127.0.0.1", port: port)
                await second.connect(host: "127.0.0.1", port: port)
                await third.connect(host: "127.0.0.1", port: port)
                await fourth.connect(host: "127.0.0.1", port: port)
                try await waitUntil { coordinator.connectedHumanCount == 4 }
                let firstID = try #require(first.player?.id)
                let secondID = try #require(second.player?.id)
                #expect(coordinator.captainID == firstID)

                coordinator.perform(.select)
                coordinator.perform(.select, source: .controller(secondID), now: ContinuousClock().now)
                #expect(coordinator.readyPlayerIDs == [secondID])

                await first.interruptForTesting()
                try await waitUntil { coordinator.captainID == secondID }
                #expect(coordinator.readyPlayerIDs.isEmpty)
                first.reconnectAfterForeground()
                try await waitUntil(timeout: .seconds(5)) {
                    guard case .connected = first.state else { return false }
                    return coordinator.statusMessage == "\(first.displayName) reconnected"
                }
                #expect(coordinator.captainID == secondID)

                // Exercise the new input path before tearing down the returning connection.
                first.setAxes(axisX: 0.625)
                try await waitUntil { coordinator.host.inputs.snapshot()[firstID]?.axisX == 0.625 }
                #expect(coordinator.captainID == secondID)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func localFillPlaysRotatesAndReplacesABotBetweenCupEvents() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(
                configuration: .init(arguments: [
                    "PartyBox", "--ui-testing", "--disable-effects", "--seed", "42", "--local-bots",
                ])
            )
            let host = coordinator.host
            let captain = PartyClient(displayName: "Captain")
            let newcomer = PartyClient(displayName: "Arrival")
            try await withHostCleanup(coordinator, clients: [newcomer, captain]) {
                await coordinator.start()
                let port = try #require(host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil { coordinator.captainID == captainID }
                let fill = try PartyBoxWireCodec.encode(ControllerCommand.lobby(.setBotFillTarget(7)))
                try #require(await captain.sendApplication(fill))
                try await waitUntil { coordinator.activeBotCount == 7 }
                #expect(coordinator.botClientsForTesting.isEmpty)
                #expect(coordinator.requiredReadyCount == 1)
                let bots = host.players.filter { $0.kind == .bot }
                #expect(bots.allSatisfy { host.applicationConnectionID(for: $0.id) == nil })

                coordinator.perform(.select)
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                #expect(coordinator.botParticipantCountForTesting == 7)
                let scene = try #require(coordinator.currentScene)
                let seat = try #require(bots.first?.id)
                let first = try #require(host.controllerID(for: seat))
                try await waitUntil { coordinator.decisionsForTesting(first) > 0 }
                scene.update(0)
                scene.update(1.0 / 60.0)
                #expect(host.inputs.sampleCountForTesting(seat) == 2)
                #expect(host.inputs.snapshot()[seat] == nil)
                #expect(coordinator.botInputFramesSentForTesting == 0)
                await coordinator.finishCurrentMatchForTesting(gameOutcome(for: host.players, winner: seat))
                #expect(coordinator.turnOrder.players.first == seat)
                #expect(coordinator.currentBotDifficulty == .easy)

                coordinator.perform(.back)
                try selectThreeCupEvents(coordinator)
                for _ in 0..<coordinator.menuItems.count { coordinator.perform(.down) }
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                await coordinator.finishCurrentMatchForTesting(gameOutcome(for: host.players, winner: captainID))
                let displaced = try #require(host.controllerID(for: PlayerID(7)))
                await newcomer.connect(host: "127.0.0.1", port: port)
                let arriving = try #require(newcomer.player?.id)
                try await waitUntil { coordinator.connectedHumanCount == 2 && coordinator.activeBotCount == 6 }
                #expect(host.admissionID(for: displaced) == nil)
                #expect(coordinator.captainID == captainID)
                #expect(coordinator.requiredReadyCount == 2)
                #expect(coordinator.botClientsForTesting.isEmpty)
                let now = ContinuousClock().now
                for event in 1..<3 {
                    coordinator.perform(.select, source: .controller(arriving), now: now.advanced(by: .seconds(event)))
                    try #require(coordinator.phase == .playing)
                    #expect(coordinator.botParticipantCountForTesting == 6)
                    await coordinator.finishCurrentMatchForTesting(gameOutcome(for: host.players, winner: captainID))
                }
                guard case .cupComplete(let cup) = coordinator.phase else {
                    Issue.record("Expected three committed events")
                    return
                }
                #expect(cup.champions.first?.controllerID == captain.controllerID)
                coordinator.perform(.back)
                coordinator.perform(.back)
                let trim = try PartyBoxWireCodec.encode(ControllerCommand.lobby(.setBotFillTarget(0)))
                try #require(await captain.sendApplication(trim))
                try await waitUntil { coordinator.activeBotCount == 0 }
                #expect(coordinator.decisionsForTesting(first) == 0)
            }
            #expect(host.players.isEmpty)
            #expect(host.inputs.snapshot().isEmpty)
        }
    }

    @Test func releaseBotsFillSafelyAndSendRealInputFrames() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                botProvider: .loopback
            )
            let captain = PartyClient(displayName: "Captain")
            let newcomer = PartyClient(displayName: "New Human")
            try await withHostCleanup(coordinator, clients: [newcomer, captain]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil { coordinator.captainID == captainID }

                let botCommand = try PartyBoxWireCodec.encode(
                    ControllerCommand.lobby(.setBotFillTarget(6))
                )
                #expect(await captain.sendApplication(botCommand))
                try await waitUntil(timeout: .seconds(5)) {
                    coordinator.activeBotCount == 6 && coordinator.readyBotClientCountForTesting == 6
                }
                #expect(Set(coordinator.host.players.map(\.mark)).count == coordinator.host.players.count)
                #expect(coordinator.connectedHumanCount == 1)
                #expect(coordinator.requiredReadyCount == 1)
                let botIDs = Set(coordinator.botClientsForTesting.map(\.controllerID))

                coordinator.perform(.select)
                coordinator.perform(.select)
                #expect(coordinator.phase == .playing)
                #expect(coordinator.botParticipantCountForTesting == 6)
                #expect(coordinator.readyBotClientCountForTesting == 6)
                let baseline = botInputSamples(coordinator, botIDs: botIDs)
                try await waitUntil(
                    timeout: .seconds(5),
                    diagnostics: { botInputDiagnostics(coordinator, botIDs: botIDs, baseline: baseline) }
                ) {
                    botInputAdvanced(botInputSamples(coordinator, botIDs: botIDs), since: baseline)
                }

                await newcomer.connect(host: "127.0.0.1", port: port)
                try await waitUntil { coordinator.connectedHumanCount == 2 }
                #expect(coordinator.activeBotCount == 6)

                let humanID = try #require(captain.player?.id)
                await coordinator.finishCurrentMatchForTesting(.init(
                    title: "DONE", subtitle: "", winner: humanID,
                    playerOutcomes: [.init(playerID: humanID, outcome: .won)], metrics: []
                ))
                try await waitUntil(timeout: .seconds(5)) { coordinator.activeBotCount == 6 }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func loopbackStageProgressAcrossMatches(reuseHost: Bool) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            for hostIndex in 0..<(reuseHost ? 1 : 2) {
                let coordinator = HostCoordinator(configuration: .init(arguments: [
                    "PartyBox", "--ui-testing", "--disable-effects", "--seed", "42", "--bot-count", "6",
                ]))
                let host = coordinator.host
                let captain = PartyClient(displayName: "Captain")
                try await withHostCleanup(coordinator, clients: [captain]) {
                    await coordinator.start()
                    let port = try #require(host.port)
                    await captain.connect(host: "127.0.0.1", port: port)
                    try await waitUntil(timeout: .seconds(5)) {
                        coordinator.connectedHumanCount == 1 && coordinator.activeBotCount == 6
                            && coordinator.readyBotClientCountForTesting == 6
                    }
                    let captainID = try #require(captain.player?.id)
                    coordinator.perform(.select)
                    for matchIndex in 0..<(reuseHost ? 2 : 1) {
                        coordinator.perform(.select)
                        try #require(coordinator.phase == .playing)
                        let scene = try #require(coordinator.currentScene)
                        var before: [PlayerID: BotTrace] = [:]
                        for bot in coordinator.botClientsForTesting {
                            let trace = try await traceBot(bot, coordinator)
                            before[trace.seat] = trace
                        }
                        let clock = ContinuousClock()
                        let start = clock.now
                        repeat {
                            let elapsed = start.duration(to: clock.now).components
                            scene.update(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
                            try await clock.sleep(for: .milliseconds(16))
                        } while start.duration(to: clock.now) < .seconds(1)
                        for bot in coordinator.botClientsForTesting {
                            let trace = try await traceBot(bot, coordinator)
                            let previous = try #require(before[trace.seat])
                            let advanced = trace.advanced(from: previous)
                            let line = "reuse=\(reuseHost) host=\(hostIndex) match=\(matchIndex) \(advanced)"
                            print(line)
                            #expect(advanced.firstStall == nil, "\(line)")
                        }
                        await coordinator.finishCurrentMatchForTesting(
                            gameOutcome(for: host.players, winner: captainID)
                        )
                    }
                }
                #expect(host.port == nil)
                #expect(!coordinator.hasHostEventConsumerForTesting)
                print("reuse=\(reuseHost) host=\(hostIndex) stopped=\(host.port == nil)")
            }
        }
    }

    private nonisolated struct BotTrace: CustomStringConvertible {
        let seat: PlayerID
        let connection: UUID
        let benched: Bool
        let stages: [UInt64]
        let errors: UInt64
        static let labels = ["decision", "loop", "attempt", "completed", "accepted", "sample"]
        var firstStall: String? {
            if benched { return nil }
            return zip(Self.labels, stages).first { $0.1 == 0 }?.0
        }

        var description: String {
            let counts = zip(Self.labels, stages).map { "\($0.0)=\($0.1)" }.joined(separator: " ")
            return "seat=\(seat.rawValue) connection=\(connection) bench=\(benched) \(counts) errors=\(errors) stall=\(firstStall ?? "none")"
        }

        func advanced(from previous: Self) -> Self {
            guard previous.connection == connection else { return self }
            return Self(seat: seat, connection: connection, benched: benched,
                        stages: zip(stages, previous.stages).map { $0 >= $1 ? $0 - $1 : 0 },
                        errors: errors >= previous.errors ? errors - previous.errors : 0)
        }
    }

    private func traceBot(_ bot: PartyClient, _ coordinator: HostCoordinator) async throws -> BotTrace {
        let host = coordinator.host
        let seat = try #require(bot.player?.id)
        let connection = try #require(host.applicationConnectionID(for: seat))
        let sent = await bot.inputSendProgressForTesting()
        let progress = try #require(sent)
        try #require(host.applicationConnectionID(for: seat) == connection)
        try #require(host.controllerID(for: seat) == bot.controllerID)
        let accepted = host.inputs.activitySnapshot().first { $0.playerID == seat }?.acceptedFrameCount ?? 0
        let benched = paddleLayoutID(of: seat, coordinator: coordinator) == "controller.layout.pong.bench"
        return BotTrace(
            seat: seat, connection: connection, benched: benched,
            stages: [
                coordinator.decisionsForTesting(bot.controllerID), progress.iterations,
                progress.attempts, progress.completed, accepted, host.inputs.sampleCountForTesting(seat),
            ], errors: progress.errors
        )
    }

    @Test func botInputProgressUsesTheWelcomedConnection() {
        let firstBot = ControllerID()
        let secondBot = ControllerID()
        let firstConnection = UUID()
        let secondConnection = UUID()
        let resumedConnection = UUID()
        let baseline: [ControllerID: BotInputSample] = [
            firstBot: .init(connectionID: firstConnection, count: 50),
            secondBot: .init(connectionID: secondConnection, count: 30),
        ]

        #expect(!botInputAdvanced(baseline, since: baseline))
        #expect(botInputAdvanced([
            firstBot: .init(connectionID: firstConnection, count: 51),
        ], since: baseline))
        #expect(!botInputAdvanced([
            secondBot: .init(connectionID: resumedConnection, count: 0),
        ], since: baseline))
        #expect(botInputAdvanced([
            secondBot: .init(connectionID: resumedConnection, count: 1),
        ], since: baseline))
    }

    @Test func reconnectingBotKeepsItsSlotUntilItCanResume() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let director = HostBotDirector()
            let host = PartyHost()
            let bot = PartyClient(displayName: "Bot 1")
            bot.configureFixture(state: .reconnecting("Transport interrupted"), player: nil)
            director.bots[bot.controllerID] = bot
            host.registerLocalBot(controllerID: bot.controllerID)

            let result = await director.reconcile(
                host: host, port: 9, desired: 1,
                isCurrentLifecycle: { true }, canChangeRoster: { true }, isMatchParticipant: { _ in false }
            )
            if case .completed = result {} else { Issue.record("Reconciliation should complete") }
            #expect(director.bots[bot.controllerID] === bot)
            await bot.stop()
        }
    }

    @Test func reducingBotTargetRetiresUnavailableBotFirst() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let director = HostBotDirector()
            let host = PartyHost()
            let connected = PartyClient(displayName: "Bot 1")
            let unavailable = PartyClient(displayName: "Bot 2")
            connected.configureFixture(state: .connected("Host"), player: .init(
                id: PlayerID(0), displayName: "Bot 1", colorHex: "#32E6FF", kind: .bot
            ))
            unavailable.configureFixture(state: .reconnecting("Transport interrupted"), player: nil)
            for bot in [connected, unavailable] {
                director.bots[bot.controllerID] = bot
                host.registerLocalBot(controllerID: bot.controllerID)
            }

            let result = await director.reconcile(
                host: host, port: 9, desired: 1,
                isCurrentLifecycle: { true }, canChangeRoster: { true }, isMatchParticipant: { _ in false }
            )
            if case .completed = result {} else { Issue.record("Reconciliation should complete") }
            #expect(director.bots.count == 1)
            #expect(director.bots[connected.controllerID] === connected)
            #expect(director.bots[unavailable.controllerID] == nil)
            await connected.stop()
        }
    }

    @Test func terminalBotIsReapedBeforeTargetIsTrimmed() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let director = HostBotDirector()
            let host = PartyHost()
            let terminal = PartyClient(displayName: "Bot 1")
            let connected = PartyClient(displayName: "Bot 2")
            terminal.configureFixture(state: .disconnected("Join failed"), player: nil)
            connected.configureFixture(state: .connected("Host"), player: .init(
                id: PlayerID(0), displayName: "Bot 2", colorHex: "#32E6FF", kind: .bot
            ))
            for bot in [terminal, connected] {
                director.bots[bot.controllerID] = bot
                host.registerLocalBot(controllerID: bot.controllerID)
            }

            let result = await director.reconcile(
                host: host, port: 9, desired: 1,
                isCurrentLifecycle: { true }, canChangeRoster: { true }, isMatchParticipant: { _ in false }
            )
            if case .completed = result {} else { Issue.record("Reconciliation should complete") }
            #expect(director.bots.count == 1)
            #expect(director.bots[connected.controllerID] === connected)
            await connected.stop()
        }
    }

    @Test func botFinishingConnectionDuringMatchRemainsAnActiveParticipant() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = isolatedHostCoordinator()
            let captain = PartyClient(displayName: "Captain")
            let gate = CleanupGate()
            try await withHostCleanup(coordinator, clients: [captain], gates: [gate]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                try await waitUntil { coordinator.connectedHumanCount == 1 }
                let historyCount = coordinator.historyRecords.count
                let initialDifficulty = coordinator.currentBotDifficulty
                coordinator.setBotConnectCheckpointForTesting { await gate.wait() }

                let command = try PartyBoxWireCodec.encode(ControllerCommand.lobby(.setBotFillTarget(1)))
                #expect(await captain.sendApplication(command))
                try await waitUntil { gate.isWaiting && coordinator.activeBotCount == 1 }
                coordinator.perform(.select)
                coordinator.perform(.select)
                #expect(coordinator.phase == .playing)
                #expect(coordinator.botParticipantCountForTesting == 1)
                #expect(coordinator.currentScene != nil)

                gate.release()
                try await waitUntil(timeout: .seconds(5)) {
                    coordinator.botReconciliationIDForTesting == nil
                        && coordinator.botInputFramesAppliedForTesting > 0
                }
                #expect(coordinator.activeBotCount == 1)
                #expect(coordinator.readyBotClientCountForTesting == 1)
                #expect(coordinator.phase == .playing)
                #expect(coordinator.historyRecords.count == historyCount)
                #expect(coordinator.currentBotDifficulty == initialDifficulty)
                #expect(coordinator.statusMessage != "A bot could not join")
            }
        }
    }

    @Test func staleBotDrainCannotClearANewerReconciliation() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(configuration: .init(arguments: [
                "PartyBox", "--ui-testing", "--disable-effects", "--bot-count", "1",
            ]))
            let oldGate = CleanupGate()
            let newGate = CleanupGate()
            try await withHostCleanup(coordinator, gates: [oldGate, newGate]) {
                coordinator.setBotConnectCheckpointForTesting { await oldGate.wait() }
                await coordinator.start()
                try await waitUntil { oldGate.isWaiting }
                let oldID = try #require(coordinator.botReconciliationIDForTesting)

                await coordinator.stop()
                coordinator.setBotConnectCheckpointForTesting { await newGate.wait() }
                var oldDrainFinished = false
                coordinator.setBotDrainFinishedForTesting { oldDrainFinished = $0 == oldID || oldDrainFinished }
                await coordinator.start()
                try await waitUntil { newGate.isWaiting }
                let newID = try #require(coordinator.botReconciliationIDForTesting)
                #expect(newID != oldID)

                oldGate.release()
                try await waitUntil { oldDrainFinished }
                #expect(coordinator.botReconciliationIDForTesting == newID)
                newGate.release()
                try await waitUntil(timeout: .seconds(5)) {
                    coordinator.botReconciliationIDForTesting == nil && coordinator.activeBotCount == 1
                }
            }
        }
    }

    @Test func staleFailedJoinCannotPublishAfterRestart() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(configuration: .init(arguments: [
                "PartyBox", "--ui-testing", "--disable-effects", "--bot-count", "1",
            ]))
            let gate = CleanupGate()
            try await withHostCleanup(coordinator, gates: [gate]) {
                coordinator.setBotConnectCheckpointForTesting {
                    coordinator.botClientsForTesting.first?.configureFixture(
                        state: .disconnected("Simulated failed join"), player: nil
                    )
                }
                coordinator.setBotFailedJoinStopCheckpointForTesting { await gate.wait() }
                await coordinator.start()
                try await waitUntil(timeout: .seconds(5)) { gate.isWaiting }
                let oldID = try #require(coordinator.botReconciliationIDForTesting)

                await coordinator.stop()
                var oldDrainFinished = false
                coordinator.setBotDrainFinishedForTesting { oldDrainFinished = $0 == oldID || oldDrainFinished }
                await coordinator.start()
                try await waitUntil(timeout: .seconds(5)) {
                    coordinator.activeBotCount == 1 && !coordinator.controllerDeliveryInProgressForTesting
                }
                let broadcastCount = coordinator.layoutBroadcastRequestCountForTesting
                gate.release()
                try await waitUntil { oldDrainFinished }
                #expect(coordinator.statusMessage != "A bot could not join")
                #expect(coordinator.layoutBroadcastRequestCountForTesting == broadcastCount)
            }
        }
    }

    @Test func cupEventExcludesBotWithoutClientPlayerButKeepsItsStandings() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = HostCoordinator(configuration: .init(arguments: [
                "PartyBox", "--ui-testing", "--disable-effects", "--bot-count", "1",
            ]))
            let captain = PartyClient(displayName: "Captain")
            try await withHostCleanup(coordinator, clients: [captain]) {
                await coordinator.start()
                let port = try #require(coordinator.host.port)
                await captain.connect(host: "127.0.0.1", port: port)
                let captainID = try #require(captain.player?.id)
                try await waitUntil(timeout: .seconds(5)) {
                    coordinator.captainID == captainID
                        && coordinator.connectedHumanCount == 1
                        && coordinator.activeBotCount == 1
                        && coordinator.readyBotClientCountForTesting == 1
                }
                try selectThreeCupEvents(coordinator)
                let startIndex = coordinator.cupSetupItems.count - 1
                try #require(coordinator.cupSetupSelection <= startIndex)
                for _ in coordinator.cupSetupSelection..<startIndex { coordinator.perform(.down) }
                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                try #require(coordinator.botParticipantCountForTesting == 1)

                await coordinator.finishCurrentMatchForTesting(.init(
                    title: "DONE", subtitle: "", winner: captainID,
                    playerOutcomes: [.init(playerID: captainID, outcome: .won)], metrics: []
                ))
                guard case .cupStandings = coordinator.phase else {
                    Issue.record("Expected cup standings after the first event")
                    return
                }
                let bot = try #require(coordinator.botClientsForTesting.first)
                let botID = bot.controllerID
                let firstEventStanding = try #require(coordinator.cupLeaderboard.first { $0.controllerID == botID })
                bot.configureFixture(state: .reconnecting("Transport interrupted"), player: nil)
                try #require(coordinator.host.players.contains {
                    $0.kind == .bot && $0.isConnected && coordinator.host.controllerID(for: $0.id) == botID
                })

                coordinator.perform(.select)
                try #require(coordinator.phase == .playing)
                #expect(coordinator.cupEventIndex == 1)
                #expect(coordinator.botParticipantCountForTesting == 0)
                let nextEventStanding = try #require(coordinator.cupLeaderboard.first { $0.controllerID == botID })
                #expect(nextEventStanding.points == firstEventStanding.points)
                #expect(nextEventStanding.eventWins == firstEventStanding.eventWins)
            }
        }
    }

    @Test func recycledPlayerIDDoesNotAcquireThePreviousControllersMatchIdentity() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost(reconnectGrace: .zero)
            let coordinator = HostCoordinator(
                configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]),
                host: host
            )
            let originalControllerID = ControllerID()
            let original = PartyClient(controllerID: originalControllerID, displayName: "Original")
            let replacementControllerID = ControllerID()
            let replacement = PartyClient(controllerID: replacementControllerID, displayName: "Replacement")

            await coordinator.start()
            let port = try #require(host.port)
            await original.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.count == 1 }
            let player = try #require(host.players.first)
            let participant = GameParticipant(player: player, controllerID: originalControllerID)
            #expect(coordinator.isLiveParticipantForTesting(participant))

            await original.disconnect()
            try await waitUntil { host.players.isEmpty }
            await replacement.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.count == 1 }

            #expect(host.players.first?.id == player.id)
            #expect(host.controllerID(for: player.id) == replacementControllerID)
            #expect(!coordinator.isLiveParticipantForTesting(participant))

            await replacement.disconnect()
            await coordinator.stop()
        }
    }

    @MainActor
    private func withHostCleanup(
        _ coordinator: HostCoordinator,
        clients: [PartyClient] = [],
        gates: [CleanupGate] = [],
        operation: @MainActor () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            gates.forEach { $0.release() }
            for client in clients { await client.stop() }
            await coordinator.stop()
            throw error
        }
        gates.forEach { $0.release() }
        for client in clients { await client.stop() }
        await coordinator.stop()
    }

    private func isolatedHostCoordinator() -> HostCoordinator {
        HostCoordinator(configuration: .init(arguments: ["PartyBox", "--ui-testing", "--disable-effects"]))
    }

    private func gameOutcome(for players: [PlayerInfo], winner: PlayerID) -> GameOutcome {
        GameOutcome(
            title: "MATCH OVER", subtitle: "Done", winner: winner,
            playerOutcomes: players.map { .init(playerID: $0.id, outcome: $0.id == winner ? .won : .lost) },
            metrics: [],
            standings: players.enumerated().map {
                .init(playerID: $0.element.id, rank: $0.offset + 1, score: 100 - $0.offset)
            }
        )
    }

    private func playMatchAndReturnToLobby(_ coordinator: HostCoordinator, winner: PlayerID) async throws {
        coordinator.perform(.select)
        coordinator.perform(.select)
        try #require(coordinator.phase == .playing)
        await coordinator.finishCurrentMatchForTesting(.init(
            title: "MATCH OVER", subtitle: "Done", winner: winner,
            playerOutcomes: [.init(playerID: winner, outcome: .won)], metrics: []
        ))
        coordinator.perform(.back)
        coordinator.perform(.back)
        try #require(coordinator.phase == .lobby)
    }

    private func enterCupSetup(_ coordinator: HostCoordinator) {
        if coordinator.phase == .lobby { coordinator.perform(.select) }
        guard let cupIndex = coordinator.menuItems.firstIndex(of: "PARTY CUP") else {
            Issue.record("Party Cup menu entry is missing")
            return
        }
        let distance = cupIndex - coordinator.menuSelection
        for _ in 0..<abs(distance) { coordinator.perform(distance > 0 ? .down : .up) }
        coordinator.perform(.select)
    }

    private func selectThreeCupEvents(_ coordinator: HostCoordinator) throws {
        enterCupSetup(coordinator)
        for index in 0..<3 {
            if index > 0 { coordinator.perform(.down) }
            coordinator.perform(.select)
        }
        try #require(coordinator.selectedCupGameIDs.count == 3)
        moveToCupStart(coordinator)
    }

    /// A guest vote can start the Cup only while the captain is on its start entry.
    private func moveToCupStart(_ coordinator: HostCoordinator) {
        for _ in coordinator.cupSetupSelection..<(coordinator.cupSetupItems.count - 1) { coordinator.perform(.down) }
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        sourceLocation: SourceLocation = #_sourceLocation,
        diagnostics: (@MainActor () -> String)? = nil,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), "\(diagnostics?() ?? "")", sourceLocation: sourceLocation)
    }

    private struct BotInputSample {
        let connectionID: UUID
        let count: UInt64
    }

    private func botInputSamples(
        _ coordinator: HostCoordinator,
        botIDs: Set<ControllerID>
    ) -> [ControllerID: BotInputSample] {
        let host = coordinator.host
        let counts = Dictionary(uniqueKeysWithValues: host.inputs.activitySnapshot().map {
            ($0.playerID, $0.acceptedFrameCount)
        })
        var samples: [ControllerID: BotInputSample] = [:]
        for bot in coordinator.botClientsForTesting where botIDs.contains(bot.controllerID) {
            guard let playerID = bot.player?.id,
                  host.controllerID(for: playerID) == bot.controllerID,
                  let connectionID = host.applicationConnectionID(for: playerID) else { continue }
            samples[bot.controllerID] = BotInputSample(connectionID: connectionID, count: counts[playerID, default: 0])
        }
        return samples
    }

    private func botInputAdvanced(
        _ samples: [ControllerID: BotInputSample],
        since baseline: [ControllerID: BotInputSample]
    ) -> Bool {
        samples.contains { controllerID, sample in
            if let before = baseline[controllerID], before.connectionID == sample.connectionID {
                return sample.count > before.count
            }
            // The host resets the count on reconnect even when it keeps the same player ID.
            return sample.count > 0
        }
    }

    /// What each bot sent and what the host accepted, for a failure message.
    private func botInputDiagnostics(
        _ coordinator: HostCoordinator,
        botIDs: Set<ControllerID>,
        baseline: [ControllerID: BotInputSample]
    ) -> String {
        let accepted = botInputSamples(coordinator, botIDs: botIDs)
        let bots = coordinator.botClientsForTesting.filter { botIDs.contains($0.controllerID) }.map { bot in
            let playerID = bot.player?.id
            let label = playerID.map { "P\($0.rawValue)" } ?? "no player"
            let before = baseline[bot.controllerID].map { String($0.count) } ?? "no session"
            let current = accepted[bot.controllerID].map { String($0.count) } ?? "no session"
            return "\(label) sent=\(bot.inputFramesSent)"
                + " udp=\(bot.udpInputFramesSent) tcp=\(bot.tcpInputFramesSent)"
                + " tcpFallback=\(bot.usesTCPFallback) accepted=\(before)->\(current)"
        }
        return "Bot input stalled. Sent in total: \(coordinator.botInputFramesSentForTesting). "
            + bots.joined(separator: "; ")
    }

    @MainActor
    private func paddleLayoutID(of playerID: PlayerID, coordinator: HostCoordinator) -> String? {
        coordinator.currentGameControllerScreenForTesting(playerID)?.accessibilityID
    }


}
