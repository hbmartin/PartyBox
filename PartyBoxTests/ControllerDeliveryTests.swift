import Foundation
import PartyBoxCore
import PartyNet
import PartySession
import Testing
@testable import PartyBox

@MainActor
struct ControllerDeliveryTests {
    @MainActor private final class Endpoint: DeliveryEndpoint {
        var sent: [HostPresentation] = []
        var order: [ResultReference] = []
        var retired = 0
        var fail = false
        func owns(_ worker: ControllerDelivery) -> Bool { true }
        func resolve(_ reference: ResultReference, for recipient: ResultRecipient) -> HostPresentation? {
            order.append(reference)
            return .haptic(.success)
        }
        func layout(for playerID: PlayerID) -> ControllerLayout { .historyNavigation }
        func send(_ presentation: HostPresentation, through worker: ControllerDelivery) async -> Bool {
            sent.append(presentation)
            if case .roster = presentation, sent.count < 4 { worker.roster = [] }
            return !fail
        }
        func retire(_ worker: ControllerDelivery) { retired += 1 }
    }

    @Test(arguments: [true, false]) func writerEndsAtFirstFailureAndAlternatesState(fail: Bool) async {
        let endpoint = Endpoint()
        endpoint.fail = fail
        let now = ContinuousClock().now
        let worker = ControllerDelivery(
            playerID: PlayerID(0), recipient: .init(controller: ControllerID(), admission: UUID(), connection: UUID()),
            generation: UUID(), now: { now }
        )
        let first = ResultReference.match(UUID())
        let second = ResultReference.cup(UUID())
        worker.enqueue([second, first], live: first)
        worker.roster = []
        worker.needsLayout = true
        worker.enqueueCue(.haptic(.lightImpact))
        worker.start(endpoint)
        await worker.task?.value
        #expect(endpoint.retired == 1)
        if fail {
            #expect(endpoint.sent == [.haptic(.success)])
            #expect(endpoint.order == [first])
        } else {
            #expect(endpoint.sent == [
                .haptic(.success), .roster([]), .layout(.historyNavigation),
                .roster([]), .haptic(.lightImpact), .haptic(.success)
            ])
            #expect(endpoint.order == [first, second])
        }
    }
}
