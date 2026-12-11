import Dependencies
import Testing
@testable import PartyNet

@Suite("Discovered host validation")
struct DiscoveredHostTests {
    @Test func rejectsPortZero() {
        #expect(throws: PartyClientError.self) {
            _ = try DiscoveredHost(host: "127.0.0.1", port: 0)
        }
    }

    @MainActor
    @Test func browsingWithoutAServiceTypeReportsADiscoveryFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let client = PartyClient(displayName: "Browser")
            await client.startBrowsing()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while client.discoveryErrorMessage == nil, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(client.discoveryErrorMessage == "Discovery failed: No Bonjour service type is configured.")
            #expect(client.hosts.isEmpty)
            await client.stop()
        }
    }
}
