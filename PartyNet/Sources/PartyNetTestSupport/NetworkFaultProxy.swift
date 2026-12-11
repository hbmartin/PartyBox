import Dependencies
import Foundation
import Network
import PartyNet

public actor NetworkFaultProxy {
    package typealias UDPSender = @Sendable (NetworkConnection<UDP>, Data) async throws -> Void

    private struct BufferedDatagram: Sendable {
        let data: Data
        let token: UInt64
    }

    private struct ScheduledDatagram: Sendable {
        let packet: BufferedDatagram
        let deadline: AnyClock<Duration>.Instant
    }

    private struct UDPForwardWorker: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct UDPSession {
        let bridgeID: UUID
        let controllerID: ControllerID
        let upstreamPort: NWEndpoint.Port
        var decisions: UDPSessionDecisions
    }

    package static let maximumQueuedForwardsPerToken = 256

    private let clock: AnyClock<Duration>
    private let udpSender: UDPSender
    private var profile: FaultRigProfile
    private var sharedDecisions: UDPDecisionStream
    private var metrics = FaultRigMetrics()

    private var upstreamHost: NWEndpoint.Host?
    private var upstreamTCPPort: NWEndpoint.Port?
    private var downstreamTCPListener: NetworkListener<HostControlProtocol>?
    private var downstreamUDPListener: NetworkListener<UDP>?
    private var listenerTasks: [Task<Void, Never>] = []
    private var controlHandlerTasks: [UUID: Task<Void, Never>] = [:]
    private var udpHandlerTasks: [UUID: Task<Void, Never>] = [:]
    private var udpForwardTasks: [UInt64: UDPForwardWorker] = [:]
    private var udpForwardQueues: [UInt64: [ScheduledDatagram]] = [:]
    private var bridgeTasks: [UUID: [Task<Void, Never>]] = [:]
    private var bridgeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var bridgeControllerIDs: [UUID: ControllerID] = [:]
    private var bridgeTokens: [UUID: UInt64] = [:]
    private var downstreamConnections: [UUID: HostControlConnection] = [:]
    private var upstreamConnections: [UUID: ClientControlConnection] = [:]
    private var upstreamUDPConnections: [UInt64: NetworkConnection<UDP>] = [:]
    private var udpSessions: [UInt64: UDPSession] = [:]
    private var reorderQueues: [UInt64: [BufferedDatagram]] = [:]
    private var inFlightUDPForwardCount = 0
    private var lifecycleGeneration: UInt64 = 0

    public private(set) var tcpPort: UInt16?
    public private(set) var udpPort: UInt16?

    public init(profile: FaultRigProfile = .stable) {
        self.init(
            profile: profile,
            udpSender: { connection, data in try await connection.send(data) }
        )
    }

    package init(profile: FaultRigProfile = .stable, udpSender: @escaping UDPSender) {
        @Dependency(\.continuousClock) var continuousClock
        clock = AnyClock(continuousClock)
        self.udpSender = udpSender
        self.profile = profile
        sharedDecisions = UDPDecisionStream(profile: profile)
    }

    @discardableResult
    public func start(upstreamHost: String = "127.0.0.1", upstreamTCPPort: UInt16) async throws -> (tcp: UInt16, udp: UInt16) {
        stop()
        let generation = lifecycleGeneration
        guard let tcpPort = NWEndpoint.Port(rawValue: upstreamTCPPort) else {
            throw PartyNetTransportError.invalidRemoteEndpoint
        }
        self.upstreamHost = NWEndpoint.Host(upstreamHost)
        self.upstreamTCPPort = tcpPort
        do {
            let udpParameters = NWParametersBuilder.parameters { UDP() }
                .localEndpoint(.hostPort(host: "127.0.0.1", port: .any))
                .localOnly(true)
                .peerToPeerIncluded(false)
            let udpListener = try NetworkListener<UDP>(for: nil, using: udpParameters)
            downstreamUDPListener = udpListener
            let proxy = self
            listenerTasks.append(Task { [udpListener, proxy] in
                do {
                    try await udpListener.run { connection in
                        await proxy.acceptDatagramConnection(connection, generation: generation)
                    }
                } catch is CancellationError {
                } catch {
                    await proxy.listenerFailed(generation: generation)
                }
            })
            let boundUDP = try await waitForBoundPort(
                of: udpListener,
                clock: clock,
                operation: "starting fault-proxy UDP",
                validate: { try await proxy.requireCurrentLifecycle(generation) }
            )
            guard lifecycleGeneration == generation else { throw PartyNetTransportError.stopped }
            udpPort = boundUDP

            let tcpParameters = NWParametersBuilder.parameters { hostControlStack() }
                .localEndpoint(.hostPort(host: "127.0.0.1", port: .any))
                .localOnly(true)
                .peerToPeerIncluded(false)
            let tcpListener = try NetworkListener<HostControlProtocol>(for: nil, using: tcpParameters)
            downstreamTCPListener = tcpListener
            listenerTasks.append(Task { [tcpListener, proxy] in
                do {
                    try await tcpListener.run { connection in
                        await proxy.acceptControlConnection(connection, generation: generation)
                    }
                } catch is CancellationError {
                } catch {
                    await proxy.listenerFailed(generation: generation)
                }
            })
            let boundTCP = try await waitForBoundPort(
                of: tcpListener,
                clock: clock,
                operation: "starting fault-proxy TCP",
                validate: { try await proxy.requireCurrentLifecycle(generation) }
            )
            guard lifecycleGeneration == generation else { throw PartyNetTransportError.stopped }
            self.tcpPort = boundTCP
            return (boundTCP, boundUDP)
        } catch {
            if lifecycleGeneration == generation { stop() }
            throw error
        }
    }

    public func setProfile(_ profile: FaultRigProfile) {
        self.profile = profile
        sharedDecisions = UDPDecisionStream(profile: profile)
        for (token, session) in udpSessions {
            udpSessions[token]?.decisions = UDPSessionDecisions(profile: profile, controllerID: session.controllerID)
        }
        reorderQueues.removeAll()
    }

    /// Restores the default fault profile and clears cumulative counters while keeping the seed.
    /// Active TCP bridge, TCP handler, and UDP session counts still reflect live state.
    /// Datagrams already scheduled for delayed forwarding keep their deadlines.
    public func reset() {
        setProfile(FaultRigProfile(seed: profile.seed))
        let activeTCPHandlers = metrics.activeTCPHandlers
        metrics = FaultRigMetrics()
        metrics.activeTCPBridges = downstreamConnections.count
        metrics.activeTCPHandlers = activeTCPHandlers
        metrics.activeUDPSessions = udpSessions.count
    }

    public func currentProfile() -> FaultRigProfile { profile }

    public func currentMetrics() -> FaultRigMetrics { metrics }

    package func pendingUDPForwardCount() -> Int {
        udpForwardTasks.count + udpForwardQueues.values.reduce(0) { $0 + $1.count }
    }

    package func activeUDPForwardCount() -> Int { inFlightUDPForwardCount }

    public func connectedControllerIDs() -> Set<ControllerID> {
        Set(bridgeControllerIDs.values)
    }

    public func updateUpstream(host: String = "127.0.0.1", tcpPort: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: tcpPort) else {
            throw PartyNetTransportError.invalidRemoteEndpoint
        }
        upstreamHost = NWEndpoint.Host(host)
        upstreamTCPPort = port
        cancelAllUDPForwards()
        upstreamUDPConnections.removeAll()
        udpSessions.removeAll()
        reorderQueues.removeAll()
        metrics.activeUDPSessions = 0
    }

    public func noteHostRestart() {
        metrics.hostRestarts += 1
    }

    public func cutTCP(controllerID: ControllerID? = nil) async {
        metrics.tcpCuts += 1
        let bridgeIDs = if let controllerID {
            bridgeControllerIDs.compactMap { bridgeID, bridgedControllerID in
                bridgedControllerID == controllerID ? bridgeID : nil
            }
        } else {
            Array(Set(downstreamConnections.keys).union(controlHandlerTasks.keys))
        }
        let handlers = bridgeIDs.compactMap { controlHandlerTasks[$0] }
        for bridgeID in bridgeIDs {
            // Cancel both bridge directions without synthesizing `.leave`: a network cut must
            // exercise the host's disconnect grace period, not the explicit-leave path.
            removeBridge(bridgeID)
        }
        for handler in handlers { await handler.value }
    }

    public func stop() {
        lifecycleGeneration &+= 1
        listenerTasks.forEach { $0.cancel() }
        listenerTasks.removeAll()
        controlHandlerTasks.values.forEach { $0.cancel() }
        controlHandlerTasks.removeAll()
        udpHandlerTasks.values.forEach { $0.cancel() }
        udpHandlerTasks.removeAll()
        cancelAllUDPForwards()
        for bridgeID in Array(downstreamConnections.keys) { removeBridge(bridgeID) }
        downstreamTCPListener = nil
        downstreamUDPListener = nil
        downstreamConnections.removeAll()
        upstreamConnections.removeAll()
        bridgeControllerIDs.removeAll()
        bridgeTokens.removeAll()
        upstreamUDPConnections.removeAll()
        udpSessions.removeAll()
        reorderQueues.removeAll()
        metrics.activeTCPBridges = 0
        metrics.activeUDPSessions = 0
        tcpPort = nil
        udpPort = nil
    }

    private func listenerFailed(generation: UInt64) {
        guard lifecycleGeneration == generation else { return }
        // Listener state is observable through missing ports/failed client connections.
    }

    private func acceptControlConnection(
        _ downstream: HostControlConnection,
        generation: UInt64
    ) {
        guard lifecycleGeneration == generation else { return }
        let bridgeID = UUID()
        let proxy = self
        controlHandlerTasks[bridgeID] = Task { [downstream, proxy] in
            await proxy.receiveControl(
                on: downstream,
                bridgeID: bridgeID,
                generation: generation
            )
        }
    }

    private func receiveControl(
        on downstream: HostControlConnection,
        bridgeID: UUID,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, lifecycleGeneration == generation else { return }
        guard let upstreamHost, let upstreamTCPPort, let proxyUDPPort = udpPort else { return }
        metrics.activeTCPHandlers += 1
        defer {
            metrics.activeTCPHandlers -= 1
            controlHandlerTasks.removeValue(forKey: bridgeID)
            removeBridge(bridgeID, cancelHandler: false)
        }
        let upstream = ClientControlConnection(
            to: .hostPort(host: upstreamHost, port: upstreamTCPPort),
            using: .parameters { clientControlStack() }.peerToPeerIncluded(false)
        )
        downstreamConnections[bridgeID] = downstream
        upstreamConnections[bridgeID] = upstream
        metrics.tcpConnections += 1
        metrics.activeTCPBridges = downstreamConnections.count

        do {
            let first = try await withTimeout(
                PartyNetConstants.helloTimeout,
                clock: clock,
                operationName: "waiting for fault-proxy downstream hello"
            ) {
                try await downstream.receive().content
            }
            guard case let .hello(hello) = first else {
                try? await downstream.send(.rejected(.malformedHello))
                return
            }
            bridgeControllerIDs[bridgeID] = hello.controllerID
            try await upstream.send(.hello(hello))
            let response = try await withTimeout(
                PartyNetConstants.helloTimeout,
                clock: clock,
                operationName: "waiting for fault-proxy upstream welcome"
            ) {
                try await upstream.receive().content
            }
            guard lifecycleGeneration == generation,
                  downstreamConnections[bridgeID] != nil else { return }
            switch response {
            case let .welcome(welcome):
                let port = try requirePort(welcome.udpPort)
                if udpSessions[welcome.sessionToken] != nil { removeUDPSession(welcome.sessionToken) }
                bridgeTokens[bridgeID] = welcome.sessionToken
                udpSessions[welcome.sessionToken] = UDPSession(
                    bridgeID: bridgeID, controllerID: hello.controllerID, upstreamPort: port,
                    decisions: UDPSessionDecisions(profile: profile, controllerID: hello.controllerID)
                )
                metrics.activeUDPSessions = udpSessions.count
                let proxiedWelcome = Welcome(
                    player: welcome.player,
                    udpPort: proxyUDPPort,
                    sessionToken: welcome.sessionToken,
                    hostName: welcome.hostName,
                    hostInstanceID: welcome.hostInstanceID,
                    protocolVersion: welcome.protocolVersion
                )
                try await downstream.send(.welcome(proxiedWelcome))
            default:
                try await downstream.send(response)
                return
            }

            guard !Task.isCancelled, downstreamConnections[bridgeID] != nil else { return }
            await withCheckedContinuation { continuation in
                bridgeWaiters[bridgeID] = continuation
                let clientToHost = Task { [downstream] in
                    do {
                        for try await message in downstream.messages {
                            try await self.forwardToHost(message.content, bridgeID: bridgeID)
                            if case .leave = message.content { break }
                        }
                    } catch {}
                    self.bridgeDirectionEnded(bridgeID)
                }
                let hostToClient = Task { [upstream] in
                    do {
                        for try await message in upstream.messages {
                            try await self.forwardToClient(message.content, bridgeID: bridgeID)
                        }
                    } catch {}
                    self.bridgeDirectionEnded(bridgeID)
                }
                bridgeTasks[bridgeID] = [clientToHost, hostToClient]
            }
        } catch {
            // Either side closing is an expected fault-proxy lifecycle event.
        }
    }

    private func forwardToHost(_ message: ClientMessage, bridgeID: UUID) async throws {
        guard let upstream = upstreamConnections[bridgeID] else {
            throw PartyNetTransportError.stopped
        }
        try await upstream.send(message)
        metrics.tcpMessagesClientToHost += 1
    }

    private func forwardToClient(_ message: HostMessage, bridgeID: UUID) async throws {
        guard let downstream = downstreamConnections[bridgeID] else {
            throw PartyNetTransportError.stopped
        }
        try await downstream.send(message)
        metrics.tcpMessagesHostToClient += 1
    }

    private func bridgeDirectionEnded(_ bridgeID: UUID) {
        removeBridge(bridgeID)
    }

    private func removeBridge(_ bridgeID: UUID, cancelHandler: Bool = true) {
        if cancelHandler { controlHandlerTasks.removeValue(forKey: bridgeID)?.cancel() }
        bridgeTasks.removeValue(forKey: bridgeID)?.forEach { $0.cancel() }
        downstreamConnections.removeValue(forKey: bridgeID)
        upstreamConnections.removeValue(forKey: bridgeID)
        bridgeControllerIDs.removeValue(forKey: bridgeID)
        if let token = bridgeTokens.removeValue(forKey: bridgeID), udpSessions[token]?.bridgeID == bridgeID {
            removeUDPSession(token)
        }
        bridgeWaiters.removeValue(forKey: bridgeID)?.resume()
        metrics.activeTCPBridges = downstreamConnections.count
    }

    private func removeUDPSession(_ token: UInt64) {
        udpForwardTasks.removeValue(forKey: token)?.task.cancel()
        udpForwardQueues.removeValue(forKey: token)
        upstreamUDPConnections.removeValue(forKey: token)
        udpSessions.removeValue(forKey: token)
        reorderQueues.removeValue(forKey: token)
        metrics.activeUDPSessions = udpSessions.count
    }

    private func acceptDatagramConnection(
        _ connection: NetworkConnection<UDP>,
        generation: UInt64
    ) {
        guard lifecycleGeneration == generation else { return }
        let handlerID = UUID()
        let proxy = self
        udpHandlerTasks[handlerID] = Task { [connection, proxy] in
            await proxy.receiveDatagrams(
                on: connection,
                handlerID: handlerID,
                generation: generation
            )
        }
    }

    private func receiveDatagrams(
        on connection: NetworkConnection<UDP>,
        handlerID: UUID,
        generation: UInt64
    ) async {
        defer { udpHandlerTasks.removeValue(forKey: handlerID) }
        do {
            while !Task.isCancelled {
                let data = try await connection.receive().content
                guard !Task.isCancelled, lifecycleGeneration == generation else { return }
                acceptDatagram(data)
            }
        } catch {
            // Datagram flows are intentionally short-lived and lossy.
        }
    }

    private func acceptDatagram(_ data: Data) {
        metrics.udpReceived += 1
        guard let frame = InputFrame(data: data),
              let drop = udpSessions[frame.token]?.decisions.consumeDropDecision(shared: &sharedDecisions) else {
            metrics.udpRejected += 1
            return
        }
        if drop {
            metrics.udpDropped += 1
            return
        }

        let packet = BufferedDatagram(data: data, token: frame.token)
        guard profile.reorderWindow > 1 else {
            scheduleForward(packet)
            return
        }
        reorderQueues[frame.token, default: []].append(packet)
        guard reorderQueues[frame.token, default: []].count >= profile.reorderWindow else { return }
        let batch = Array(reorderQueues[frame.token, default: []].prefix(profile.reorderWindow))
        reorderQueues[frame.token]?.removeFirst(profile.reorderWindow)
        metrics.udpReordered += batch.count
        for item in batch.reversed() { scheduleForward(item) }
    }

    private func scheduleForward(_ packet: BufferedDatagram) {
        guard let delay = udpSessions[packet.token]?.decisions.nextDelayMilliseconds(shared: &sharedDecisions)
        else { return }
        if delay > 0 { metrics.udpDelayed += 1 }
        let scheduled = ScheduledDatagram(
            packet: packet,
            deadline: clock.now.advanced(by: .milliseconds(delay))
        )
        var queue = udpForwardQueues[packet.token, default: []]
        if queue.count >= Self.maximumQueuedForwardsPerToken {
            queue[queue.index(before: queue.endIndex)] = scheduled
            metrics.udpDropped += 1
        } else {
            queue.append(scheduled)
        }
        udpForwardQueues[packet.token] = queue
        guard udpForwardTasks[packet.token] == nil else { return }

        let workerID = UUID()
        let generation = lifecycleGeneration
        let clock = clock
        let proxy = self
        let task = Task { [clock, proxy] in
            await proxy.runForwardQueue(
                token: packet.token,
                workerID: workerID,
                generation: generation,
                clock: clock
            )
        }
        udpForwardTasks[packet.token] = UDPForwardWorker(id: workerID, task: task)
    }

    private func runForwardQueue(
        token: UInt64,
        workerID: UUID,
        generation: UInt64,
        clock: AnyClock<Duration>
    ) async {
        defer { finishForward(token: token, workerID: workerID) }
        while !Task.isCancelled, lifecycleGeneration == generation {
            guard var queue = udpForwardQueues[token], !queue.isEmpty else { return }
            let scheduled = queue.removeFirst()
            if queue.isEmpty {
                udpForwardQueues.removeValue(forKey: token)
            } else {
                udpForwardQueues[token] = queue
            }

            let remaining = clock.now.duration(to: scheduled.deadline)
            if remaining > .zero {
                do {
                    try await clock.sleep(for: remaining)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, lifecycleGeneration == generation else { return }
            await forward(scheduled.packet, generation: generation)
        }
    }

    private func finishForward(token: UInt64, workerID: UUID) {
        guard udpForwardTasks[token]?.id == workerID else { return }
        udpForwardTasks.removeValue(forKey: token)
        if udpForwardQueues[token]?.isEmpty == true {
            udpForwardQueues.removeValue(forKey: token)
        }
    }

    private func cancelAllUDPForwards() {
        udpForwardTasks.values.forEach { $0.task.cancel() }
        udpForwardTasks.removeAll()
        udpForwardQueues.removeAll()
    }

    private func forward(_ packet: BufferedDatagram, generation: UInt64) async {
        guard !Task.isCancelled, lifecycleGeneration == generation else { return }
        guard let upstreamHost, let port = udpSessions[packet.token]?.upstreamPort else {
            metrics.udpRejected += 1
            return
        }
        let connection: NetworkConnection<UDP>
        if let existing = upstreamUDPConnections[packet.token] {
            connection = existing
        } else {
            connection = NetworkConnection<UDP>(
                to: .hostPort(host: upstreamHost, port: port),
                using: .parameters { UDP() }.peerToPeerIncluded(false)
            )
            upstreamUDPConnections[packet.token] = connection
        }
        inFlightUDPForwardCount += 1
        defer { inFlightUDPForwardCount -= 1 }
        do {
            try await udpSender(connection, packet.data)
            guard lifecycleGeneration == generation else { return }
            metrics.udpForwarded += 1
        } catch {
            guard !Task.isCancelled, lifecycleGeneration == generation else { return }
            if upstreamUDPConnections[packet.token] === connection {
                upstreamUDPConnections.removeValue(forKey: packet.token)
            }
            metrics.udpRejected += 1
        }
    }

    private func requirePort(_ rawValue: UInt16) throws -> NWEndpoint.Port {
        guard let port = NWEndpoint.Port(rawValue: rawValue) else {
            throw PartyNetTransportError.invalidRemoteEndpoint
        }
        return port
    }

    private func requireCurrentLifecycle(_ generation: UInt64) throws {
        guard lifecycleGeneration == generation else { throw PartyNetTransportError.stopped }
    }

}
