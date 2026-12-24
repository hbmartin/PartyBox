import Dependencies
import DependenciesTestSupport
import Foundation
import Network
import Testing

@testable import PartyNet

extension NetworkIntegrationTests {
  /// Hosted CI runs this suite but skips the other network integration suites. Keep it to tests
  /// that control policy time or do not depend on it. Real time may only bound loopback delivery.
  @Suite("Controlled transport", .serialized, .dependency(\.continuousClock, ContinuousClock()))
  @MainActor
  struct ControlledTransportTests {
    private actor StalledDatagrams {
      private let honorsCancellation: Bool
      private var pending: [UInt32: CheckedContinuation<Void, Never>] = [:]
      private var open = false
      private(set) var sockets: [UInt32: ObjectIdentifier] = [:]
      private(set) var cancelled: Set<UInt32> = []

      init(honorsCancellation: Bool = false) {
        self.honorsCancellation = honorsCancellation
      }

      func hold(_ sequence: UInt32) async {
        guard !open else { return }
        await withCheckedContinuation { pending[sequence] = $0 }
      }

      func isHolding(_ sequence: UInt32) -> Bool { pending[sequence] != nil }

      func send(_ connection: NetworkConnection<UDP>, _ data: Data) async throws {
        let frame = try #require(InputFrame(data: data))
        sockets[frame.sequence] = ObjectIdentifier(connection)
        guard !open else { return }
        // By default, model a sender that reports success even after cancellation.
        await withTaskCancellationHandler {
          await hold(frame.sequence)
        } onCancel: { [honorsCancellation] in
          if honorsCancellation { Task { await self.release(frame.sequence) } }
        }
        if Task.isCancelled { cancelled.insert(frame.sequence) }
        if honorsCancellation { try Task.checkCancellation() }
      }

      func release(_ sequence: UInt32) {
        pending.removeValue(forKey: sequence)?.resume()
      }

      func releaseAll() {
        open = true
        for continuation in pending.values { continuation.resume() }
        pending.removeAll()
      }
    }

    @Test func clientControlWriteTimesOutAndRetiresTheSession() async throws {
      let clock = ManualTestClock()
      try await withWelcomedTransport(
        displayName: "Timeout Tester", clock: clock,
        controlSender: { connection, message in
          if case .application = message {
            try await clock.sleep(for: .seconds(30))
            return
          }
          try await connection.send(message)
        }
      ) { transport, connectionID in
        let sendTask = Task {
          try await transport.send(.application(Data([1])), connectionID: connectionID)
        }
        defer { sendTask.cancel() }
        let timeout = clock.now.advanced(by: PartyNetConstants.helloTimeout)
        try await clock.waitForSleep(until: clock.now.advanced(by: .seconds(30)))
        try await clock.waitForSleep(until: timeout)
        clock.advance(to: timeout)

        await #expect(throws: PartyNetTransportError.self) {
          try await sendTask.value
        }
        // A live session would send this immediately, so a regression cannot park the test.
        await #expect(throws: PartyNetTransportError.self) {
          try await transport.send(.rename("After timeout"), connectionID: connectionID)
        }
      }
    }

    @Test func nonterminalPingWriteErrorDoesNotRetireTheSession() async throws {
      let clock = ManualTestClock()
      let failedPing = WriteProbe()
      try await withWelcomedTransport(
        displayName: "Encoding Tester", clock: clock,
        controlSender: { connection, message in
          if case .ping = message {
            await failedPing.markStarted()
            throw EncodingError.invalidValue(
              message,
              .init(codingPath: [], debugDescription: "Injected encoding failure")
            )
          }
          try await connection.send(message)
        }
      ) { transport, connectionID in
        for attempt in 1...2 {
          let nextPing = clock.now.advanced(by: PartyNetConstants.pingInterval)
          try await clock.waitForSleep(until: nextPing)
          clock.advance(to: nextPing)
          try await waitUntilAsync { await failedPing.count == attempt }
        }
        try await transport.send(.application(Data([1])), connectionID: connectionID)
      }
    }

    @Test func stalledDatagramDoesNotPreventTCPFallback() async throws {
      let clock = ManualTestClock()
      let gate = NthCallGate(blockedCall: 1)
      let datagrams = WriteProbe()
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withWelcomedTransport(
        displayName: "Blocked Datagram", clock: clock, inputSendInterval: interval,
        datagramSender: { _, _ in
          await datagrams.markStarted()
          await gate.pauseIfNeeded()
          try Task.checkCancellation()
        },
        controlSender: { connection, message in
          if case .input(let frame) = message {
            let count = await fallback.markStartedAndReturnCount()
            #expect(frame.axisX == (count == 1 ? 0.75 : -0.5))
            #expect(frame.sequence == UInt32(count))
          }
          try await connection.send(message)
        }
      ) { transport, connectionID in
        let start = clock.now
        // A late first tick leaves room for two TCP writes before the send itself expires.
        let first = start.advanced(by: .milliseconds(250))
        try await clock.waitForSleep(until: start.advanced(by: interval))
        clock.advance(to: first)
        try await waitUntilAsync { await gate.isBlocking }
        await transport.setInput(
          axisX: 0.75, axisY: 0, buttons: [], orientation: .identity, flags: [], connectionID: connectionID
        )
        #expect(await fallback.count == 0)
        try await clock.waitForSleep(until: first.advanced(by: interval))
        clock.advance(to: start.advanced(by: PartyNetConstants.udpReadyTimeout))
        try await waitUntilAsync { await fallback.count == 1 }

        await transport.setInput(
          axisX: -0.5, axisY: 0, buttons: [], orientation: .identity, flags: [], connectionID: connectionID
        )
        try await clock.waitForSleep(until: clock.now.advanced(by: interval))
        clock.advance(to: clock.now.advanced(by: PartyNetConstants.inputRefreshInterval))
        try await waitUntilAsync { await fallback.count == 2 }
        #expect(await datagrams.count == 1)
        #expect(await gate.isBlocking)
        await transport.disconnect(connectionID: connectionID, sendLeave: false)
        try await waitUntilAsync { !(await gate.isBlocking) }
      }
    }

    @Test func stalledDatagramsAllowBoundedRecoveryWithoutWaitingForCancellation() async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams()
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Stalled Probes", clock: clock, inputSendInterval: interval,
          datagramSender: { try await datagrams.send($0, $1) },
          controlSender: { connection, message in
            if case .input = message { await fallback.markStarted() }
            try await connection.send(message)
          }
        ) { transport, connectionID in
          let start = clock.now
          func tick(_ milliseconds: Int) async throws {
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
            clock.advance(to: start.advanced(by: .milliseconds(milliseconds)))
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          }

          try await tick(16)
          try await waitUntilAsync { await datagrams.sockets[0] != nil }
          try await tick(1000)
          #expect(await fallback.count == 1)
          try await tick(1016)
          try await waitUntilAsync { await datagrams.sockets[2] != nil }
          let sockets = await datagrams.sockets
          #expect(sockets[0] != sockets[2])
          #expect(await transport.outstandingUDPWrites == 2)

          // Only the new probe can restore UDP while the original sender is still blocked.
          await transport.acknowledgeUDP(sequence: 0, connectionID: connectionID)
          try await tick(1040)
          #expect(await fallback.count == 2)
          await datagrams.release(2)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 1 }
          await transport.acknowledgeUDP(sequence: 2, connectionID: connectionID)
          try await tick(1088)
          #expect(await fallback.count == 2)

          // Stall a second send. A late acknowledgment must not extend UDP readiness.
          try await tick(1216)
          try await waitUntilAsync { await datagrams.sockets[4] != nil }
          await transport.acknowledgeUDP(sequence: 0, connectionID: connectionID)
          try await tick(2040)
          #expect(await fallback.count == 3)
          try await tick(2216)
          try await tick(3216)
          #expect(await fallback.count == 5)
          #expect(await transport.outstandingUDPWrites == 2)
          #expect(await transport.inputSequenceForTesting(connectionID: connectionID) == 8)

          // Free one slot. The first sender's late success must not clear its successor.
          await datagrams.release(4)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 1 }
          try await tick(3416)
          try await waitUntilAsync { await datagrams.sockets[8] != nil }
          await datagrams.release(0)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 1 }
          try await tick(3616)
          #expect(await fallback.count == 7)
          #expect(await transport.inputSequenceForTesting(connectionID: connectionID) == 11)
          #expect(await datagrams.cancelled == [0, 4])

          await transport.disconnect(connectionID: connectionID, sendLeave: false)
          await datagrams.release(8)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }
          #expect(await datagrams.cancelled == [0, 4, 8])
          #expect(await transport.inputSequenceForTesting(connectionID: connectionID) == nil)
        }
      } cleanup: {
        await datagrams.releaseAll()
      }
    }

    @Test func newSessionUsesTCPAtOnceWhileEarlierSendsHoldBothUDPSlots() async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams()
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Full Slots", clock: clock, inputSendInterval: interval,
          datagramSender: { try await datagrams.send($0, $1) },
          controlSender: { connection, message in
            if case .input = message { await fallback.markStarted() }
            try await connection.send(message)
          }
        ) { transport, firstID in
          func tick(_ milliseconds: Int) async throws {
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
            clock.advance(to: clock.now.advanced(by: .milliseconds(milliseconds)))
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          }

          // The first session leaves datagrams 0 and 2 in sends that ignore cancellation.
          try await tick(16)
          try await waitUntilAsync { await datagrams.sockets[0] != nil }
          try await tick(984)
          try await tick(16)
          try await waitUntilAsync { await datagrams.sockets[2] != nil }
          await transport.disconnect(connectionID: firstID, sendLeave: false)
          #expect(await transport.outstandingUDPWrites == 2)
          let earlier = await fallback.count

          // Move the clock so the old session's sleep cannot be mistaken for the new one's.
          clock.advance(to: clock.now.advanced(by: .milliseconds(1)))
          try await withWelcomingServer { target in
            let connectionID = try await welcome(transport, to: target, displayName: "Full Slots")
            try await tick(16)
            #expect(await fallback.count == earlier + 1)
            #expect(await transport.inputSequenceForTesting(connectionID: connectionID) == 1)

            // A free slot starts a probe. TCP continues until that probe returns and is acknowledged.
            await datagrams.release(0)
            try await waitUntilAsync { await transport.outstandingUDPWrites == 1 }
            try await tick(48)
            try await waitUntilAsync { await datagrams.sockets[1] != nil }
            #expect(await fallback.count == earlier + 2)
            await datagrams.release(1)
            try await waitUntilAsync { await transport.outstandingUDPWrites == 1 }
            try await tick(48)
            #expect(await fallback.count == earlier + 3)
            await transport.acknowledgeUDP(sequence: 1, connectionID: connectionID)
            try await tick(48)
            #expect(await fallback.count == earlier + 3)
          }
        }
      } cleanup: {
        await datagrams.releaseAll()
      }
    }

    @Test(arguments: [false, true])
    func acknowledgedDatagramWhoseSendNeverReturnsSettlesIntoTCP(honorsCancellation: Bool) async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams(honorsCancellation: honorsCancellation)
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Acknowledged Stall", clock: clock, inputSendInterval: interval,
          datagramSender: { try await datagrams.send($0, $1) },
          controlSender: { connection, message in
            if case .input = message { await fallback.markStarted() }
            try await connection.send(message)
          }
        ) { transport, connectionID in
          var acknowledged: Set<UInt32> = []
          func tick(_ count: Int) async throws {
            for _ in 0..<count {
              try await clock.waitForSleep(until: clock.now.advanced(by: interval))
              clock.advance(to: clock.now.advanced(by: interval))
              try await clock.waitForSleep(until: clock.now.advanced(by: interval))
              // Every reserved sequence that did not go over TCP must reach the datagram sender.
              let reserved = try #require(await transport.inputSequenceForTesting(connectionID: connectionID))
              let datagramCount = Int(reserved) - (await fallback.count)
              try await waitUntilAsync { await datagrams.sockets.count == datagramCount }
              for sequence in await datagrams.sockets.keys where acknowledged.insert(sequence).inserted {
                await transport.acknowledgeUDP(sequence: sequence, connectionID: connectionID)
              }
            }
          }

          // The host acknowledges every datagram at once, but no send returns.
          try await tick(62)
          #expect(await fallback.count == 0)
          // Two seconds at the 33 ms fallback interval is one TCP write every third tick.
          try await tick(126)
          #expect(await fallback.count == 42)

          // Sends that return again restore UDP.
          await datagrams.releaseAll()
          try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }
          try await tick(14)
          let restored = await fallback.count
          try await tick(14)
          #expect(await fallback.count == restored)
        }
      } cleanup: {
        await datagrams.releaseAll()
      }
    }

    @Test(arguments: [false, true])
    func olderAcknowledgmentWaitsForTheCurrentProbe(failProbe: Bool) async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams()
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Probe", clock: clock, inputSendInterval: interval,
          datagramSender: { connection, data in
            try await datagrams.send(connection, data)
            if failProbe, InputFrame(data: data)?.sequence == 3 { throw CancellationError() }
          },
          controlSender: { connection, message in
            if case .input = message { await fallback.markStarted() }
            try await connection.send(message)
          }
        ) { transport, connectionID in
          let start = clock.now
          func tick(_ milliseconds: Int) async throws {
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
            clock.advance(to: start.advanced(by: .milliseconds(milliseconds)))
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          }
          for (sequence, time) in [(UInt32(0), 16), (1, 1016)] {
            try await tick(time)
            try await waitUntilAsync { await datagrams.isHolding(sequence) }
            await datagrams.release(sequence)
            try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }
          }
          try await tick(1216)
          try await waitUntilAsync { await datagrams.isHolding(3) }
          await transport.acknowledgeUDP(sequence: 1, connectionID: connectionID)
          await transport.setInput(
            axisX: 1, axisY: 0, buttons: [], orientation: .identity, flags: [], connectionID: connectionID
          )
          let count = await fallback.count
          for step in 1...10 { try await tick(1216 + 90 * step) }
          #expect(await fallback.count == count + 10)
          await datagrams.release(3)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }
          if failProbe {
            await transport.acknowledgeUDP(sequence: 1, connectionID: connectionID)
          }
          #expect(await transport.usesTCPFallbackForTesting(connectionID: connectionID) == failProbe)
        }
      } cleanup: {
        await datagrams.releaseAll()
      }
    }

    @Test func acknowledgmentBeforeTheSendReturnsStillCounts() async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams()
      let fallback = WriteProbe()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Early Acknowledgment", clock: clock, inputSendInterval: interval,
          datagramSender: { try await datagrams.send($0, $1) },
          controlSender: { connection, message in
            if case .input = message { await fallback.markStarted() }
            try await connection.send(message)
          }
        ) { transport, connectionID in
          let start = clock.now
          func tick(_ milliseconds: Int) async throws {
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
            clock.advance(to: start.advanced(by: .milliseconds(milliseconds)))
            try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          }

          // Loopback can deliver the acknowledgment before the send returns.
          try await tick(900)
          try await waitUntilAsync { await datagrams.sockets[0] != nil }
          await transport.acknowledgeUDP(sequence: 0, connectionID: connectionID)
          await datagrams.release(0)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }

          // Without that acknowledgment the initial one-second deadline would start fallback here.
          try await tick(1050)
          #expect(await fallback.count == 0)
        }
      } cleanup: {
        await datagrams.releaseAll()
      }
    }

    @Test(arguments: [16, 900])
    func preFallbackAcknowledgmentDoesNotRestoreUDP(sendAtMilliseconds: Int) async throws {
      let clock = ManualTestClock()
      let datagrams = StalledDatagrams()
      let fallback = StalledDatagrams()
      let interval = Duration.milliseconds(16)
      try await withAsyncCleanup {
        try await withWelcomedTransport(
          displayName: "Expired Acknowledgment", clock: clock, inputSendInterval: interval,
          datagramSender: { try await datagrams.send($0, $1) },
          controlSender: { connection, message in
            // Holding the TCP write stops the input loop from checking the deadline again.
            if case .input(let frame) = message { await fallback.hold(frame.sequence) }
            try await connection.send(message)
          }
        ) { transport, connectionID in
          let start = clock.now
          try await clock.waitForSleep(until: start.advanced(by: interval))
          // At completion the 16 ms acknowledgment has expired, while the 900 ms one is
          // still fresh. Both precede the sequence floor established at 1,000 ms.
          clock.advance(to: start.advanced(by: .milliseconds(sendAtMilliseconds)))
          try await waitUntilAsync { await datagrams.isHolding(0) }
          await transport.acknowledgeUDP(sequence: 0, connectionID: connectionID)
          try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          clock.advance(to: start.advanced(by: PartyNetConstants.udpReadyTimeout))
          try await waitUntilAsync { await fallback.isHolding(1) }
          #expect(await transport.usesTCPFallbackForTesting(connectionID: connectionID) == true)

          clock.advance(to: start.advanced(by: .milliseconds(1_050)))
          await datagrams.release(0)
          try await waitUntilAsync { await transport.outstandingUDPWrites == 0 }
          #expect(await transport.usesTCPFallbackForTesting(connectionID: connectionID) == true)
          await fallback.releaseAll()
          try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          clock.advance(to: start.advanced(by: .milliseconds(1_100)))
          try await clock.waitForSleep(until: clock.now.advanced(by: interval))
          // The next tick reserves both a fresh UDP probe and a TCP input.
          #expect(await transport.inputSequenceForTesting(connectionID: connectionID) == 4)
        }
      } cleanup: {
        await datagrams.releaseAll()
        await fallback.releaseAll()
      }
    }

    @Test func nonterminalTCPInputWriteErrorDoesNotStopTheInputLoop() async throws {
      let clock = ManualTestClock()
      let failedInput = WriteProbe()
      let inputInterval = Duration.milliseconds(16)
      try await withWelcomedTransport(
        displayName: "Input Encoding Tester", clock: clock, inputSendInterval: inputInterval,
        controlSender: { connection, message in
          if case .input = message {
            await failedInput.markStarted()
            throw EncodingError.invalidValue(
              message,
              .init(codingPath: [], debugDescription: "Injected input encoding failure")
            )
          }
          try await connection.send(message)
        }
      ) { transport, connectionID in
        let start = clock.now
        try await clock.waitForSleep(until: start.advanced(by: inputInterval))
        clock.advance(to: start.advanced(by: PartyNetConstants.udpReadyTimeout))
        try await waitUntilAsync { await failedInput.count == 1 }

        // The failed write must unwind and the input loop must schedule its next tick.
        let retry = clock.now.advanced(by: inputInterval)
        try await clock.waitForSleep(until: retry)
        clock.advance(to: retry)
        try await waitUntilAsync { await failedInput.count == 2 }
        try await transport.send(.application(Data([1])), connectionID: connectionID)
      }
    }

    @Test func rotatedClientSocketsDoNotExhaustTheHostUDPHandlers() async throws {
      let inputs = InputStore()
      let transport = HostTransport(inputs: inputs)
      try await withAsyncCleanup {
        let stream = transport.eventStream(onOverflow: {})
        let tcpPort = try await transport.start(hostName: "Rotation Host", hostInstanceID: UUID())
        let udpPort = try #require(await transport.udpPort)
        var events = stream.makeAsyncIterator()

        var controls: [ClientControlConnection] = []
        for player in 0..<2 {
          let control = ClientControlConnection(
            to: .hostPort(host: "127.0.0.1", port: try #require(.init(rawValue: tcpPort))),
            using: .parameters { clientControlStack() }.peerToPeerIncluded(false)
          )
          try await control.send(.hello(Hello(controllerID: ControllerID(), displayName: "Rotation")))
          guard case .hello(let connectionID, _) = await events.next() else {
            Issue.record("Expected the transport to receive the controller hello")
            return
          }
          #expect(await transport.respond(
            to: connectionID,
            with: .accept(Welcome(
              player: PlayerInfo(id: PlayerID(UInt8(player)), displayName: "Rotation", colorHex: "#32E6FF"),
              udpPort: udpPort, sessionToken: UInt64(player + 1),
              hostName: "Rotation Host", hostInstanceID: UUID()
            ))
          ))
          _ = try await control.receive().content
          controls.append(control)
        }

        func sendOnNewSocket(token: UInt64, sequence: UInt32) async throws -> NetworkConnection<UDP> {
          let socket = NetworkConnection<UDP>(
            to: .hostPort(host: "127.0.0.1", port: try #require(.init(rawValue: udpPort))),
            using: .parameters { UDP() }.peerToPeerIncluded(false)
          )
          try await socket.send(
            InputFrame(token: token, sequence: sequence, clientTimeMs: 0, axisX: 0, axisY: 0).encode()
          )
          try await waitUntilAsync {
            inputs.snapshot()[PlayerID(UInt8(token - 1))]?.sequence == sequence
          }
          return socket
        }

        // More sockets than the whole host allows, all well inside the idle timeout.
        var sockets: [NetworkConnection<UDP>] = []
        for sequence in 0..<UInt32(PartyNetConstants.maximumControllers * 4 + 1) {
          sockets.append(try await sendOnNewSocket(token: 1, sequence: sequence))
        }
        #expect(await transport.udpHandlerCountForTesting == 2)

        // Another controller still gets a flow, and the newest rotated socket stays usable.
        sockets.append(try await sendOnNewSocket(token: 2, sequence: 0))
        let newest = try #require(sockets.dropLast().last)
        try await newest.send(
          InputFrame(token: 1, sequence: 100, clientTimeMs: 0, axisX: 0, axisY: 0).encode()
        )
        try await waitUntilAsync { inputs.snapshot()[PlayerID(0)]?.sequence == 100 }
        #expect(await transport.udpHandlerCountForTesting == 3)
        withExtendedLifetime((controls, sockets)) {}
      } cleanup: {
        await transport.stop()
      }
    }

    private func withWelcomedTransport(
      displayName: String,
      clock: ManualTestClock,
      inputSendInterval: Duration = .milliseconds(16),
      datagramSender: @escaping ClientDatagramSender = { connection, bytes in
        try await connection.send(bytes)
      },
      controlSender: @escaping ClientControlSender,
      operation: (ClientTransport, UUID) async throws -> Void
    ) async throws {
      try await withWelcomingServer { target in
        let transport = withDependencies {
          $0.continuousClock = clock
        } operation: {
          ClientTransport(
            inputSendInterval: inputSendInterval, datagramSender: datagramSender, controlSender: controlSender
          )
        }
        try await withAsyncCleanup {
          let connectionID = try await welcome(transport, to: target, displayName: displayName)
          try await operation(transport, connectionID)
        } cleanup: {
          await transport.stop()
        }
      }
    }

    private func withWelcomingServer(_ operation: (DiscoveredHost) async throws -> Void) async throws {
      let parameters = NWParametersBuilder.parameters { hostControlStack() }
        .localEndpoint(.hostPort(host: "127.0.0.1", port: .any))
        .localOnly(true)
        .peerToPeerIncluded(false)
      let listener = try NetworkListener<HostControlProtocol>(for: nil, using: parameters)
      let server = WelcomingHandshakeServer()
      let listenerTask = Task {
        try? await listener.run { connection in await server.handle(connection) }
      }
      defer { listenerTask.cancel() }
      try await waitUntilAsync { (listener.port?.rawValue ?? 0) != 0 }
      try await operation(DiscoveredHost(host: "127.0.0.1", port: try #require(listener.port?.rawValue)))
    }

    private func welcome(
      _ transport: ClientTransport, to target: DiscoveredHost, displayName: String
    ) async throws -> UUID {
      let attemptID = UUID()
      // The real handshake must complete while the policy clock stays at its starting instant.
      let handshakeDeadline = Task {
        try await ContinuousClock().sleep(for: PartyNetConstants.helloTimeout)
        await transport.cancelConnectionAttempt(attemptID)
      }
      defer { handshakeDeadline.cancel() }
      let (connectionID, _) = try await transport.connect(
        to: target, hello: Hello(controllerID: ControllerID(), displayName: displayName),
        attemptID: attemptID
      )
      return connectionID
    }
  }
}
