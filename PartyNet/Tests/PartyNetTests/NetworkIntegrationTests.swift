import Dependencies
import DependenciesTestSupport
import Foundation
import Network
import Testing

@testable import PartyNet

/// Network-backed suites share listener and connection resources, so keep them mutually
/// serialized. This is especially important when sanitizer instrumentation slows teardown.
@Suite("Network integration", .serialized, .dependencies, .timeLimit(.minutes(1)))
struct NetworkIntegrationTests {}

/// Keep socket readiness on wall time while host policies use the test's injected clock.
@MainActor
func hostWithLiveTransport(reconnectGrace: Duration = PartyNetConstants.reconnectGrace) -> PartyHost {
  PartyHost(reconnectGrace: reconnectGrace, transportFactory: { inputs in
    withDependencies {
      $0.continuousClock = ContinuousClock()
    } operation: {
      HostTransport(inputs: inputs)
    }
  })
}

/// Accepts every hello, then reads until the client leaves.
actor WelcomingHandshakeServer {
  private(set) var receivedLeave = false
  private(set) var receivedHelloCount = 0
  private let udpPort: UInt16

  init(udpPort: UInt16 = 9) {
    self.udpPort = udpPort
  }

  func handle(_ connection: HostControlConnection) async {
    do {
      let first = try await connection.receive().content
      guard case .hello = first else { return }
      receivedHelloCount += 1
      let welcome = Welcome(
        player: PlayerInfo(id: PlayerID(0), displayName: "Cancelled", colorHex: "#32E6FF"),
        udpPort: udpPort,
        sessionToken: 1,
        hostName: "Cancellation Host",
        hostInstanceID: UUID()
      )
      try await connection.send(.welcome(welcome))
      for try await message in connection.messages {
        if case .leave = message.content {
          receivedLeave = true
          return
        }
      }
    } catch {}
  }
}

actor WriteProbe {
  private(set) var started = false
  private(set) var count = 0

  func markStarted() {
    started = true
    count += 1
  }

  func markStartedAndReturnCount() -> Int {
    started = true
    count += 1
    return count
  }
}
