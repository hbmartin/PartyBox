import Foundation
import Dependencies
import Testing
@testable import PartyNet

@Suite("Host-owned player identity", .timeLimit(.minutes(1)))
@MainActor
struct IdentityAssignmentTests {
    private actor WelcomeFailure {
        private let failingWelcome: Int
        private var welcomeCount = 0

        init(failingWelcome: Int = 2) {
            self.failingWelcome = failingWelcome
        }

        func shouldFail() -> Bool {
            welcomeCount += 1
            return welcomeCount == failingWelcome
        }
    }

    @Test(arguments: [true, false], [true, false])
    func retiringDisplacedLocalBotPreservesMarkUniqueness(
        fullRoom: Bool, welcomeSucceeds: Bool
    ) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = NthCallGate(blockedCall: 1)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlSender: { connection, message in
                    if case .welcome = message {
                        await gate.pauseIfNeeded()
                        if !welcomeSucceeds { throw CancellationError() }
                    }
                    try await connection.send(message)
                })
            })
            let port = try await host.start(hostName: "Local mark retirement")
            let ids = (0..<(fullRoom ? 8 : 7)).map { _ in ControllerID() }
            let human = PartyClient(displayName: "Captain", preferredMark: .circle)
            let replacement = ControllerID()
            var joining: Task<Void, Never>?

            try await withAsyncCleanup {
                for (index, id) in ids.enumerated() {
                    let seat = host.admitLocalBot(controllerID: id, displayName: "Bot")
                    try #require(seat == PlayerID(UInt8(index)))
                }
                joining = Task { await human.connect(host: "127.0.0.1", port: port) }
                try await waitUntilAsync { await gate.isBlocking }

                try #require(host.removeLocalBot(controllerID: ids[0]))
                let refill = host.admitLocalBot(controllerID: replacement, displayName: "Refill")
                if fullRoom {
                    // The last mark belongs to a bot that must be restorable on rollback.
                    #expect(refill == nil)
                } else {
                    #expect(refill == PlayerID(0))
                    #expect(host.players.first?.mark == .ring)
                }
                #expect(host.admitLocalBot(controllerID: ControllerID(), displayName: "Extra") == nil)

                await gate.open()
                await joining?.value
                if welcomeSucceeds {
                    try await waitUntil { host.controllerID(for: PlayerID(7)) == human.controllerID }
                } else {
                    #expect(human.player == nil)
                }
                if fullRoom {
                    let owner = welcomeSucceeds ? human.controllerID : ids[7]
                    try await waitUntil { host.controllerID(for: PlayerID(7)) == owner }
                    let retry = host.admitLocalBot(controllerID: replacement, displayName: "Refill")
                    #expect(retry == PlayerID(0))
                } else if !welcomeSucceeds {
                    let fallback = ControllerID()
                    try await waitUntil {
                        host.admissionID(for: fallback) != nil
                            || host.admitLocalBot(controllerID: fallback, displayName: "Fallback") != nil
                    }
                    #expect(host.controllerID(for: PlayerID(7)) == fallback)
                }
                #expect(host.controllerID(for: PlayerID(0)) == replacement)
                let restored = fullRoom && !welcomeSucceeds
                #expect(host.players.first?.mark == (restored ? .circle : .ring))
                #expect(host.players.last?.mark == (restored ? .ring : .circle))
                #expect(Set(host.players.map(\.mark)).count == 8)
                #expect(Set(host.players.map(\.id)).count == 8)
            } cleanup: {
                await gate.open()
                await joining?.value
                await human.stop()
                await host.stop()
            }
        }
    }

    @Test func localSeatsShareCapacityAndRollbackWithoutTransport() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let failure = WelcomeFailure(failingWelcome: 1)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlSender: { connection, message in
                    if case .welcome = message, await failure.shouldFail() { throw CancellationError() }
                    try await connection.send(message)
                })
            })
            let ids = (0..<8).map { _ in ControllerID() }
            let rejected = PartyClient(displayName: "Aborted")
            let admitted = PartyClient(displayName: "Captain", preferredMark: .circle)
            let updates = host.updates()
            let port = try await host.start(hostName: "Mixed capacity")
            try await withAsyncCleanup {
                for (index, id) in ids.enumerated() {
                    let seat = host.admitLocalBot(controllerID: id, displayName: "  ", preferredMark: .circle)
                    #expect(seat == PlayerID(UInt8(index)))
                    #expect(host.applicationConnectionID(for: PlayerID(UInt8(index))) == nil)
                }
                let before = host.players
                #expect(before.allSatisfy { $0.kind == .bot && $0.isConnected })
                #expect(before.first?.displayName == "Player 1")
                #expect(Set(before.map(\.mark)).count == 8)
                #expect(host.admitLocalBot(controllerID: ControllerID(), displayName: "Extra") == nil)
                let original = try #require(host.admissionID(for: ids[7]))
                await rejected.connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.admissionID(for: ids[7]) == original }
                #expect(rejected.player == nil)
                #expect(host.players == before)

                await admitted.connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.controllerID(for: PlayerID(7)) == admitted.controllerID }
                #expect(host.players.last?.mark == .circle)
                #expect(Set(host.players.map(\.mark)).count == 8)
                #expect(Set(host.players.map(\.id)).count == 8)
                #expect(host.admissionID(for: ids[7]) == nil)
                #expect(!host.removeLocalBot(controllerID: admitted.controllerID))
                #expect(!host.removeLocalBot(controllerID: ids[7]))
                #expect(host.removeLocalBot(controllerID: ids[2]))
                #expect(host.admitLocalBot(controllerID: ids[2], displayName: "Again") == PlayerID(2))
                let commits = try await capacityCommits(updates, captain: admitted)
                await admitted.stop()
                await host.stop()
                #expect(host.players.isEmpty)
                #expect(ids.allSatisfy { host.admissionID(for: $0) == nil })
                #expect(host.admitLocalBot(controllerID: ids[0], displayName: "Late") == nil)
                try #require(commits.count == 11)
                #expect(commits[7].members.allSatisfy { $0.isLocal && $0.connectionID == nil })
                let swap = commits[8]
                #expect(swap.changes.compactMap(\.displaced).map(\.admissionID) == [original])
                #expect(swap.members.last?.isLocal == false)
                #expect(swap.members.last?.connectionID != nil)
                #expect(commits[10].members[2].admissionID != commits[7].members[2].admissionID)
            } cleanup: {
                await rejected.stop()
                await admitted.stop()
                await host.stop()
            }
        }
    }

    @Test func committedCommandsSurviveTwoSameRosterReplacements() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost()
            let updates = host.updates()
            let port = try await host.start(hostName: "Ordered changes")
            let owner = ControllerID()
            let clients = (0..<3).map { _ in PartyClient(controllerID: owner, displayName: "Same") }
            let seat = PlayerID(0)
            try await withAsyncCleanup {
                var connections: [UUID] = []
                for (index, client) in clients.enumerated() {
                    await client.connect(host: "127.0.0.1", port: port)
                    try await waitUntil {
                        guard let id = host.applicationConnectionID(for: seat) else { return false }
                        return !connections.contains(id)
                    }
                    connections.append(try #require(host.applicationConnectionID(for: seat)))
                    // Use an independent subscriber as a receipt barrier. Leave updates unread.
                    var barrier = host.events.makeAsyncIterator()
                    let bytes = Data([UInt8(index)])
                    try #require(await client.sendApplication(bytes))
                    guard case .application(seat, bytes) = await barrier.next() else {
                        Issue.record("Missing application receipt")
                        return
                    }
                }
                let admission = try #require(host.admissionID(for: owner))
                var stream = updates.makeAsyncIterator()
                for index in clients.indices {
                    guard case .membership(let commit) = await stream.next(),
                          case .command(let command) = await stream.next() else {
                        Issue.record("A welcome and its accepted command must be adjacent")
                        return
                    }
                    #expect(commit.revision == UInt64(index + 1))
                    #expect(commit.changes.count == 1)
                    #expect(commit.members.map(\.player) == host.players)
                    #expect(commit.members.first?.connectionID == connections[index])
                    #expect(command == HostCommand(
                        revision: commit.revision, playerID: seat, controllerID: owner,
                        admissionID: admission, connectionID: connections[index], payload: Data([UInt8(index)])
                    ))
                }
                #expect(host.updateMark(.star, for: seat) == .changed)
                await clients[2].interruptConnectionForTesting()
                try await waitUntil { host.players.first?.isConnected == false }
                await clients[2].connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.players.first?.isConnected == true }
                await clients[2].disconnect()
                try await waitUntil { host.players.isEmpty }
                await clients[2].connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.players.count == 1 }
                var changes: [MembershipCommit] = []
                for _ in 0..<5 {
                    guard case .membership(let value) = await stream.next() else {
                        Issue.record("Unexpected update")
                        return
                    }
                    changes.append(value)
                }
                #expect(changes.map(\.revision) == [4, 5, 6, 7, 8])
                #expect(changes[0].members.first?.player.mark == .star)
                #expect(changes[1].members.first?.connectionID == nil)
                #expect(changes[2].members.first?.admissionID == admission)
                #expect(changes[2].members.first?.connectionID != connections.last)
                #expect(changes[3].members.isEmpty)
                #expect(changes[4].members.first?.admissionID != admission)
                await host.stop()
                #expect(await stream.next() == nil)
            } cleanup: {
                for client in clients { await client.stop() }
                await host.stop()
            }
        }
    }

    @Test func hostAssignsPlayerColorsFromItsConfiguration() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let neutralHost = PartyHost()
            let neutralPort = try await neutralHost.start(hostName: "Neutral Colors")
            let neutralClient = PartyClient(displayName: "Ada")
            await neutralClient.connect(host: "127.0.0.1", port: neutralPort)
            try await waitUntil { neutralHost.players.count == 1 }
            #expect(neutralHost.players.map(\.colorHex) == [PartyHostConfiguration.neutralPlayerColorHex])
            await neutralClient.stop()
            await neutralHost.stop()

            let host = PartyHost()
            let port = try await host.start(
                hostName: "Configured Colors",
                configuration: PartyHostConfiguration(
                    playerColorHex: { $0.rawValue == 0 ? "#123456" : "#ABCDEF" }
                )
            )
            let first = PartyClient(displayName: "Ada")
            let second = PartyClient(displayName: "Grace")
            await first.connect(host: "127.0.0.1", port: port)
            await second.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.count == 2 }
            #expect(host.players.sorted { $0.id < $1.id }.map(\.colorHex) == ["#123456", "#ABCDEF"])
            #expect(first.player?.colorHex == "#123456")
            #expect(second.player?.colorHex == "#ABCDEF")
            await first.stop()
            await second.stop()
            await host.stop()
        }
    }

    @Test func marksAreUniqueHumansDisplaceBotsAndBotKindIsTrusted() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost(reconnectGrace: .milliseconds(100))
            let port = try await host.start(hostName: "Identity Test")
            let botID = ControllerID()
            host.registerLocalBot(controllerID: botID)
            let bot = PartyClient(controllerID: botID, displayName: "Bot 1", preferredMark: .circle)
            await bot.connect(host: "127.0.0.1", port: port)

            let humanID = ControllerID()
            let human = PartyClient(controllerID: humanID, displayName: "Ada", preferredMark: .circle)
            await human.connect(host: "127.0.0.1", port: port)

            let untrusted = PartyClient(displayName: "Remote Bot", preferredMark: .star)
            await untrusted.connect(host: "127.0.0.1", port: port)
            let contested = PartyClient(displayName: "Grace", preferredMark: .circle)
            await contested.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.count == 4 }

            let humanPlayer = try #require(host.players.first { host.controllerID(for: $0.id) == humanID })
            let botPlayer = try #require(host.players.first { host.controllerID(for: $0.id) == botID })
            let untrustedPlayer = try #require(host.players.first { $0.displayName == "Remote Bot" })
            let fallbackPlayer = try #require(host.players.first { $0.displayName == "Grace" })
            #expect(humanPlayer.mark == .circle)
            #expect(botPlayer.mark == .square)
            #expect(fallbackPlayer.mark == .diamond)
            #expect(Set(host.players.map(\.mark)).count == host.players.count)
            #expect(botPlayer.kind == .bot)
            #expect(humanPlayer.kind == .human)
            #expect(untrustedPlayer.kind == .human)
            #expect(host.updateMark(.circle, for: untrustedPlayer.id) == .rejected)
            #expect(!host.assignMark(.circle, to: untrustedPlayer.id))

            let replacement = PartyClient(
                controllerID: humanID,
                displayName: "Ada Reconnected",
                preferredMark: .ring
            )
            await replacement.connect(host: "127.0.0.1", port: port)
            try await waitUntil {
                host.players.first { host.controllerID(for: $0.id) == humanID }?.displayName == "Ada Reconnected"
            }
            #expect(host.players.first { host.controllerID(for: $0.id) == humanID }?.mark == .circle)
            #expect(host.updateMark(.circle, for: humanPlayer.id) == .unchanged)
            #expect(host.assignMark(.circle, to: humanPlayer.id))

            #expect(host.updateMark(.square, for: humanPlayer.id) == .changed)
            #expect(host.players.first { $0.id == humanPlayer.id }?.mark == .square)
            #expect(host.players.first { $0.id == botPlayer.id }?.mark == .circle)
            #expect(host.assignMark(.triangle, to: humanPlayer.id))
            #expect(host.players.first { $0.id == humanPlayer.id }?.mark == .triangle)

            await replacement.stop()
            await human.stop()
            await contested.stop()
            await untrusted.stop()
            await bot.stop()
            await host.stop()
        }
    }

    // A command on the same ordered stream marks the end of admission work.
    // Leave the host running so clients can complete their leave writes during cleanup.
    private func capacityCommits(
        _ updates: AsyncStream<HostUpdate>, captain: PartyClient
    ) async throws -> [MembershipCommit] {
        let marker = Data("capacity checked".utf8)
        let sender = captain.controllerID
        try #require(await captain.sendApplication(marker))
        return try await withTimeout(.seconds(3), operationName: "waiting for the capacity marker") {
            var commits: [MembershipCommit] = []
            for await update in updates {
                switch update {
                case .membership(let commit):
                    commits.append(commit)
                case .command(let command):
                    try #require(command.controllerID == sender && command.payload == marker)
                    return commits
                case .failure(let reason):
                    Issue.record("Host failed before capacity marker: \(reason)")
                    return commits
                }
            }
            Issue.record("Membership stream ended before the capacity marker")
            return commits
        }
    }

    @Test func arrivingHumanPreemptsABotWhenTheControllerCapacityIsFull() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost(reconnectGrace: .milliseconds(50))
            let updates = host.updates()
            let port = try await host.start(hostName: "Bot Capacity Test")
            let captain = PartyClient(displayName: "Captain")
            let newcomer = PartyClient(displayName: "New Human")
            let botIDs = (0..<(PartyNetConstants.maximumControllers - 1)).map { _ in ControllerID() }
            let bots = botIDs.enumerated().map { index, controllerID in
                PartyClient(controllerID: controllerID, displayName: "Bot \(index + 1)")
            }

            try await withAsyncCleanup {
                await captain.connect(host: "127.0.0.1", port: port)
                for (controllerID, bot) in zip(botIDs, bots) {
                    host.registerLocalBot(controllerID: controllerID)
                    await bot.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntil { host.players.count == PartyNetConstants.maximumControllers }
                #expect(host.players.count { $0.kind == .bot } == 7)

                await newcomer.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    host.players.count == PartyNetConstants.maximumControllers
                        && host.players.count { $0.kind == .human } == 2
                }

                #expect(host.players.count { $0.kind == .bot } == 6)
                #expect(newcomer.player?.kind == .human)
                let welcome = newcomer.player
                let commits = try await capacityCommits(updates, captain: captain)
                #expect(commits.count == 9)
                let replacement = try #require(commits.last)
                #expect(replacement.changes.count == 1)
                #expect(replacement.changes.first?.displaced?.controllerID == botIDs.last)
                #expect(replacement.changes.first?.current?.player == welcome)
                #expect(replacement.members.count == PartyNetConstants.maximumControllers)
            } cleanup: {
                await newcomer.stop()
                await captain.stop()
                for bot in bots { await bot.stop() }
                await host.stop()
            }
        }
    }

    @Test func failedHumanHandshakeRestoresTheBotReservedForCapacity() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let failure = WelcomeFailure(failingWelcome: PartyNetConstants.maximumControllers + 1)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(
                    inputs: inputs,
                    controlSender: { connection, message in
                        if case .welcome = message, await failure.shouldFail() {
                            throw CancellationError()
                        }
                        try await connection.send(message)
                    }
                )
            })
            let updates = host.updates()
            let port = try await host.start(hostName: "Bot Capacity Rollback Test")
            let captain = PartyClient(displayName: "Captain")
            let newcomer = PartyClient(displayName: "Rejected Human")
            let botIDs = (0..<(PartyNetConstants.maximumControllers - 1)).map { _ in ControllerID() }
            let bots = botIDs.enumerated().map { index, controllerID in
                PartyClient(controllerID: controllerID, displayName: "Bot \(index + 1)")
            }

            try await withAsyncCleanup {
                await captain.connect(host: "127.0.0.1", port: port)
                for (controllerID, bot) in zip(botIDs, bots) {
                    host.registerLocalBot(controllerID: controllerID)
                    await bot.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntil { host.players.count == PartyNetConstants.maximumControllers }

                await newcomer.connect(host: "127.0.0.1", port: port)

                #expect(host.players.count == PartyNetConstants.maximumControllers)
                #expect(host.players.count { $0.kind == .bot } == 7)
                #expect(host.players.count { $0.kind == .human } == 1)
                #expect(newcomer.player == nil)
                let restored = host.players
                let commits = try await capacityCommits(updates, captain: captain)
                #expect(commits.count == PartyNetConstants.maximumControllers)
                #expect(commits.last?.members.map(\.player) == restored)
            } cleanup: {
                await newcomer.stop()
                await captain.stop()
                for bot in bots { await bot.stop() }
                await host.stop()
            }
        }
    }

    @Test func overlappingHandshakesForOneHumanCommitTheReservedBotCapacity() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = NthCallGate(blockedCall: PartyNetConstants.maximumControllers + 1)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(
                    inputs: inputs,
                    controlSender: { connection, message in
                        if case .welcome = message { await gate.pauseIfNeeded() }
                        try await connection.send(message)
                    }
                )
            })
            let port = try await host.start(hostName: "Overlapping Admission Test")
            let captain = PartyClient(displayName: "Captain")
            let controllerID = ControllerID()
            let firstArrival = PartyClient(controllerID: controllerID, displayName: "First Arrival")
            let replacement = PartyClient(controllerID: controllerID, displayName: "Replacement")
            let botIDs = (0..<(PartyNetConstants.maximumControllers - 1)).map { _ in ControllerID() }
            let bots = botIDs.enumerated().map { index, controllerID in
                PartyClient(controllerID: controllerID, displayName: "Bot \(index + 1)")
            }
            var firstConnection: Task<Void, Never>?

            try await withAsyncCleanup {
                await captain.connect(host: "127.0.0.1", port: port)
                for (controllerID, bot) in zip(botIDs, bots) {
                    host.registerLocalBot(controllerID: controllerID)
                    await bot.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntil { host.players.count == PartyNetConstants.maximumControllers }

                firstConnection = Task {
                    await firstArrival.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntilAsync { await gate.isBlocking }
                await replacement.connect(host: "127.0.0.1", port: port)
                try await waitUntil {
                    host.players.count == PartyNetConstants.maximumControllers
                        && host.players.count { $0.kind == .human } == 2
                }

                #expect(host.players.count { $0.kind == .bot } == 6)
                #expect(replacement.player?.kind == .human)

                await gate.open()
                await firstConnection?.value
                #expect(host.players.contains {
                    host.controllerID(for: $0.id) == controllerID && $0.id == replacement.player?.id
                })
                #expect(host.players.count == PartyNetConstants.maximumControllers)
                #expect(host.players.count { $0.kind == .bot } == 6)
            } cleanup: {
                await gate.open()
                await firstConnection?.value
                await replacement.stop()
                await firstArrival.stop()
                await captain.stop()
                for bot in bots { await bot.stop() }
                await host.stop()
            }
        }
    }

    @Test func trustedBotIdentitySurvivesExpirationUntilExplicitlyUnregistered() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let host = PartyHost(reconnectGrace: .milliseconds(50))
            let port = try await host.start(hostName: "Bot Trust Test")
            let botID = ControllerID()
            host.registerLocalBot(controllerID: botID)
            let first = PartyClient(controllerID: botID, displayName: "Bot 1")
            await first.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.first?.kind == .bot }

            await first.stop()
            try await waitUntil { host.players.isEmpty }

            let replacement = PartyClient(controllerID: botID, displayName: "Bot 1 Again")
            await replacement.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.first?.displayName == "Bot 1 Again" }
            #expect(host.players.first?.kind == .bot)

            await replacement.stop()
            host.unregisterLocalBot(controllerID: botID)
            await host.stop()
        }
    }

    @Test func failedHumanHandshakeDoesNotDisplaceAnExistingBotsMark() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let failure = WelcomeFailure()
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(
                    inputs: inputs,
                    controlSender: { connection, message in
                        if case .welcome = message, await failure.shouldFail() {
                            throw CancellationError()
                        }
                        try await connection.send(message)
                    }
                )
            })
            let port = try await host.start(hostName: "Mark Rollback Test")
            let botID = ControllerID()
            host.registerLocalBot(controllerID: botID)
            let bot = PartyClient(controllerID: botID, displayName: "Bot", preferredMark: .circle)
            await bot.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.first?.mark == .circle }

            let human = PartyClient(displayName: "Human", preferredMark: .circle)
            await human.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.players.count == 1 }

            #expect(host.players.first?.kind == .bot)
            #expect(host.players.first?.mark == .circle)

            await human.stop()
            await bot.stop()
            await host.stop()
        }
    }

    @Test(arguments: [true, false])
    func markSwapDuringBotReconnectPublishesOnlyCommittedState(welcomeSucceeds: Bool) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = NthCallGate(blockedCall: 1)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(inputs: inputs, controlSender: { connection, message in
                    if case let .welcome(welcome) = message, welcome.player.displayName == "Returning" {
                        await gate.pauseIfNeeded()
                        if !welcomeSucceeds { throw CancellationError() }
                    }
                    try await connection.send(message)
                })
            })
            let port = try await host.start(hostName: "Reconnect mark swap")
            let botID = ControllerID()
            host.registerLocalBot(controllerID: botID)
            let bot = PartyClient(controllerID: botID, displayName: "Original", preferredMark: .circle)
            let replacement = PartyClient(controllerID: botID, displayName: "Returning")
            let human = PartyClient(displayName: "Selector", preferredMark: .star)
            var reconnect: Task<Void, Never>?

            try await withAsyncCleanup {
                await bot.connect(host: "127.0.0.1", port: port)
                await human.connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.players.count == 2 }
                let botSeat = try #require(bot.player?.id)
                let selector = try #require(human.player?.id)
                let previous = try #require(host.applicationConnectionID(for: botSeat))
                let updates = host.updates()
                reconnect = Task { await replacement.connect(host: "127.0.0.1", port: port) }
                try await waitUntilAsync { await gate.isBlocking }

                try #require(host.updateMark(.circle, for: selector) == .changed)
                let commits = try await capacityCommits(updates, captain: human)
                try #require(commits.count == 1)
                let swap = commits[0]
                #expect(swap.changes.count == 2)
                #expect(swap.members.map(\.player.mark) == [.star, .circle])
                #expect(swap.members.first?.connectionID == previous)
                #expect(swap.members.first?.player.displayName == "Original")
                #expect(swap.members.map(\.player) == host.players)

                await gate.open()
                await reconnect?.value
                if welcomeSucceeds {
                    try await waitUntil { host.players.first?.displayName == "Returning" }
                    let current = try #require(host.applicationConnectionID(for: botSeat))
                    #expect(current != previous)
                } else {
                    try await waitUntil { host.players.first?.isConnected == false }
                    #expect(host.players.first?.displayName == "Original")
                    #expect(host.applicationConnectionID(for: botSeat) == nil)
                }
                #expect(host.players.map(\.mark) == [.star, .circle])
            } cleanup: {
                await gate.open()
                await reconnect?.value
                await replacement.stop()
                await human.stop()
                await bot.stop()
                await host.stop()
            }
        }
    }

    @Test func pendingHumanDisplacementReservesTheBotsCurrentMark() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = NthCallGate(blockedCall: 3)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(
                    inputs: inputs,
                    controlSender: { connection, message in
                        if case .welcome = message { await gate.pauseIfNeeded() }
                        try await connection.send(message)
                    }
                )
            })
            let port = try await host.start(hostName: "Mark Reservation Test")
            let botID = ControllerID()
            let selectorID = ControllerID()
            host.registerLocalBot(controllerID: botID)
            let bot = PartyClient(controllerID: botID, displayName: "Bot", preferredMark: .circle)
            let selector = PartyClient(
                controllerID: selectorID,
                displayName: "Selector",
                preferredMark: .star
            )
            let entrant = PartyClient(displayName: "Entrant", preferredMark: .circle)
            var entrantConnection: Task<Void, Never>?

            try await withAsyncCleanup {
                await bot.connect(host: "127.0.0.1", port: port)
                await selector.connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.players.count == 2 }
                entrantConnection = Task {
                    await entrant.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntilAsync { await gate.isBlocking }

                let selectorPlayer = try #require(
                    host.players.first { host.controllerID(for: $0.id) == selectorID }
                )
                #expect(!host.assignMark(.circle, to: selectorPlayer.id))

                await gate.open()
                await entrantConnection?.value
                try await waitUntil { host.players.count == 3 }
                #expect(Set(host.players.map(\.mark)).count == host.players.count)
            } cleanup: {
                await gate.open()
                await entrantConnection?.value
                await entrant.stop()
                await selector.stop()
                await bot.stop()
                await host.stop()
            }
        }
    }

    @Test func pendingOrdinaryAssignmentBlocksAnAdmittedPlayersMarkChange() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let gate = NthCallGate(blockedCall: 2)
            let host = PartyHost(transportFactory: { inputs in
                HostTransport(
                    inputs: inputs,
                    controlSender: { connection, message in
                        if case .welcome = message { await gate.pauseIfNeeded() }
                        try await connection.send(message)
                    }
                )
            })
            let port = try await host.start(hostName: "Pending Mark Test")
            let selectorID = ControllerID()
            let selector = PartyClient(
                controllerID: selectorID,
                displayName: "Selector",
                preferredMark: .star
            )
            let entrant = PartyClient(displayName: "Entrant", preferredMark: .circle)
            var entrantConnection: Task<Void, Never>?

            try await withAsyncCleanup {
                await selector.connect(host: "127.0.0.1", port: port)
                try await waitUntil { host.players.count == 1 }
                entrantConnection = Task {
                    await entrant.connect(host: "127.0.0.1", port: port)
                }
                try await waitUntilAsync { await gate.isBlocking }

                let selectorPlayer = try #require(
                    host.players.first { host.controllerID(for: $0.id) == selectorID }
                )
                #expect(!host.assignMark(.circle, to: selectorPlayer.id))

                await gate.open()
                await entrantConnection?.value
                try await waitUntil { host.players.count == 2 }
                #expect(Set(host.players.map(\.mark)).count == host.players.count)
            } cleanup: {
                await gate.open()
                await entrantConnection?.value
                await entrant.stop()
                await selector.stop()
                await host.stop()
            }
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }

}
