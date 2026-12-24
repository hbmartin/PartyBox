import Dependencies
import Foundation
import Network
import OSLog

enum ClientTransportEvent: Sendable {
  case hosts([DiscoveredHost])
  case message(connectionID: UUID, HostMessage)
  case inputSent(connectionID: UUID, transport: InputTransportMode)
  case transportMode(connectionID: UUID, usesTCPFallback: Bool)
  case disconnected(connectionID: UUID, reason: String)
  case discoveryFailed(String)
}

enum InputTransportMode: Sendable {
  case udp
  case tcp
}

typealias ClientDatagramSender = @Sendable (NetworkConnection<UDP>, Data) async throws -> Void

typealias ClientControlSender = @Sendable (
  _ connection: ClientControlConnection,
  _ message: ClientMessage
) async throws -> Void

typealias ClientBrowserRunner = @Sendable (
  _ publish: @escaping @Sendable ([Bonjour.Endpoint]) async -> Void
) async throws -> Void

struct MissingBonjourServiceTypeError: Error, LocalizedError, Sendable {
  var errorDescription: String? { "No Bonjour service type is configured." }
}

private func bonjourBrowserRunner(serviceType: String?) -> ClientBrowserRunner {
  { publish in
    guard let serviceType else { throw MissingBonjourServiceTypeError() }
    let parameters = NWParameters.tcp
    parameters.includePeerToPeer = false
    let browser = NetworkBrowser(
      for: .bonjour(serviceType, includeTxtRecord: true), using: parameters)
    try await browser.run { endpoints in await publish(endpoints) }
  }
}

public enum PartyClientError: Error, LocalizedError, Sendable {
  case invalidAddress
  case incompatibleHost
  case rejected(RejectReason)
  case unexpectedHandshake

  public var errorDescription: String? {
    switch self {
    case .invalidAddress: "The host address is invalid."
    case .incompatibleHost: "This host uses an incompatible protocol version."
    case .rejected(let reason): reason.message
    case .unexpectedHandshake: "The host returned an unexpected handshake response."
    }
  }
}

struct PingWatchdog: Sendable {
  private(set) var oldestUnansweredAt: AnyClock<Duration>.Instant?
  private(set) var outstandingNonces: Set<UInt64> = []
  private var nonceOrder: [UInt64] = []
  private var sentAtByNonce: [UInt64: AnyClock<Duration>.Instant] = [:]

  mutating func record(nonce: UInt64, sentAt: AnyClock<Duration>.Instant) {
    guard outstandingNonces.insert(nonce).inserted else { return }
    nonceOrder.append(nonce)
    sentAtByNonce[nonce] = sentAt
    if nonceOrder.count == 1 { oldestUnansweredAt = sentAt }
  }

  @discardableResult
  mutating func acknowledge(nonce: UInt64) -> Bool {
    guard let acknowledgedIndex = nonceOrder.firstIndex(of: nonce) else { return false }
    for acknowledged in nonceOrder[...acknowledgedIndex] {
      outstandingNonces.remove(acknowledged)
      sentAtByNonce.removeValue(forKey: acknowledged)
    }
    nonceOrder.removeFirst(acknowledgedIndex + 1)
    oldestUnansweredAt = nonceOrder.first.flatMap { sentAtByNonce[$0] }
    return true
  }

  mutating func discard(nonce: UInt64) {
    guard let index = nonceOrder.firstIndex(of: nonce) else { return }
    outstandingNonces.remove(nonce)
    sentAtByNonce.removeValue(forKey: nonce)
    nonceOrder.remove(at: index)
    oldestUnansweredAt = nonceOrder.first.flatMap { sentAtByNonce[$0] }
  }

  func hasTimedOut(at now: AnyClock<Duration>.Instant, after timeout: Duration) -> Bool {
    oldestUnansweredAt.map { $0.duration(to: now) >= timeout } ?? false
  }
}

actor ClientTransport {
  nonisolated func eventStream(
    onOverflow: @escaping @Sendable () -> Void
  ) -> AsyncStream<ClientTransportEvent> {
    eventHub.stream(onOverflow: onOverflow)
  }

  private struct DesiredInput: Equatable, Sendable {
    var axisX: Float = 0
    var axisY: Float = 0
    var buttons: Buttons = []
    var orientation: OrientationQuaternion = .identity
    var flags: InputFlags = []
  }

  private struct Session: Sendable {
#if DEBUG
    var progress = InputSendProgress()
#endif
    let id: UUID
    let tcp: ClientControlConnection
    let udpEndpoint: NWEndpoint
    var udp: NetworkConnection<UDP>?
    let welcome: Welcome
    let startedAt: AnyClock<Duration>.Instant
    var desired = DesiredInput()
    var lastUDPSent: DesiredInput?
    var lastUDPSentAt: AnyClock<Duration>.Instant?
    var lastUDPAttemptAt: AnyClock<Duration>.Instant?
    var lastTCPSentAt: AnyClock<Duration>.Instant?
    var lastAcknowledgedAt: AnyClock<Duration>.Instant?
    var usesTCPFallback = false
    var minimumAcknowledgmentSequence: UInt32?
    var pingWatchdog = PingWatchdog()
    var probeNonce: UInt64?
    var sequence: UInt32 = 0
    var inputTask: Task<Void, Never>?
    var pingTask: Task<Void, Never>?
    var udpWrite: UDPWrite?

    func cancelTasks() {
      inputTask?.cancel()
      pingTask?.cancel()
      udpWrite?.task.cancel()
    }
  }

  private struct UDPWrite: Sendable {
    let sequence: UInt32
    let task: Task<Void, Never>
    /// Acknowledgment awaiting successful completion of this write.
    var acknowledgment: (sequence: UInt32, time: AnyClock<Duration>.Instant)?
  }

  private struct PendingHandshake: Sendable {
    let connection: ClientControlConnection
    let task: Task<HostMessage, Error>
  }

  private nonisolated let eventHub = EventHub<ClientTransportEvent>()
  private let logger = Logger(subsystem: "PartyNet", category: "ClientTransport")
  private let clock: AnyClock<Duration>
  private let datagramSender: ClientDatagramSender
  private let controlSender: ClientControlSender
  private let inputSendInterval: Duration
  private let handshakeResponseHook: (@Sendable (HostMessage) async -> Void)?
  private let runBrowser: ClientBrowserRunner
  private var browserTask: Task<Void, Never>?
  private(set) var browserGeneration: UUID?
  private var receiveTasks: [UUID: Task<Void, Never>] = [:]
  private var sessions: [UUID: Session] = [:]
  // Count cancelled sends across reconnects until their senders actually return.
  private(set) var outstandingUDPWrites = 0
  // Allow one active write and one retiring write.
  private let maximumOutstandingUDPWrites = 2
#if DEBUG
  func progress(for connectionID: UUID) -> InputSendProgress? { sessions[connectionID]?.progress }
#endif
  private var pendingHandshakes: [UUID: PendingHandshake] = [:]
  private var leaveTasks: [UUID: Task<Void, Never>] = [:]

  init(
    inputSendInterval: Duration = .milliseconds(16),
    bonjourServiceType: String? = nil,
    handshakeResponseHook: (@Sendable (HostMessage) async -> Void)? = nil,
    runBrowser: ClientBrowserRunner? = nil,
    datagramSender: @escaping ClientDatagramSender = { connection, bytes in
      try await connection.send(bytes)
    },
    controlSender: @escaping ClientControlSender = { connection, message in
      try await connection.send(message)
    }
  ) {
    @Dependency(\.continuousClock) var continuousClock
    clock = AnyClock(continuousClock)
    self.inputSendInterval = max(inputSendInterval, .milliseconds(1))
    self.handshakeResponseHook = handshakeResponseHook
    self.runBrowser = runBrowser ?? bonjourBrowserRunner(serviceType: bonjourServiceType)
    self.datagramSender = datagramSender
    self.controlSender = controlSender
  }

  deinit {
    browserTask?.cancel()
    pendingHandshakes.values.forEach { $0.task.cancel() }
    receiveTasks.values.forEach { $0.cancel() }
    leaveTasks.values.forEach { $0.cancel() }
    for session in sessions.values {
      session.cancelTasks()
    }
  }

  @discardableResult
  func startBrowsing() -> Task<Void, Never> {
    if let browserTask { return browserTask }
    let generation = UUID()
    browserGeneration = generation
    let task = Task { [runBrowser, weak self] in
      do {
        try await runBrowser { [weak self] endpoints in
          await self?.publish(endpoints, generation: generation)
        }
      } catch is CancellationError {
        // Expected on shutdown.
      } catch {
        await self?.publishDiscoveryFailure(error, generation: generation)
      }
      await self?.browserDidFinish(generation: generation)
    }
    browserTask = task
    return task
  }

  func restartBrowsing() {
    stopBrowsing()
    startBrowsing()
  }

  func connect(to host: DiscoveredHost, hello: Hello, attemptID: UUID) async throws -> (UUID, Welcome) {
    guard host.isCompatible else { throw PartyClientError.incompatibleHost }
    await cancelAllPendingHandshakes()
    disconnectAllSessions()
    let connection: ClientControlConnection
    switch host.target {
    case .bonjour(let endpoint):
      connection = NetworkConnection(
        to: endpoint,
        using: .parameters { clientControlStack() }.peerToPeerIncluded(false)
      )
    case .endpoint(let endpoint):
      connection = NetworkConnection(
        to: endpoint,
        using: .parameters { clientControlStack() }.peerToPeerIncluded(false)
      )
    }

    let connectionID = UUID()
    let clock = clock
    let controlSender = controlSender
    let handshakeTask = Task { [connection] in
      try await withTimeout(
        PartyNetConstants.helloTimeout,
        clock: clock,
        operationName: "connecting to the host"
      ) {
        try await controlSender(connection, .hello(hello))
      }
      return try await withTimeout(
        PartyNetConstants.helloTimeout,
        clock: clock,
        operationName: "waiting for host welcome"
      ) {
        try await connection.receive().content
      }
    }
    pendingHandshakes[attemptID] = PendingHandshake(connection: connection, task: handshakeTask)
    var receivedWelcome = false
    do {
      let response = try await handshakeTask.value
      if case .welcome = response { receivedWelcome = true }
      if let handshakeResponseHook { await handshakeResponseHook(response) }
      guard pendingHandshakes[attemptID] != nil else { throw CancellationError() }
      let welcome: Welcome
      switch response {
      case .welcome(let value):
        welcome = value
      case .rejected(let reason): throw PartyClientError.rejected(reason)
      default: throw PartyClientError.unexpectedHandshake
      }
      guard welcome.protocolVersion == PartyNetConstants.protocolVersion else {
        throw PartyClientError.incompatibleHost
      }

      guard welcome.udpPort != 0,
        let remote = connection.currentPath?.remoteEndpoint ?? connection.remoteEndpoint,
        case .hostPort(let hostAddress, _) = remote,
        let udpPort = NWEndpoint.Port(rawValue: welcome.udpPort)
      else {
        throw PartyNetTransportError.invalidRemoteEndpoint
      }
      var session = Session(
        id: connectionID,
        tcp: connection,
        udpEndpoint: .hostPort(host: hostAddress, port: udpPort),
        welcome: welcome,
        startedAt: clock.now
      )
      let inputSendInterval = inputSendInterval
      session.inputTask = Task { [clock, weak self] in
        while !Task.isCancelled {
          do { try await clock.sleep(for: inputSendInterval) } catch { return }
          guard await self?.runInputIteration(connectionID: connectionID) == true else { return }
        }
      }
      session.pingTask = Task { [clock, weak self] in
        while !Task.isCancelled {
          do { try await clock.sleep(for: PartyNetConstants.pingInterval) } catch { return }
          guard await self?.runPingIteration(connectionID: connectionID) == true else { return }
        }
      }
      sessions[connectionID] = session
      receiveTasks[connectionID] = Task { [connection, weak self] in
        do {
          for try await message in connection.messages {
            await self?.receiveMessage(message.content, connectionID: connectionID)
          }
          await self?.endSession(
            connectionID,
            reason: "The host closed the connection."
          )
        } catch is CancellationError {
          // Explicit disconnect or replacement.
        } catch {
          await self?.endSession(connectionID, reason: error.localizedDescription)
        }
      }
      pendingHandshakes.removeValue(forKey: attemptID)
      return (connectionID, welcome)
    } catch {
      if receivedWelcome {
        try? await sendControl(
          .leave,
          over: connection,
          operation: "leaving after an unsuccessful connection"
        )
      }
      pendingHandshakes.removeValue(forKey: attemptID)
      handshakeTask.cancel()
      throw error
    }
  }

  func cancelConnectionAttempt(_ attemptID: UUID) async {
    guard let pending = pendingHandshakes.removeValue(forKey: attemptID) else { return }
    pending.task.cancel()
    _ = try? await pending.task.value
  }

  func send(_ message: ClientMessage, connectionID: UUID) async throws {
    guard let session = sessions[connectionID] else { throw PartyNetTransportError.stopped }
    if case .ping(let nonce) = message, var latest = sessions[connectionID] {
      latest.probeNonce = nonce
      sessions[connectionID] = latest
    }
    do {
      try await sendControl(
        message,
        over: session.tcp,
        operation: "sending a client message"
      )
    } catch {
      if case .ping(let nonce) = message, var latest = sessions[connectionID] {
        if latest.probeNonce == nonce { latest.probeNonce = nil }
        sessions[connectionID] = latest
      }
      handleControlWriteFailure(error, connectionID: connectionID)
      throw error
    }
  }

  func setInput(
    axisX: Float,
    axisY: Float,
    buttons: Buttons,
    orientation: OrientationQuaternion,
    flags: InputFlags,
    connectionID: UUID
  ) {
    guard var session = sessions[connectionID] else { return }
    session.desired = DesiredInput(
      axisX: axisX.isFinite ? min(max(axisX, -1), 1) : 0,
      axisY: axisY.isFinite ? min(max(axisY, -1), 1) : 0,
      buttons: buttons,
      orientation: orientation,
      flags: flags
    )
    sessions[connectionID] = session
  }

  func usesTCPFallbackForTesting(connectionID: UUID) -> Bool? {
    sessions[connectionID]?.usesTCPFallback
  }

  func inputSequenceForTesting(connectionID: UUID) -> UInt32? {
    sessions[connectionID]?.sequence
  }

  func explicitProbeNonceForTesting(connectionID: UUID) -> UInt64? {
    sessions[connectionID]?.probeNonce
  }

  func disconnect(connectionID: UUID, sendLeave: Bool = true) async {
    guard let departure = detachSessionForLeave(connectionID) else { return }
    if sendLeave {
      scheduleLeave(
        over: departure.connection,
        receiveTask: departure.receiveTask,
        operation: "leaving the host"
      )
    } else {
      departure.receiveTask?.cancel()
    }
  }

  func stop(awaitingPendingLeaves: Bool = false) async {
    stopBrowsing()
    pendingHandshakes.values.forEach { $0.task.cancel() }
    pendingHandshakes.removeAll()
    if awaitingPendingLeaves {
      disconnectAllSessions()
      let pendingLeaves = Array(leaveTasks.values)
      for task in pendingLeaves { await task.value }
    }
    leaveTasks.values.forEach { $0.cancel() }
    leaveTasks.removeAll()
    receiveTasks.values.forEach { $0.cancel() }
    receiveTasks.removeAll()
    for session in sessions.values {
      session.cancelTasks()
    }
    sessions.removeAll()
    eventHub.finish()
  }

  private func publish(_ endpoints: [Bonjour.Endpoint], generation: UUID) {
    guard browserGeneration == generation else { return }
    let hosts = endpoints.map(DiscoveredHost.init(endpoint:)).sorted {
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
    eventHub.yield(.hosts(hosts))
  }

  private func publishDiscoveryFailure(_ error: any Error, generation: UUID) {
    guard browserGeneration == generation else { return }
    eventHub.yield(.discoveryFailed("Discovery failed: \(error.localizedDescription)"))
  }

  private func browserDidFinish(generation: UUID) {
    guard browserGeneration == generation else { return }
    browserTask = nil
    browserGeneration = nil
  }

  private func disconnectAllSessions() {
    let departures = Array(sessions.keys).compactMap(detachSessionForLeave)
    for departure in departures {
      scheduleLeave(
        over: departure.connection,
        receiveTask: departure.receiveTask,
        operation: "leaving a previous host"
      )
    }
  }

  private func cancelAllPendingHandshakes() async {
    let pending = Array(pendingHandshakes.values)
    pendingHandshakes.removeAll()
    for handshake in pending { handshake.task.cancel() }
    for handshake in pending { _ = try? await handshake.task.value }
  }

  private func stopBrowsing() {
    browserTask?.cancel()
    browserTask = nil
    browserGeneration = nil
  }

  private func receiveMessage(_ message: HostMessage, connectionID: UUID) {
    if case .inputAck(let sequence) = message {
      acknowledgeUDP(sequence: sequence, connectionID: connectionID)
      return
    }
    if case .pingResponse(let nonce) = message {
      guard var session = sessions[connectionID] else { return }
      let acknowledgedPeriodicPing = session.pingWatchdog.acknowledge(nonce: nonce)
      let acknowledgedProbe = session.probeNonce == nonce
      if acknowledgedProbe { session.probeNonce = nil }
      guard acknowledgedPeriodicPing || acknowledgedProbe else { return }
      sessions[connectionID] = session
    }
    eventHub.yield(.message(connectionID: connectionID, message))
  }

  private func runInputIteration(connectionID: UUID) async -> Bool {
#if DEBUG
    sessions[connectionID]?.progress.iterations &+= 1
#endif
    guard let session = sessions[connectionID] else { return false }
    let now = clock.now
    let acknowledgmentIsFresh =
      session.lastAcknowledgedAt.map {
        $0.duration(to: now) < PartyNetConstants.udpReadyTimeout
      } ?? false
    let awaitingInitialAcknowledgment =
      session.lastAcknowledgedAt == nil
      && session.startedAt.duration(to: now) < PartyNetConstants.udpReadyTimeout
    // Hung sends, possibly from an earlier session, can leave no slot for a datagram.
    // Waiting for the acknowledgment deadline would then send no input at all.
    let udpIsBlocked =
      session.udpWrite == nil && outstandingUDPWrites >= maximumOutstandingUDPWrites
    // Once in fallback, only a new acknowledgment restores UDP.
    let shouldFallback =
      session.usesTCPFallback || udpIsBlocked
      || (!acknowledgmentIsFresh && !awaitingInitialAcknowledgment)

    if shouldFallback, !session.usesTCPFallback {
      if var latest = sessions[connectionID] {
        latest.usesTCPFallback = true
        latest.minimumAcknowledgmentSequence = latest.sequence
        sessions[connectionID] = latest
      }
      eventHub.yield(.transportMode(connectionID: connectionID, usesTCPFallback: true))
    }

    let udpRefreshDue =
      (shouldFallback ? session.lastUDPAttemptAt : session.lastUDPSentAt).map {
        $0.duration(to: now) >= PartyNetConstants.inputRefreshInterval
      } ?? true
    let udpChanged = session.desired != session.lastUDPSent
    if (!shouldFallback && (udpChanged || udpRefreshDue)) || (shouldFallback && udpRefreshDue) {
      scheduleUDPInput(connectionID: connectionID, now: now)
    }

    guard shouldFallback else { return true }
    let tcpRateReady =
      session.lastTCPSentAt.map {
        $0.duration(to: now) >= PartyNetConstants.tcpFallbackInterval
      } ?? true
    if tcpRateReady {
      return await sendTCPInput(connectionID: connectionID, now: now)
    }
    return true
  }

  private func scheduleUDPInput(connectionID: UUID, now: AnyClock<Duration>.Instant) {
    guard var session = sessions[connectionID] else { return }
    if let write = session.udpWrite {
      guard let started = session.lastUDPAttemptAt,
        started.duration(to: now) >= PartyNetConstants.udpReadyTimeout
      else { return }

      // A send can ignore cancellation. Fence its completion and acknowledgment, then
      // probe on a fresh socket without waiting for the stalled one to unwind.
      write.task.cancel()
      session.udpWrite = nil
      session.udp = nil
      session.minimumAcknowledgmentSequence = session.sequence
      sessions[connectionID] = session
    }
    // If every slot is stalled, TCP carries input and the next eligible tick can retry
    // as soon as one becomes available.
    guard outstandingUDPWrites < maximumOutstandingUDPWrites else { return }
    let udp = session.udp ?? NetworkConnection<UDP>(
      to: session.udpEndpoint,
      using: .parameters { UDP() }.peerToPeerIncluded(false)
    )
    session.udp = udp
    outstandingUDPWrites += 1
    let frame = makeInputFrame(from: session)
#if DEBUG
    session.progress.attempts &+= 1
#endif
    // Reserve the sequence before either a loopback acknowledgment or a TCP write can run.
    session.sequence &+= 1
    session.lastUDPAttemptAt = now
    let task = Task { [weak self, datagramSender, desired = session.desired] in
      let sent: DesiredInput?
      do {
        try Task.checkCancellation()
        try await datagramSender(udp, frame.encode())
        sent = desired
      } catch {
        sent = nil
      }
      await self?.finishUDPInput(connectionID: connectionID, udp: udp, sent: sent, attemptedAt: now)
    }
    session.udpWrite = UDPWrite(sequence: frame.sequence, task: task)
    sessions[connectionID] = session
  }

  private func finishUDPInput(
    connectionID: UUID, udp: NetworkConnection<UDP>, sent: DesiredInput?, attemptedAt: AnyClock<Duration>.Instant
  ) {
    outstandingUDPWrites -= 1
    guard var session = sessions[connectionID], session.udp === udp else { return }
    let write = session.udpWrite
    session.udpWrite = nil
    guard let sent else {
#if DEBUG
      session.progress.errors &+= 1
#endif
      if session.usesTCPFallback { session.minimumAcknowledgmentSequence = session.sequence }
      sessions[connectionID] = session
      return
    }
#if DEBUG
    session.progress.completed &+= 1
#endif
    session.lastUDPSent = sent
    session.lastUDPSentAt = attemptedAt
    sessions[connectionID] = session
    eventHub.yield(.inputSent(connectionID: connectionID, transport: .udp))
    // The send can outlast its acknowledgment, and an expired one must not end fallback.
    if let acknowledgment = write?.acknowledgment,
      acknowledgment.time.duration(to: clock.now) < PartyNetConstants.udpReadyTimeout
    {
      confirmUDP(sequence: acknowledgment.sequence, at: acknowledgment.time, connectionID: connectionID)
    }
  }

  private func sendTCPInput(connectionID: UUID, now: AnyClock<Duration>.Instant) async -> Bool {
    guard var session = sessions[connectionID] else { return false }
    let frame = makeInputFrame(from: session)
#if DEBUG
    session.progress.attempts &+= 1
#endif
    session.sequence &+= 1
    sessions[connectionID] = session
    do {
      try await sendControl(
        .input(frame),
        over: session.tcp,
        operation: "sending controller input over TCP"
      )
      guard var latest = sessions[connectionID] else { return true }
#if DEBUG
      latest.progress.completed &+= 1
#endif
      latest.lastTCPSentAt = now
      sessions[connectionID] = latest
      eventHub.yield(.inputSent(connectionID: connectionID, transport: .tcp))
      return true
    } catch {
#if DEBUG
      sessions[connectionID]?.progress.errors &+= 1
#endif
      return handleControlWriteFailure(error, connectionID: connectionID)
    }
  }

  private func makeInputFrame(from session: Session) -> InputFrame {
    InputFrame(
      token: session.welcome.sessionToken,
      sequence: session.sequence,
      clientTimeMs: UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000),
      axisX: session.desired.axisX,
      axisY: session.desired.axisY,
      buttons: session.desired.buttons,
      orientation: session.desired.orientation,
      flags: session.desired.flags
    )
  }

  func acknowledgeUDP(sequence: UInt32, connectionID: UUID) {
    guard var session = sessions[connectionID] else { return }
    let nextSequence = session.sequence
    let distanceFromAcknowledged = nextSequence &- sequence
    guard distanceFromAcknowledged > 0,
      distanceFromAcknowledged < (UInt32.max / 2) + 1
    else { return }
    if let write = session.udpWrite, write.sequence == sequence || session.usesTCPFallback {
      // Even an older probe's ACK must wait for the active writer to unblock. Keep
      // the newest sequence so a reordered ACK can't replace a valid recovery.
      if let pending = write.acknowledgment,
        sequence &- pending.sequence >= (UInt32.max / 2) + 1
      { return }
      session.udpWrite?.acknowledgment = (sequence, clock.now)
      sessions[connectionID] = session
      return
    }
    confirmUDP(sequence: sequence, at: clock.now, connectionID: connectionID)
  }

  private func confirmUDP(
    sequence: UInt32, at acknowledgedAt: AnyClock<Duration>.Instant, connectionID: UUID
  ) {
    guard var session = sessions[connectionID] else { return }
    // Fallback can advance the floor between receiving an acknowledgment and finishing the send.
    if let floor = session.minimumAcknowledgmentSequence {
      let distanceFromFloor = sequence &- floor
      guard distanceFromFloor < (UInt32.max / 2) + 1 else { return }
    }
    session.lastAcknowledgedAt = acknowledgedAt
    let wasUsingFallback = session.usesTCPFallback
    session.usesTCPFallback = false
    session.minimumAcknowledgmentSequence = sequence &+ 1
    sessions[connectionID] = session
    if wasUsingFallback {
      eventHub.yield(.transportMode(connectionID: connectionID, usesTCPFallback: false))
    }
  }

  private func runPingIteration(connectionID: UUID) async -> Bool {
    guard let session = sessions[connectionID] else { return false }
    let now = clock.now
    if session.pingWatchdog.hasTimedOut(at: now, after: PartyNetConstants.pingTimeout) {
      endSession(connectionID, reason: "The host stopped responding.")
      return false
    }
    let value = DispatchTime.now().uptimeNanoseconds
    if var latest = sessions[connectionID] {
      latest.pingWatchdog.record(nonce: value, sentAt: now)
      sessions[connectionID] = latest
    }
    do {
      try await sendControl(
        .ping(value),
        over: session.tcp,
        operation: "pinging the host"
      )
      return true
    } catch {
      if var latest = sessions[connectionID] {
        latest.pingWatchdog.discard(nonce: value)
        sessions[connectionID] = latest
      }
      return handleControlWriteFailure(error, connectionID: connectionID)
    }
  }

  private func endSession(_ connectionID: UUID, reason: String) {
    guard sessions[connectionID] != nil else { return }
    removeSession(connectionID)
    logger.debug("Client session ended: \(reason)")
    eventHub.yield(.disconnected(connectionID: connectionID, reason: reason))
  }

  private func removeSession(_ connectionID: UUID) {
    guard let session = sessions.removeValue(forKey: connectionID) else { return }
    session.cancelTasks()
    receiveTasks.removeValue(forKey: connectionID)?.cancel()
  }

  private func detachSessionForLeave(
    _ connectionID: UUID
  ) -> (connection: ClientControlConnection, receiveTask: Task<Void, Never>?)? {
    guard let session = sessions.removeValue(forKey: connectionID) else { return nil }
    session.cancelTasks()
    return (session.tcp, receiveTasks.removeValue(forKey: connectionID))
  }

  @discardableResult
  private func handleControlWriteFailure(_ error: any Error, connectionID: UUID) -> Bool {
    guard isTerminalControlWriteError(error) else { return sessions[connectionID] != nil }
    endSession(connectionID, reason: error.localizedDescription)
    return false
  }

  private func scheduleLeave(
    over connection: ClientControlConnection,
    receiveTask: Task<Void, Never>?,
    operation: String
  ) {
    let taskID = UUID()
    leaveTasks[taskID] = Task { [weak self, receiveTask] in
      guard let self else {
        receiveTask?.cancel()
        return
      }
      _ = try? await self.sendControl(.leave, over: connection, operation: operation)
      receiveTask?.cancel()
      await self.finishLeaveTask(taskID)
    }
  }

  private func finishLeaveTask(_ taskID: UUID) {
    leaveTasks.removeValue(forKey: taskID)
  }

  private nonisolated func sendControl(
    _ message: ClientMessage,
    over connection: ClientControlConnection,
    operation: String
  ) async throws {
    let controlSender = controlSender
    try await withTimeout(
      PartyNetConstants.helloTimeout,
      clock: clock,
      operationName: operation
    ) {
      try await controlSender(connection, message)
    }
  }

  func simulateEventOverflowForTesting() {
    eventHub.simulateOverflowForTesting()
  }
}

#if DEBUG
/// Per-connection progress for loopback tests. Excludes names, endpoints and input contents.
public struct InputSendProgress: Equatable, Sendable {
  public internal(set) var iterations: UInt64 = 0
  public internal(set) var attempts: UInt64 = 0
  public internal(set) var completed: UInt64 = 0
  public internal(set) var errors: UInt64 = 0
}
#endif
