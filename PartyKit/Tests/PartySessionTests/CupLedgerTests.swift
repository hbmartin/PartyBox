import Foundation
import PartyBoxCore
import PartyNet
import PartySession
import Testing

@Test func cupForfeitsEarnZeroAndEligiblePlacementsAreCompacted() throws {
    let participants = (0..<3).map { slot in
        let id = PlayerID(UInt8(slot))
        return GameParticipant(
            player: PlayerInfo(id: id, displayName: "Player \(slot + 1)", colorHex: PlayerPalette.color(for: id)),
            controllerID: ControllerID(rawValue: fixtureID(100 + slot))
        )
    }
    let ids = participants.map(\.player.id)
    let standings = ids.enumerated().map { index, id in
        GameStanding(playerID: id, rank: index + 1, score: 300 - index)
    }
    var cup = CupLedger(
        id: fixtureID(50), games: [], participants: participants, points: [participants[0].controllerID: 5]
    )
    cup.score(.init(
        title: "Event complete", subtitle: "", winner: ids[1],
        playerOutcomes: [
            .init(playerID: ids[0], outcome: .forfeited),
            .init(playerID: ids[1], outcome: .won),
            .init(playerID: ids[2], outcome: .lost),
        ],
        metrics: [], standings: standings
    ), participants: participants)
    #expect(participants.map { cup.cupPoints[$0.controllerID] } == [5, 8, 6])
    #expect(participants.map { cup.cupEventWins[$0.controllerID] } == [0, 1, 0])

    cup.score(.init(
        title: "Event complete", subtitle: "", winner: nil,
        playerOutcomes: ids.map { .init(playerID: $0, outcome: .forfeited) },
        metrics: [], standings: standings
    ), participants: participants)
    #expect(participants.map { cup.cupPoints[$0.controllerID] } == [5, 8, 6])
    #expect(participants.map { cup.cupEventWins[$0.controllerID] } == [0, 1, 0])

    let solo = try #require(participants.first)
    cup = CupLedger(id: fixtureID(50), games: [], participants: [solo])
    cup.score(.init(
        title: "Practice complete", subtitle: "", winner: nil,
        playerOutcomes: [.init(playerID: solo.player.id, outcome: .practice)], metrics: []
    ), participants: [solo])
    #expect(cup.cupPoints[solo.controllerID] == 8)
    #expect(cup.cupEventWins[solo.controllerID] == 1)
}

@Test func cupAwardsEqualPointsForSharedPlacements() {
    let participants = (0..<6).map { slot in
        let id = PlayerID(UInt8(slot))
        return GameParticipant(
            player: PlayerInfo(id: id, displayName: "Player \(slot + 1)", colorHex: PlayerPalette.color(for: id)),
            controllerID: ControllerID(rawValue: fixtureID(100 + slot))
        )
    }
    let ids = participants.map(\.player.id)
    var cup = CupLedger(id: fixtureID(50), games: [], participants: participants)

    func score(ranks: [Int], outcomes: [MatchParticipantOutcome], winner: PlayerID?) {
        cup.score(.init(
            title: "Event complete", subtitle: "", winner: winner,
            playerOutcomes: zip(ids, outcomes).map { .init(playerID: $0.0, outcome: $0.1) },
            metrics: [], standings: zip(ids, ranks).map { .init(playerID: $0.0, rank: $0.1, score: 0) }
        ), participants: participants)
    }
    score(ranks: [1, 1, 2, 2, 3, 4], outcomes: [.draw, .draw, .lost, .lost, .lost, .forfeited], winner: nil)
    #expect(participants.map { cup.cupPoints[$0.controllerID] } == [8, 8, 6, 6, 5, 0])
    #expect(cup.standings(livePlayers: [:]).map(\.rank) == [1, 1, 2, 2, 3, 4])
    #expect(participants.allSatisfy { cup.cupEventWins[$0.controllerID] == 0 })

    score(ranks: [1, 2, 3, 4, 5, 6], outcomes: [.won, .lost, .lost, .lost, .lost, .forfeited], winner: ids[0])
    #expect(participants.map { cup.cupPoints[$0.controllerID] } == [16, 14, 11, 10, 8, 0])
    #expect(participants.map { cup.cupEventWins[$0.controllerID] } == [1, 0, 0, 0, 0, 0])
}

@Test func drawnEventAndSplitWinsProduceTwoCupChampions() throws {
    let participants = Pilot().players
    let ids = participants.map(\.player.id)
    var cup = CupLedger(id: fixtureID(50), games: [], participants: participants)
    for winner in [nil, ids[0], ids[1]] as [PlayerID?] {
        cup.score(.init(
            title: "Event complete", subtitle: "", winner: winner,
            playerOutcomes: ids.map { id in
                .init(playerID: id, outcome: winner.map { $0 == id ? .won : .lost } ?? .draw)
            },
            metrics: [], standings: ids.map { id in
                .init(playerID: id, rank: winner == nil || winner == id ? 1 : 2, score: 0)
            }
        ), participants: participants)
    }

    let record = cup.makeRecord(endedAt: Date(timeIntervalSince1970: 1), livePlayers: [:])
    #expect(record.champions.map(\.controllerID) == participants.map(\.controllerID))
    #expect(record.champions.map(\.points) == [22, 22])
    #expect(record.champions.map(\.eventWins) == [1, 1])
    for participant in participants {
        let personal = try #require(PersonalCupRecord(record: record, controllerID: participant.controllerID))
        #expect(personal.isChampion)
        #expect(personal.isCoChampion == true)
    }
}
