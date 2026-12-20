import Foundation
import PartyBoxCore
import PartyNet
import PartySession

struct Pilot {
    let scope = SessionScope(party: fixtureID(1), run: fixtureID(2))
    let games = ["pong", "sky-hop", "turbo-loop"]
    let people = (0..<3).map { index in
        GameParticipant(
            player: PlayerInfo(id: PlayerID(UInt8(index)), displayName: "P\(index)", colorHex: "#32E6FF"),
            controllerID: ControllerID(rawValue: fixtureID(10 + index))
        )
    }
    var players: [GameParticipant] { Array(people.prefix(2)) }
    var admissions: [ControllerID: UUID] {
        [people[0].controllerID: fixtureID(21), people[1].controllerID: fixtureID(22)]
    }
    var outcome: GameOutcome {
        GameOutcome(
            title: "Done", subtitle: "", winner: people[0].player.id,
            playerOutcomes: [.init(playerID: PlayerID(0), outcome: .won), .init(playerID: PlayerID(1), outcome: .lost)],
            metrics: []
        )
    }
    var cup: CupLedger { CupLedger(id: fixtureID(30), games: games, participants: players) }

    func start(_ index: Int, ledger: CupLedger?, offset: Int = 0) -> MatchStart {
        MatchStart(
            id: FinishID(scope: scope, match: fixtureID(40 + index + offset)),
            gameID: games[index], title: games[index], startedAt: Date(timeIntervalSince1970: Double(index * 30)),
            modifier: nil, participants: players, admissions: admissions, cup: ledger, eventIndex: index
        )
    }

    func finish(_ start: MatchStart, progress: inout MatchProgress) -> PendingFinish? {
        progress.finish(start.id, outcome: outcome, endedAt: start.startedAt.addingTimeInterval(12), livePlayers: [:])
    }
}
