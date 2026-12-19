import Foundation
import PartyBoxCore
import PartyNet
import PartySession
import Testing

@Test func cupFreezesOneOrderedBatchPerEvent() throws {
    let pilot = Pilot()
    var ledger = pilot.cup
    var ids: [UUID] = []
    for index in pilot.games.indices {
        let start = pilot.start(index, ledger: ledger)
        var progress = MatchProgress.playing(start)
        let stale = FinishID(scope: .init(party: pilot.scope.party, run: fixtureID(77)), match: start.id.match)
        #expect(progress.finish(stale, outcome: pilot.outcome, endedAt: start.startedAt, livePlayers: [:]) == nil)
        let result = try #require(pilot.finish(start, progress: &progress))
        ids.append(start.id.match)
        ledger = try #require(result.ledger)
        #expect(ledger.cupMatchRecordIDs == ids)
        #expect(result.batch.match.durationSeconds == 12)
        #expect(result.admissions == pilot.admissions)
        #expect(pilot.finish(start, progress: &progress) == nil)
        #expect(progress == .finishing(result))
        if index < 2 {
            #expect(result.batch.cup == nil)
        } else {
            let record = try #require(result.batch.cup)
            #expect(record.id == pilot.cup.id)
            #expect(record.matchRecordIDs == ids)
            #expect(record.standings.map(\.points) == [24, 18])
            #expect(record.standings.map(\.eventWins) == [3, 0])
        }
    }
}

@Test func freePlayRejectsWrongMatchAndHasNoCup() throws {
    let pilot = Pilot()
    let start = pilot.start(0, ledger: nil)
    var progress = MatchProgress.playing(start)
    #expect(pilot.finish(pilot.start(1, ledger: nil), progress: &progress) == nil)
    let result = try #require(pilot.finish(start, progress: &progress))
    #expect(result.batch.cup == nil && result.ledger == nil)
    #expect(result.batch.match.participants.map(\.controllerID) == pilot.players.map(\.controllerID))
}

@Test func scoresTiesForfeitsPracticeAndEventWinTiebreaks() {
    let p = Pilot()
    var ledger = p.cup
    ledger.reconcileParticipants(p.people)
    let tied = p.people.map { GameStanding(playerID: $0.player.id, rank: 1, score: 10) }
    ledger.score(.init(
        title: "", subtitle: "", winner: nil,
        playerOutcomes: [.init(playerID: PlayerID(2), outcome: .forfeited)], metrics: [], standings: tied
    ), participants: p.people)
    #expect(ledger.standings(livePlayers: [:]).map(\.points) == [8, 8, 0])
    #expect(ledger.standings(livePlayers: [:]).map(\.rank) == [1, 1, 2])
    ledger.cupEventWins[p.people[1].controllerID] = 1
    #expect(ledger.standings(livePlayers: [:]).first?.controllerID == p.people[1].controllerID)
    ledger.score(.init(
        title: "", subtitle: "", winner: nil,
        playerOutcomes: [.init(playerID: PlayerID(2), outcome: .practice)], metrics: []
    ), participants: [p.people[2]])
    #expect(ledger.standings(livePlayers: [:]).map(\.rank) == [1, 1, 2])
    #expect(ledger.cupPoints[p.people[2].controllerID] == 8)
}

@Test func fullRoomUsesTheCompletePointsScale() {
    let people = (0..<8).map { slot in
        GameParticipant(
            player: PlayerInfo(id: PlayerID(UInt8(slot)), displayName: "P\(slot)", colorHex: "#32E6FF"),
            controllerID: ControllerID(rawValue: fixtureID(100 + slot))
        )
    }
    var ledger = CupLedger(id: fixtureID(200), games: ["pong"], participants: people)
    ledger.score(.init(
        title: "", subtitle: "", winner: people[0].player.id, playerOutcomes: [], metrics: [],
        standings: people.enumerated().map { .init(playerID: $1.player.id, rank: $0 + 1, score: 0) }
    ), participants: people)
    #expect(ledger.standings(livePlayers: [:]).map(\.points) == [8, 6, 5, 4, 3, 2, 1, 0])
}
