import Foundation
import PartyBoxCore
import PartySession
import Testing

func fixtureID(_ value: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
}

@Test func scriptedHistoryPreservesOrderAndScope() {
    let scope = SessionScope(party: fixtureID(1), run: fixtureID(2))
    let seed = 42
    let events = [1, 2, 3].map { index in
        let match = MatchRecord(
            id: fixtureID(seed + index), gameID: "pong", gameTitle: "Pong",
            endedAt: Date(timeIntervalSince1970: Double(index)), durationSeconds: 1,
            modifierTitle: nil, participants: [], metrics: []
        )
        return FinishBatch(scope: scope, match: match, cup: nil)
    }
    func trace() -> [ScenarioStep<FinishBatch, [FinishReceipt]>] {
        runScenario(from: [FinishReceipt](), events: events) { receipts, batch in
            receipts.append(.match(batch.id, batch.match, .inserted))
            return receipts
        }
    }
    let first = trace()
    expectSameTrace(first, trace())
    #expect(first.last?.output.map(\.id) == events.map(\.id))
    #expect(first.last?.output.last?.id.scope == scope)
}
