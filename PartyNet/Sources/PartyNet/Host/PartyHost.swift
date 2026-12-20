import Foundation
import Observation
import OSLog
import Dependencies

public enum HostEvent: Sendable {
    case playerJoined(PlayerInfo)
    case playerReconnected(PlayerInfo)
    case playerDisconnected(PlayerInfo)
    case playerExpired(PlayerInfo, controllerID: ControllerID)
    case rosterChanged([PlayerInfo])
    case application(playerID: PlayerID, payload: Data)
    case failure(String)
}

@MainActor
@Observable
public final class PartyHost {
    public private(set) var players: [PlayerInfo] = []
    public private(set) var hostName = ""
    public private(set) var hostInstanceID = UUID()
    public private(set) var port: UInt16?
    public private(set) var errorMessage: String?
    public let inputs = InputStore()
    /// A bounded stream that ends if its subscriber cannot keep up. Read the property again
    /// to subscribe afresh, or use `eventStream(onOverflow:)` to observe an overflow directly.
    public nonisolated var events: AsyncStream<HostEvent> {
        eventHub.stream(onOverflow: {})
    }

    public nonisolated func eventStream(
        onOverflow: @escaping @Sendable () -> Void
    ) -> AsyncStream<HostEvent> {
        eventHub.stream(onOverflow: onOverflow)
    }

    /// Subscribe before start. A slow subscriber is closed on the first lost update.
    public nonisolated func updates(
        onOverflow: @escaping @Sendable () -> Void = {}
    ) -> AsyncStream<HostUpdate> {
        updateHub.stream(onOverflow: onOverflow)
    }

    @ObservationIgnored private var committedMembers: [HostMember] = []
    @ObservationIgnored private var membershipRevision: UInt64 = 0
    private nonisolated let updateHub = EventHub<HostUpdate>()

    private struct PlayerSession {
        let admissionID = UUID()
        let controllerID: ControllerID
        let playerID: PlayerID
        var displayName: String
        var mark: PlayerMark
        let kind: PlayerKind
        var connectionID: UUID?
        var sessionToken: UInt64?
        var isAdmitted: Bool
        var isWelcomedConnection: Bool
        var isLocal = false
        var isConnected: Bool { isLocal || (connectionID != nil && isWelcomedConnection) }
        var revision: UUID
        var graceTask: Task<Void, Never>?
    }

    private struct PendingRename: Sendable {
        let connectionID: UUID
        let boundedName: String
    }

    private struct RenameWorker: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct ConnectionWorker: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct PendingMarkDisplacement: Sendable {
        let botControllerID: ControllerID
        let previousMark: PlayerMark
        let replacementMark: PlayerMark
    }

    private struct InitialMarkAssignment: Sendable {
        let mark: PlayerMark
        let displacement: PendingMarkDisplacement?
    }

    private enum BroadcastResult: Sendable {
        case sent
        case cancelled
        case failed(connectionID: UUID, errorDescription: String)
    }

    private nonisolated let eventHub = EventHub<HostEvent>()
    private let logger = Logger(subsystem: "PartyNet", category: "PartyHost")
    private let reconnectGrace: Duration
    private let renameProcessingInterval: Duration
    private let transportFactory: @Sendable (InputStore) -> HostTransport
    private var configuration = PartyHostConfiguration()
    private var transport: HostTransport?
    private var transportTask: Task<Void, Never>?
    private var broadcastTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingRenames: [ControllerID: PendingRename] = [:]
    private var renameWorkers: [ControllerID: RenameWorker] = [:]
    private var helloWorkers: [UUID: ConnectionWorker] = [:]
    private var pendingPingResponses: [UUID: [UInt64]] = [:]
    private var pingWorkers: [UUID: ConnectionWorker] = [:]
    private var sessions: [ControllerID: PlayerSession] = [:]
    private var connectionOwners: [UUID: ControllerID] = [:]
    private var registeredLocalBotIDs: Set<ControllerID> = []
    private var pendingCapacityDisplacements: [ControllerID: PlayerSession] = [:]
    private var pendingMarkDisplacements: [ControllerID: PendingMarkDisplacement] = [:]

    // A capacity reservation can outlive a mark displacement when the target bot
    // retires. Its own mark must remain available for rollback until it resolves.
    private var reservedInitialMarks: Set<PlayerMark> {
        var marks = Set(pendingCapacityDisplacements.values.map(\.mark))
        for displacement in pendingMarkDisplacements.values {
            marks.insert(displacement.previousMark)
            marks.insert(displacement.replacementMark)
        }
        return marks
    }
    private var lifecycleGeneration: UInt64 = 0

    private static let maximumPendingPingResponsesPerConnection = 16

    public convenience init(
        reconnectGrace: Duration = PartyNetConstants.reconnectGrace,
        renameProcessingInterval: Duration = PartyNetConstants.renameProcessingInterval
    ) {
        self.init(
            reconnectGrace: reconnectGrace,
            renameProcessingInterval: renameProcessingInterval,
            transportFactory: { HostTransport(inputs: $0) }
        )
    }

    init(
        reconnectGrace: Duration = PartyNetConstants.reconnectGrace,
        renameProcessingInterval: Duration = PartyNetConstants.renameProcessingInterval,
        transportFactory: @escaping @Sendable (InputStore) -> HostTransport
    ) {
        self.reconnectGrace = reconnectGrace
        self.renameProcessingInterval = renameProcessingInterval
        self.transportFactory = transportFactory
    }

    isolated deinit {
        transportTask?.cancel()
        broadcastTasks.values.forEach { $0.cancel() }
        renameWorkers.values.forEach { $0.task.cancel() }
        helloWorkers.values.forEach { $0.task.cancel() }
        pingWorkers.values.forEach { $0.task.cancel() }
        sessions.values.forEach { $0.graceTask?.cancel() }
    }

    @discardableResult
    public func start(
        hostName: String,
        configuration: PartyHostConfiguration = PartyHostConfiguration(),
        hostInstanceID suppliedHostInstanceID: UUID? = nil
    ) async throws -> UInt16 {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        let previousTransport = prepareToStop()
        await previousTransport?.stop()
        guard lifecycleGeneration == generation else { throw PartyNetTransportError.stopped }
        self.hostName = hostName
        self.configuration = configuration
        let hostInstanceID = suppliedHostInstanceID ?? UUID()
        self.hostInstanceID = hostInstanceID
        errorMessage = nil
        let transport = transportFactory(inputs)
        self.transport = transport
        let stream = transport.eventStream { [weak self, weak transport] in
            Task { @MainActor [weak self, weak transport] in
                guard let self, let transport else { return }
                await self.transportEventStreamOverwhelmed(
                    transport,
                    generation: generation
                )
            }
        }
        transportTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event, generation: generation)
            }
        }
        do {
            let port = try await transport.start(
                hostName: hostName,
                hostInstanceID: hostInstanceID,
                bonjourServiceType: configuration.bonjourServiceType
            )
            guard lifecycleGeneration == generation, self.transport === transport else {
                await transport.stop()
                throw PartyNetTransportError.stopped
            }
            self.port = port
            return port
        } catch {
            await transport.stop()
            if lifecycleGeneration == generation, self.transport === transport {
                transportTask?.cancel()
                transportTask = nil
                self.transport = nil
                port = nil
                errorMessage = error.localizedDescription
                eventHub.yield(.failure(error.localizedDescription))
                updateHub.yield(.failure(error.localizedDescription))
            }
            throw error
        }
    }

    public func send(_ message: HostMessage, to playerID: PlayerID) async {
        if case .application(let payload) = message,
           payload.count > PartyNetConstants.maximumApplicationPayloadBytes { return }
        guard let session = sessions.values.first(where: {
                  $0.playerID == playerID && $0.isAdmitted && $0.isWelcomedConnection
              }),
              let connectionID = session.connectionID else { return }
        do {
            try await transport?.send(message, to: connectionID)
        } catch {
            logger.debug("Send to player \(playerID.rawValue) failed: \(error.localizedDescription)")
        }
    }

    public func controllerID(for playerID: PlayerID) -> ControllerID? {
        sessions.values.first { $0.playerID == playerID && $0.isAdmitted }?.controllerID
    }

    /// Identifies an admission across connection changes until the controller leaves or expires.
    public func admissionID(for controllerID: ControllerID) -> UUID? {
        guard let session = sessions[controllerID], session.isAdmitted else { return nil }
        return session.admissionID
    }

    /// Marks a controller identity as a trusted in-process bot before it connects.
    /// Remote clients cannot opt into bot privileges through the wire protocol.
    public func registerLocalBot(controllerID: ControllerID) {
        registeredLocalBotIDs.insert(controllerID)
    }

    public func unregisterLocalBot(controllerID: ControllerID) {
        registeredLocalBotIDs.remove(controllerID)
    }

    /// Allocate an in-process seat in the same table as welcomed and grace-held phones.
    /// The returned player ID is reusable. Keep the controller ID for retirement.
    public func admitLocalBot(
        controllerID: ControllerID, displayName: String, preferredMark: PlayerMark? = nil
    ) -> PlayerID? {
        guard port != nil, sessions[controllerID] == nil,
              !registeredLocalBotIDs.contains(controllerID),
              !pendingCapacityDisplacements.values.contains(where: { $0.controllerID == controllerID }),
              let playerID = lowestAvailablePlayerID(),
              let assignment = assignInitialMark(
                  preferred: preferredMark, kind: .bot, playerID: playerID
              ) else { return nil }
        let bot = PlayerSession(
            controllerID: controllerID, playerID: playerID,
            displayName: DisplayName.sanitized(displayName, fallback: "Player \(playerID.rawValue + 1)"),
            mark: assignment.mark, kind: .bot, connectionID: nil, sessionToken: nil,
            isAdmitted: true, isWelcomedConnection: false, isLocal: true, revision: UUID()
        )
        sessions[controllerID] = bot
        refreshPlayers()
        eventHub.yield(.playerJoined(info(for: bot, connected: true)))
        return playerID
    }

    @discardableResult
    public func removeLocalBot(controllerID: ControllerID) -> Bool {
        let bot: PlayerSession
        if let current = sessions[controllerID], current.isLocal {
            sessions.removeValue(forKey: controllerID)
            bot = current
        } else if let pending = pendingCapacityDisplacements.first(where: {
            $0.value.controllerID == controllerID && $0.value.isLocal
        }) {
            // Explicit retirement during a delayed welcome cancels restoration.
            pendingCapacityDisplacements.removeValue(forKey: pending.key)
            bot = pending.value
        } else {
            return false
        }
        discardPendingInitialMarkAssignment(for: controllerID)
        inputs.remove(bot.playerID)
        refreshPlayers()
        eventHub.yield(.playerExpired(info(for: bot, connected: false), controllerID: controllerID))
        return true
    }

    public enum MarkAssignmentResult: Equatable, Sendable {
        case changed
        case unchanged
        case rejected
    }

    /// Reports whether the mark request was accepted, including repeat requests.
    @discardableResult
    public func assignMark(_ mark: PlayerMark, to playerID: PlayerID) -> Bool {
        updateMark(mark, for: playerID) != .rejected
    }

    /// Assigns a unique waiting-room mark. Humans can displace a bot, but never
    /// another human; the displaced bot inherits the human's previous mark.
    public func updateMark(_ mark: PlayerMark, for playerID: PlayerID) -> MarkAssignmentResult {
        guard let requesterID = sessions.first(where: { $0.value.playerID == playerID })?.key,
              var requester = sessions[requesterID],
              requester.isAdmitted else { return .rejected }
        guard requester.mark != mark else { return .unchanged }
        guard !reservedInitialMarks.contains(mark),
              !pendingMarkDisplacements.values.contains(where: {
                  $0.botControllerID == requesterID
              }) else { return .rejected }

        var holderEntry: (key: ControllerID, value: PlayerSession)?
        for entry in sessions where entry.key != requesterID && entry.value.mark == mark {
            guard holderEntry == nil else { return .rejected }
            holderEntry = entry
        }
        if let holderEntry {
            guard requester.kind == .human,
                  holderEntry.value.isAdmitted,
                  holderEntry.value.kind == .bot else { return .rejected }
            var holder = holderEntry.value
            holder.mark = requester.mark
            sessions[holderEntry.key] = holder
        }

        requester.mark = mark
        sessions[requesterID] = requester
        refreshPlayers()
        return .changed
    }

    @discardableResult
    public func sendApplication(_ payload: Data, to playerID: PlayerID) async -> Bool {
        guard let connectionID = applicationConnectionID(for: playerID) else { return false }
        return await sendApplication(payload, to: playerID, matchingConnectionID: connectionID)
    }

    /// Identifies the welcomed connection that can receive application messages for this player.
    public func applicationConnectionID(for playerID: PlayerID) -> UUID? {
        sessions.values.first {
            $0.playerID == playerID && $0.isAdmitted && $0.isWelcomedConnection
        }?.connectionID
    }

    /// Sends only if the player's welcomed connection still matches the captured identity.
    @discardableResult
    public func sendApplication(
        _ payload: Data, to playerID: PlayerID, matchingConnectionID connectionID: UUID
    ) async -> Bool {
        guard payload.count <= PartyNetConstants.maximumApplicationPayloadBytes else { return false }
        let generation = lifecycleGeneration
        guard let transport,
              applicationConnectionID(for: playerID) == connectionID,
              canBroadcast(generation: generation, over: transport) else { return false }
        do {
            try await transport.send(.application(payload), to: connectionID)
            return canBroadcast(generation: generation, over: transport)
        } catch {
            logger.debug("Application send to player \(playerID.rawValue) failed: \(error.localizedDescription)")
            return false
        }
    }

    public func broadcast(_ message: HostMessage) async {
        if case .application(let payload) = message,
           payload.count > PartyNetConstants.maximumApplicationPayloadBytes { return }
        let generation = lifecycleGeneration
        let connectionIDs = sessions.values.compactMap { session in
            session.isAdmitted && session.isWelcomedConnection ? session.connectionID : nil
        }
        guard let transport else { return }
        let broadcastID = UUID()
        let task = Task { [weak self, transport] in
            guard let self else { return }
            await withTaskGroup(of: BroadcastResult.self) { group in
                for connectionID in connectionIDs {
                    group.addTask { [weak self, transport] in
                        guard !Task.isCancelled,
                              let self,
                              await self.canBroadcast(generation: generation, over: transport)
                        else { return .cancelled }
                        do {
                            try await transport.send(message, to: connectionID)
                            return .sent
                        } catch is CancellationError {
                            return .cancelled
                        } catch {
                            return .failed(
                                connectionID: connectionID,
                                errorDescription: error.localizedDescription
                            )
                        }
                    }
                }
                for await result in group {
                    guard !Task.isCancelled,
                          self.canBroadcast(generation: generation, over: transport)
                    else {
                        group.cancelAll()
                        return
                    }
                    guard case let .failed(connectionID, errorDescription) = result else {
                        continue
                    }
                    logger.debug(
                        "Broadcast to connection \(connectionID, privacy: .public) failed: \(errorDescription)"
                    )
                }
            }
        }
        broadcastTasks[broadcastID] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        broadcastTasks.removeValue(forKey: broadcastID)
    }

    private func transportEventStreamOverwhelmed(
        _ transport: HostTransport,
        generation: UInt64
    ) async {
        guard lifecycleGeneration == generation, self.transport === transport else { return }
        let message = "The host transport event stream could not keep up."
        errorMessage = message
        eventHub.yield(.failure(message))
        updateHub.yield(.failure(message))
        await tearDown()
    }

    public func stop() async {
        await tearDown()
    }

    private func tearDown() async {
        lifecycleGeneration &+= 1
        let transport = prepareToStop()
        eventHub.finish()
        updateHub.finish()
        await transport?.stop()
    }

    private func prepareToStop() -> HostTransport? {
        let transport = transport
        self.transport = nil
        transportTask?.cancel()
        transportTask = nil
        broadcastTasks.values.forEach { $0.cancel() }
        broadcastTasks.removeAll()
        renameWorkers.values.forEach { $0.task.cancel() }
        renameWorkers.removeAll()
        pendingRenames.removeAll()
        helloWorkers.values.forEach { $0.task.cancel() }
        helloWorkers.removeAll()
        pingWorkers.values.forEach { $0.task.cancel() }
        pingWorkers.removeAll()
        pendingPingResponses.removeAll()
        for session in sessions.values {
            session.graceTask?.cancel()
        }
        sessions.removeAll()
        connectionOwners.removeAll()
        registeredLocalBotIDs.removeAll()
        pendingCapacityDisplacements.removeAll()
        pendingMarkDisplacements.removeAll()
        committedMembers.removeAll()
        membershipRevision = 0
        players.removeAll()
        inputs.removeAll()
        port = nil
        return transport
    }

    private func canBroadcast(generation: UInt64, over transport: HostTransport) -> Bool {
        !Task.isCancelled
            && lifecycleGeneration == generation
            && self.transport === transport
    }

#if DEBUG
    public func configureFixture(hostName: String, players: [PlayerInfo]) {
        self.hostName = hostName
        self.players = players
    }

    public func simulateTransportEventStreamOverflowForTesting() async {
        await simulateTransportOverflowForTesting()
    }
#endif

    func simulateTransportOverflowForTesting() async {
        guard let transport else { return }
        await transport.simulateEventOverflowForTesting()
    }

    private func handle(_ event: HostTransportEvent, generation: UInt64) async {
        guard lifecycleGeneration == generation else { return }
        switch event {
        case let .hello(connectionID, hello):
            enqueueHello(connectionID: connectionID, hello: hello, generation: generation)
        case let .message(connectionID, message):
            await handleMessage(connectionID: connectionID, message: message, generation: generation)
        case let .disconnected(connectionID):
            await handleDisconnect(connectionID: connectionID, generation: generation)
        case let .failure(message):
            errorMessage = message
            eventHub.yield(.failure(message))
            updateHub.yield(.failure(message))
        }
    }

    private func enqueueHello(connectionID: UUID, hello: Hello, generation: UInt64) {
        helloWorkers.removeValue(forKey: connectionID)?.task.cancel()
        let workerID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.handleHello(connectionID: connectionID, hello: hello, generation: generation)
            self.finishHelloWorker(connectionID: connectionID, workerID: workerID)
        }
        helloWorkers[connectionID] = ConnectionWorker(id: workerID, task: task)
    }

    private func finishHelloWorker(connectionID: UUID, workerID: UUID) {
        guard helloWorkers[connectionID]?.id == workerID else { return }
        helloWorkers.removeValue(forKey: connectionID)
    }

    private func handleHello(connectionID: UUID, hello: Hello, generation: UInt64) async {
        guard lifecycleGeneration == generation, let transport else { return }
        guard hello.protocolVersion == PartyNetConstants.protocolVersion else {
            await transport.respond(
                to: connectionID,
                with: .reject(.versionMismatch(hostVersion: PartyNetConstants.protocolVersion))
            )
            return
        }

        guard let udpPort = await transport.udpPort else {
            await transport.respond(to: connectionID, with: .reject(.malformedHello))
            return
        }
        guard lifecycleGeneration == generation else { return }

        guard sessions[hello.controllerID]?.isLocal != true,
              !pendingCapacityDisplacements.values.contains(where: {
                  $0.isLocal && $0.controllerID == hello.controllerID
              }) else {
            await transport.respond(to: connectionID, with: .reject(.replaced))
            return
        }

        let fallbackName: String
        let session: PlayerSession
        let isNewSession: Bool
        let token: UInt64
        if var existing = sessions[hello.controllerID] {
            cancelPendingRename(for: hello.controllerID)
            isNewSession = false
            fallbackName = "Player \(existing.playerID.rawValue + 1)"
            let oldToken = existing.sessionToken
            let oldConnection = existing.connectionID
            if let oldConnection { connectionOwners.removeValue(forKey: oldConnection) }
            existing.graceTask?.cancel()
            existing.graceTask = nil
            existing.revision = UUID()
            existing.connectionID = connectionID
            existing.isWelcomedConnection = false
            token = UInt64.random(in: UInt64.min...UInt64.max)
            existing.sessionToken = token
            sessions[hello.controllerID] = existing
            connectionOwners[connectionID] = hello.controllerID
            if let oldToken { await transport.invalidate(token: oldToken) }
            guard lifecycleGeneration == generation,
                  sessions[hello.controllerID]?.connectionID == connectionID else {
                await abandonReconnectHandshake(
                    on: transport,
                    connectionID: connectionID,
                    replacedConnectionID: oldConnection
                )
                return
            }
            inputs.remove(existing.playerID)
            if let oldConnection {
                await transport.replace(connectionID: oldConnection)
            }
            guard lifecycleGeneration == generation,
                  sessions[hello.controllerID]?.connectionID == connectionID else {
                await abandonReconnectHandshake(on: transport, connectionID: connectionID)
                return
            }
            // Keep the proposed name out of the live session until the welcome succeeds.
            existing.displayName = DisplayName.sanitized(hello.displayName, fallback: fallbackName)
            session = existing
        } else {
            isNewSession = true
            let kind: PlayerKind = registeredLocalBotIDs.contains(hello.controllerID) ? .bot : .human
            let displaced = sessions.count >= PartyNetConstants.maximumControllers && kind == .human
                ? reserveBotCapacityForHumanAdmission() : nil
            // Only this admission may use the capacity bot's mark. Publish its
            // reservation after choosing the mark and before yielding to transport.
            guard let playerID = lowestAvailablePlayerID(),
                  let markAssignment = assignInitialMark(
                      preferred: hello.preferredMark, kind: kind, playerID: playerID
                  ) else {
                if let displaced { sessions[displaced.controllerID] = displaced }
                await transport.respond(to: connectionID, with: .reject(.full))
                return
            }
            pendingCapacityDisplacements[hello.controllerID] = displaced
            pendingMarkDisplacements[hello.controllerID] = markAssignment.displacement
            fallbackName = "Player \(playerID.rawValue + 1)"
            token = UInt64.random(in: UInt64.min...UInt64.max)
            let created = PlayerSession(
                controllerID: hello.controllerID,
                playerID: playerID,
                displayName: DisplayName.sanitized(hello.displayName, fallback: fallbackName),
                mark: markAssignment.mark,
                kind: kind,
                connectionID: connectionID,
                sessionToken: token,
                isAdmitted: false,
                isWelcomedConnection: false,
                revision: UUID()
            )
            sessions[hello.controllerID] = created
            connectionOwners[connectionID] = hello.controllerID
            session = created
        }

        let player = info(for: session, connected: true)
        let welcome = Welcome(
            player: player,
            udpPort: udpPort,
            sessionToken: token,
            hostName: hostName,
            hostInstanceID: hostInstanceID
        )
        let accepted = await transport.respond(to: connectionID, with: .accept(welcome))
        guard lifecycleGeneration == generation else { return }
        guard accepted else {
            if pendingCapacityDisplacements[hello.controllerID] != nil {
                await rollbackFailedCapacityReplacement(
                    controllerID: hello.controllerID,
                    connectionID: connectionID,
                    generation: generation
                )
            } else {
                await rollbackFailedHello(
                    controllerID: hello.controllerID,
                    connectionID: connectionID,
                    isNewSession: isNewSession,
                    generation: generation
                )
            }
            return
        }
        guard var admitted = sessions[hello.controllerID], admitted.connectionID == connectionID else {
            if sessions[hello.controllerID] == nil {
                discardPendingInitialMarkAssignment(for: hello.controllerID)
            }
            await transport.disconnect(connectionID: connectionID)
            return
        }
        let capacityDisplacement = pendingCapacityDisplacements.removeValue(
            forKey: hello.controllerID
        )
        commitPendingInitialMarkAssignment(for: hello.controllerID)
        admitted.displayName = session.displayName
        admitted.isAdmitted = true
        admitted.isWelcomedConnection = true
        sessions[hello.controllerID] = admitted
        if let capacityDisplacement { commitBotCapacityDisplacement(capacityDisplacement) }
        refreshPlayers()
        if let capacityDisplacement, capacityDisplacement.isAdmitted {
            eventHub.yield(.playerExpired(
                info(for: capacityDisplacement, connected: false),
                controllerID: capacityDisplacement.controllerID
            ))
        }
        let committed = info(for: admitted, connected: true)
        eventHub.yield(isNewSession ? .playerJoined(committed) : .playerReconnected(committed))
        if let capacityDisplacement {
            await disconnectDisplacedBot(capacityDisplacement)
        }
    }

    private func abandonReconnectHandshake(
        on transport: HostTransport,
        connectionID: UUID,
        replacedConnectionID: UUID? = nil
    ) async {
        _ = await transport.respond(to: connectionID, with: .reject(.replaced))
        if let replacedConnectionID {
            await transport.replace(connectionID: replacedConnectionID)
        }
    }

    private func rollbackFailedHello(
        controllerID: ControllerID,
        connectionID: UUID,
        isNewSession: Bool,
        generation: UInt64
    ) async {
        guard lifecycleGeneration == generation else { return }
        guard let session = sessions[controllerID] else { return }
        if isNewSession {
            guard session.connectionID == connectionID
                    || (!session.isAdmitted && session.connectionID == nil) else { return }
            sessions.removeValue(forKey: controllerID)
            discardPendingInitialMarkAssignment(for: controllerID)
            connectionOwners.removeValue(forKey: connectionID)
            session.graceTask?.cancel()
            inputs.remove(session.playerID)
            refreshPlayers()
            if let token = session.sessionToken { await transport?.invalidate(token: token) }
            await transport?.disconnect(connectionID: connectionID)
        } else {
            guard session.connectionID == connectionID else { return }
            await handleDisconnect(connectionID: connectionID, generation: generation)
        }
    }

    private func reserveBotCapacityForHumanAdmission() -> PlayerSession? {
        let reserved = reservedInitialMarks
        guard let entry = sessions
            .filter({
                $0.value.kind == .bot
                    && $0.value.isAdmitted
                    && $0.value.isConnected
                    && !reserved.contains($0.value.mark)
            })
            .max(by: { $0.value.playerID.rawValue < $1.value.playerID.rawValue }) else {
            return nil
        }
        cancelPendingRename(for: entry.key)
        entry.value.graceTask?.cancel()
        sessions.removeValue(forKey: entry.key)
        return entry.value
    }

    private func rollbackFailedCapacityReplacement(
        controllerID: ControllerID,
        connectionID: UUID,
        generation: UInt64
    ) async {
        guard lifecycleGeneration == generation,
              let replacement = sessions[controllerID],
              replacement.connectionID == connectionID
                || (!replacement.isAdmitted && replacement.connectionID == nil) else { return }
        guard pendingCapacityDisplacements[controllerID] != nil else {
            await rollbackFailedHello(
                controllerID: controllerID,
                connectionID: connectionID,
                isNewSession: true,
                generation: generation
            )
            return
        }
        sessions.removeValue(forKey: controllerID)
        discardPendingInitialMarkAssignment(for: controllerID)
        connectionOwners.removeValue(forKey: connectionID)
        replacement.graceTask?.cancel()
        inputs.remove(replacement.playerID)
        let expiredBot = restorePendingCapacityDisplacement(for: controllerID)
        refreshPlayers()
        if let expiredBot, expiredBot.isAdmitted {
            eventHub.yield(.playerExpired(
                info(for: expiredBot, connected: false),
                controllerID: expiredBot.controllerID
            ))
        }
        if let token = replacement.sessionToken { await transport?.invalidate(token: token) }
        await transport?.disconnect(connectionID: connectionID)
    }

    private func restorePendingCapacityDisplacement(for controllerID: ControllerID) -> PlayerSession? {
        guard let bot = pendingCapacityDisplacements.removeValue(forKey: controllerID) else {
            return nil
        }
        if bot.isLocal {
            sessions[bot.controllerID] = bot
            return nil
        }
        guard let connectionID = bot.connectionID,
              connectionOwners[connectionID] == bot.controllerID else {
            inputs.remove(bot.playerID)
            return bot
        }
        sessions[bot.controllerID] = bot
        return nil
    }

    private func commitBotCapacityDisplacement(_ bot: PlayerSession) {
        if let connectionID = bot.connectionID {
            connectionOwners.removeValue(forKey: connectionID)
        }
        bot.graceTask?.cancel()
        inputs.remove(bot.playerID)
    }

    private func disconnectDisplacedBot(_ bot: PlayerSession) async {
        if let connectionID = bot.connectionID {
            await transport?.disconnect(connectionID: connectionID)
        }
        if let token = bot.sessionToken {
            await transport?.invalidate(token: token)
        }
    }

    private func handleMessage(
        connectionID: UUID,
        message: ClientMessage,
        generation: UInt64
    ) async {
        guard lifecycleGeneration == generation else { return }
        guard let controllerID = connectionOwners[connectionID], let session = sessions[controllerID],
              session.connectionID == connectionID,
              session.isAdmitted,
              session.isWelcomedConnection else { return }

        switch message {
        case .hello:
            break
        case let .rename(name):
            enqueueRename(
                name,
                controllerID: controllerID,
                connectionID: connectionID,
                generation: generation
            )
        case let .application(payload):
            guard payload.count <= PartyNetConstants.maximumApplicationPayloadBytes else { return }
            updateHub.yield(.command(HostCommand(
                revision: membershipRevision, playerID: session.playerID,
                controllerID: controllerID, admissionID: session.admissionID,
                connectionID: connectionID, payload: payload
            )))
            eventHub.yield(.application(playerID: session.playerID, payload: payload))
        case let .input(frame):
            guard frame.token == session.sessionToken else { return }
            _ = inputs.update(frame, for: session.playerID)
        case let .ping(value):
            enqueuePingResponse(value, connectionID: connectionID, generation: generation)
        case .leave:
            await expire(controllerID: controllerID, generation: generation)
        }
    }

    private func enqueuePingResponse(_ nonce: UInt64, connectionID: UUID, generation: UInt64) {
        var pending = pendingPingResponses[connectionID, default: []]
        guard !pending.contains(nonce) else { return }
        guard pending.count < Self.maximumPendingPingResponsesPerConnection else {
            logger.warning(
                "Dropping excess ping response for connection \(connectionID, privacy: .public)"
            )
            return
        }
        pending.append(nonce)
        pendingPingResponses[connectionID] = pending
        guard pingWorkers[connectionID] == nil else { return }
        let workerID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainPingResponses(
                connectionID: connectionID,
                workerID: workerID,
                generation: generation
            )
        }
        pingWorkers[connectionID] = ConnectionWorker(id: workerID, task: task)
    }

    private func drainPingResponses(connectionID: UUID, workerID: UUID, generation: UInt64) async {
        defer { finishPingWorker(connectionID: connectionID, workerID: workerID) }
        while !Task.isCancelled,
              lifecycleGeneration == generation,
              pingWorkers[connectionID]?.id == workerID,
              let nonce = dequeuePingResponse(for: connectionID),
              let transport {
            do {
                try await transport.send(.pingResponse(nonce), to: connectionID)
            } catch is CancellationError {
                return
            } catch {
                logger.debug(
                    "Ping response to connection \(connectionID, privacy: .public) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func finishPingWorker(connectionID: UUID, workerID: UUID) {
        guard pingWorkers[connectionID]?.id == workerID else { return }
        pingWorkers.removeValue(forKey: connectionID)
    }

    private func dequeuePingResponse(for connectionID: UUID) -> UInt64? {
        guard var pending = pendingPingResponses[connectionID], !pending.isEmpty else {
            pendingPingResponses.removeValue(forKey: connectionID)
            return nil
        }
        let nonce = pending.removeFirst()
        if pending.isEmpty {
            pendingPingResponses.removeValue(forKey: connectionID)
        } else {
            pendingPingResponses[connectionID] = pending
        }
        return nonce
    }

    private func handleDisconnect(connectionID: UUID, generation: UInt64) async {
        guard lifecycleGeneration == generation else { return }
        helloWorkers.removeValue(forKey: connectionID)?.task.cancel()
        pingWorkers.removeValue(forKey: connectionID)?.task.cancel()
        pendingPingResponses.removeValue(forKey: connectionID)
        guard let controllerID = connectionOwners.removeValue(forKey: connectionID),
              var session = sessions[controllerID], session.connectionID == connectionID else { return }
        cancelPendingRename(for: controllerID)
        let wasAdmitted = session.isAdmitted
        let token = session.sessionToken
        session.connectionID = nil
        session.sessionToken = nil
        session.isWelcomedConnection = false
        session.revision = UUID()
        let revision = session.revision
        session.graceTask?.cancel()
        let grace = reconnectGrace
        @Dependency(\.continuousClock) var clock
        session.graceTask = Task { [weak self, grace] in
            do {
                try await clock.sleep(for: grace)
                guard !Task.isCancelled else { return }
                await self?.expire(
                    controllerID: controllerID,
                    generation: generation,
                    expectedRevision: revision
                )
            } catch {}
        }
        sessions[controllerID] = session
        refreshPlayers()
        if wasAdmitted {
            let player = info(for: session, connected: false)
            eventHub.yield(.playerDisconnected(player))
        }
        if let token { await transport?.invalidate(token: token) }
    }

    private func expire(
        controllerID: ControllerID,
        generation: UInt64,
        expectedRevision: UUID? = nil
    ) async {
        guard lifecycleGeneration == generation,
              let current = sessions[controllerID],
              expectedRevision == nil || current.revision == expectedRevision else { return }
        cancelPendingRename(for: controllerID)
        _ = sessions.removeValue(forKey: controllerID)
        discardPendingInitialMarkAssignment(for: controllerID)
        let session = current
        if let connectionID = session.connectionID {
            connectionOwners.removeValue(forKey: connectionID)
        }
        session.graceTask?.cancel()
        inputs.remove(session.playerID)
        let expiredCapacityBot = restorePendingCapacityDisplacement(for: controllerID)
        refreshPlayers()
        if session.isAdmitted {
            eventHub.yield(.playerExpired(
                info(for: session, connected: false),
                controllerID: session.controllerID
            ))
        }
        if let expiredCapacityBot, expiredCapacityBot.isAdmitted {
            eventHub.yield(.playerExpired(
                info(for: expiredCapacityBot, connected: false),
                controllerID: expiredCapacityBot.controllerID
            ))
        }
        if let connectionID = session.connectionID {
            await transport?.disconnect(connectionID: connectionID)
        }
        if let token = session.sessionToken { await transport?.invalidate(token: token) }
    }

    private func enqueueRename(
        _ name: String,
        controllerID: ControllerID,
        connectionID: UUID,
        generation: UInt64
    ) {
        let pending = PendingRename(
            connectionID: connectionID,
            boundedName: DisplayName.boundedForAnalysis(name)
        )
        if renameWorkers[controllerID] != nil {
            pendingRenames[controllerID] = pending
            return
        }

        applyRename(pending, controllerID: controllerID)
        startRenameWorker(
            controllerID: controllerID,
            generation: generation
        )
    }

    private func applyRename(_ pending: PendingRename, controllerID: ControllerID) {
        guard var session = sessions[controllerID],
              session.connectionID == pending.connectionID,
              session.isAdmitted,
              session.isWelcomedConnection else { return }
        let sanitized = DisplayName.sanitized(
            pending.boundedName,
            fallback: "Player \(session.playerID.rawValue + 1)"
        )
        guard sanitized != session.displayName else { return }
        session.displayName = sanitized
        sessions[controllerID] = session
        refreshPlayers()
    }

    private func startRenameWorker(
        controllerID: ControllerID,
        generation: UInt64
    ) {
        @Dependency(\.continuousClock) var continuousClock
        let clock = AnyClock(continuousClock)
        let workerID = UUID()
        let task = Task { [weak self, clock] in
            guard let self else { return }
            await self.runRenameWorker(
                controllerID: controllerID,
                workerID: workerID,
                generation: generation,
                clock: clock
            )
        }
        renameWorkers[controllerID] = RenameWorker(
            id: workerID,
            task: task
        )
    }

    private func runRenameWorker(
        controllerID: ControllerID,
        workerID: UUID,
        generation: UInt64,
        clock: AnyClock<Duration>
    ) async {
        defer { finishRenameWorker(controllerID: controllerID, workerID: workerID) }
        while !Task.isCancelled, lifecycleGeneration == generation {
            do {
                try await clock.sleep(for: renameProcessingInterval)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  lifecycleGeneration == generation,
                  renameWorkers[controllerID]?.id == workerID,
                  let pending = pendingRenames.removeValue(forKey: controllerID) else { return }
            applyRename(pending, controllerID: controllerID)
        }
    }

    private func finishRenameWorker(controllerID: ControllerID, workerID: UUID) {
        guard renameWorkers[controllerID]?.id == workerID else { return }
        renameWorkers.removeValue(forKey: controllerID)
    }

    private func cancelPendingRename(for controllerID: ControllerID) {
        renameWorkers.removeValue(forKey: controllerID)?.task.cancel()
        pendingRenames.removeValue(forKey: controllerID)
    }

    private func lowestAvailablePlayerID() -> PlayerID? {
        let used = Set(sessions.values.map(\.playerID))
        return (0..<PartyNetConstants.maximumControllers)
            .map { PlayerID(UInt8($0)) }
            .first { !used.contains($0) }
    }

    private func assignInitialMark(
        preferred: PlayerMark?,
        kind: PlayerKind,
        playerID: PlayerID
    ) -> InitialMarkAssignment? {
        if let preferred, !reservedInitialMarks.contains(preferred) {
            let holders = sessions.filter { $0.value.mark == preferred }
            if holders.isEmpty {
                return InitialMarkAssignment(mark: preferred, displacement: nil)
            }
            if kind == .human,
               holders.count == 1,
               let holder = holders.first,
               holder.value.kind == .bot,
               let replacement = firstAvailableMark(startingAt: holder.value.playerID) {
                return InitialMarkAssignment(
                    mark: preferred,
                    displacement: PendingMarkDisplacement(
                        botControllerID: holder.key,
                        previousMark: preferred,
                        replacementMark: replacement
                    )
                )
            }
        }

        guard let mark = firstAvailableMark(startingAt: playerID) else { return nil }
        return InitialMarkAssignment(mark: mark, displacement: nil)
    }

    private func firstAvailableMark(startingAt playerID: PlayerID) -> PlayerMark? {
        let used = Set(sessions.values.map(\.mark)).union(reservedInitialMarks)
        let marks = PlayerMark.allCases
        let start = Int(playerID.rawValue) % marks.count
        return (0..<marks.count)
            .map { marks[(start + $0) % marks.count] }
            .first { !used.contains($0) }
    }

    private func commitPendingInitialMarkAssignment(for controllerID: ControllerID) {
        guard let displacement = pendingMarkDisplacements.removeValue(forKey: controllerID) else {
            return
        }
        guard var bot = sessions[displacement.botControllerID],
              bot.mark == displacement.previousMark else { return }
        bot.mark = displacement.replacementMark
        sessions[displacement.botControllerID] = bot
    }

    private func discardPendingInitialMarkAssignment(for controllerID: ControllerID) {
        // Either the arriving human or the bot they would displace can leave.
        pendingMarkDisplacements = pendingMarkDisplacements.filter {
            $0.key != controllerID && $0.value.botControllerID != controllerID
        }
    }

    private func info(for session: PlayerSession, connected: Bool) -> PlayerInfo {
        PlayerInfo(
            id: session.playerID,
            displayName: session.displayName,
            colorHex: configuration.playerColorHex(session.playerID),
            isConnected: connected,
            mark: session.mark,
            kind: session.kind
        )
    }

    private func commitMembership() {
        // During a welcome, unrelated renames or drops can refresh the roster. Keep
        // the prior owner visible until this reservation commits or rolls back.
        var next: [HostMember] = []
        for session in sessions.values where session.isAdmitted {
            if session.connectionID != nil, !session.isWelcomedConnection,
               let previous = committedMembers.first(where: { $0.admissionID == session.admissionID }) {
                // A mark swap commits independently of the pending welcome. Keep the
                // last committed identity and connection, but publish both new marks.
                var player = previous.player
                player.mark = session.mark
                next.append(HostMember(
                    player: player, controllerID: previous.controllerID,
                    admissionID: previous.admissionID, connectionID: previous.connectionID, isLocal: previous.isLocal
                ))
                continue
            }
            next.append(HostMember(
                player: info(for: session, connected: session.isConnected),
                controllerID: session.controllerID, admissionID: session.admissionID,
                connectionID: session.isWelcomedConnection ? session.connectionID : nil, isLocal: session.isLocal
            ))
        }
        for bot in pendingCapacityDisplacements.values {
            if let previous = committedMembers.first(where: { $0.admissionID == bot.admissionID }) {
                next.append(previous)
            }
        }
        next.sort { $0.player.id < $1.player.id }
        guard next != committedMembers else { return }
        membershipRevision &+= 1
        let commit = MembershipCommit(revision: membershipRevision, previous: committedMembers, members: next)
        committedMembers = next
        updateHub.yield(.membership(commit))
    }

    private func refreshPlayers() {
        commitMembership()
        let refreshedPlayers = committedMembers.map(\.player)
        guard refreshedPlayers != players else { return }
        players = refreshedPlayers
        eventHub.yield(.rosterChanged(players))
    }
}
