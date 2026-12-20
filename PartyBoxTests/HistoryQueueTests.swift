import Foundation
import PartyBoxCore
import PartyNet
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

    @Test func conflictingMatchDoesNotWriteProposedCup() async {
        let records = HostRecords(
            configuration: .init(arguments: ["PartyBox", "--ui-testing"]), historyFileURL: nil, diagnosticsExporter: nil
        )
        let scope = SessionScope(party: UUID(), run: UUID())
        let matchID = UUID()
        let controller = UUID()
        func match(_ outcome: MatchParticipantOutcome) -> MatchRecord {
            let player = MatchParticipant(
                controllerID: .init(rawValue: controller), displayName: "Sam", colorHex: "#ff0000", outcome: outcome
            )
            return MatchRecord(
                id: matchID, gameID: "pong", gameTitle: "Pong", endedAt: Date(timeIntervalSince1970: 1),
                durationSeconds: 1, modifierTitle: nil, participants: [player], metrics: []
            )
        }
        let original = FinishBatch(scope: scope, match: match(.won), cup: nil)
        let cup = CupRecord(id: UUID(), endedAt: original.match.endedAt, gameIDs: ["pong"],
                            matchRecordIDs: [matchID], standings: [])
        let conflicting = FinishBatch(scope: scope, match: match(.lost), cup: cup)
        var receipts: [FinishReceipt] = []
        _ = records.submit(original) { receipts.append($0) }
        let retry = records.submit(conflicting) { receipts.append($0) }
        await retry.wait()
        #expect(records.historyRecords == [original.match])
        #expect(records.cupRecords.isEmpty)
        #expect(receipts == [
            .match(original.id, original.match, .inserted), .match(original.id, original.match, .duplicate)
        ])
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
