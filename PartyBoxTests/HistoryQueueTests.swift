import Foundation
import PartyBoxCore
import PartySession
import Testing
@testable import PartyBox

@MainActor
struct HistoryQueueTests {
    @Test func suspendedJobKeepsItsPlaceUntilBothReceiptsArePublished() async {
        let queue = HistoryQueue()
        var events: [String] = []
        let pair = queue.submit {
            events.append("match")
            await Task.yield()
            events.append("cup")
        }
        queue.submit { events.append("clear") }
        queue.submit { events.append("load") }
        let drain = queue.submit { events.append("drain") }
        #expect(queue.latestID == drain.id)
        #expect(!pair.finished)
        await drain.wait()
        #expect(events == ["match", "cup", "clear", "load", "drain"])
        #expect(pair.finished)
        #expect(queue.latestID == nil)
    }

    @Test func duplicateBatchReturnsOriginalRecordsWithoutReinstallingThem() async {
        let records = HostRecords(
            configuration: .init(arguments: ["PartyBox", "--ui-testing"]), historyFileURL: nil, diagnosticsExporter: nil
        )
        let scope = SessionScope(party: UUID(), run: UUID())
        let matchID = UUID()
        let cupID = UUID()
        func batch(title: String) -> FinishBatch {
            let match = MatchRecord(id: matchID, gameID: "pong", gameTitle: title, endedAt: Date(timeIntervalSince1970: 1),
                                    durationSeconds: 1, modifierTitle: nil, participants: [], metrics: [])
            let cup = CupRecord(id: cupID, endedAt: match.endedAt, gameIDs: [title], matchRecordIDs: [matchID], standings: [])
            return FinishBatch(scope: scope, match: match, cup: cup)
        }
        let first = batch(title: "original")
        var receipts: [FinishReceipt] = []
        _ = records.submit(first) { receipts.append($0) }
        let second = records.submit(batch(title: "replacement")) { receipts.append($0) }
        await second.wait()
        #expect(records.historyRecords == [first.match])
        #expect(records.cupRecords == [first.cup!])
        #expect(receipts == [
            .match(first.id, first.match, .inserted), .cup(first.id, first.cup!, .inserted),
            .match(first.id, first.match, .duplicate), .cup(first.id, first.cup!, .duplicate)
        ])
    }
}
