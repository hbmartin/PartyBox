import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartySession

@Test func pilotStartsWithAnEmptyLobbyAndCommitsOnlyPlayableEvents() throws {
    let pilot = Pilot()
    var series = MatchSeries()
    var roster = SessionRoster()
    var results = ResultSession(scope: pilot.scope)
    let games = pilot.games.map {
        GameDescriptor(id: $0, title: $0, summary: "", minimumPlayers: 2, maximumPlayers: 8)
    }
    func welcome(_ count: Int) {
        let members = pilot.players.prefix(count).enumerated().map { index, person in
            HostMember(player: person.player, controllerID: person.controllerID,
                       admissionID: fixtureID(21 + index), connectionID: fixtureID(51 + index))
        }
        let commit = MembershipCommit(revision: roster.revision + 1, previous: roster.members, members: members)
        roster.apply(commit)
        series.observe(commit)
    }
    func start(_ index: Int) -> MatchStart? {
        let match = pilot.start(index, ledger: nil)
        let modifier = GameModifierDescriptor(id: "free", title: "Free", detail: "")
        return series.start(
            index == 0 ? .firstCupEvent(pilot.cup.id) : .nextCupEvent,
            id: match.id, at: match.startedAt, seed: 42, games: games, roster: roster,
            readyBots: [:], candidate: modifier, modifiers: { _, _ in [modifier] }, results: &results
        )
    }
    for game in games { series.toggle(game) }
    let selected = series
    let extra = GameDescriptor(id: "fourth", title: "Fourth", summary: "", minimumPlayers: 2, maximumPlayers: 8)
    let accepted = series.toggle(extra)
    #expect(!accepted)
    #expect(series == selected)
    #expect(start(0) == nil)
    #expect(series.cup == nil)
    welcome(1)
    #expect(start(0) == nil)
    welcome(2)
    for index in 0..<3 {
        if index == 1 {
            welcome(1)
            let previous = series
            #expect(start(index) == nil)
            #expect(series == previous)
            welcome(2)
        }
        let match = try #require(start(index))
        #expect(match.seed == 42 && match.modifierID == nil)
        #expect(match.admissions == pilot.admissions)
        #expect(match.participants == pilot.players)
        #expect(series.cupEventIndex == index)
        let end = match.startedAt.addingTimeInterval(12)
        let finish = results.finish(match.id, outcome: pilot.outcome, endedAt: end, livePlayers: [:])
        let batch = try #require(finish?.batch)
        let duplicate = results.finish(match.id, outcome: pilot.outcome, endedAt: end, livePlayers: [:])
        #expect(duplicate == nil)
        let receipt = FinishReceipt.match(match.id, batch.match, .inserted)
        for effect in results.receive(receipt, admissions: pilot.admissions) {
            if case .publishMatch(let pending) = effect { series.publish(pending, roster: roster) }
        }
        if index == 2 {
            let cup = try #require(batch.cup)
            #expect(cup.matchRecordIDs == [fixtureID(40), fixtureID(41), fixtureID(42)])
            #expect(cup.standings.map(\.points) == [24, 18])
            #expect(cup.standings.map(\.eventWins) == [3, 0])
            let effects = results.receive(.cup(match.id, cup, .inserted), admissions: pilot.admissions)
            #expect(effects == [.deliver(.cup(cup.id)), .publishCup(cup)])
        }
    }
    #expect(results.progress == .idle)
}
