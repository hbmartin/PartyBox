import Foundation
import PartyBoxCore
import PartyNet

public struct MatchStart: Equatable, Sendable {
    public let id: FinishID
    public let gameID: String
    public let title: String
    public let startedAt: Date
    public let modifier: String?
    public let participants: [GameParticipant]
    public let admissions: [ControllerID: UUID]
    public let cup: CupLedger?
    public let eventIndex: Int
    public let seed: UInt64
    public let modifierID: String?

    public init(
        id: FinishID, gameID: String, title: String, startedAt: Date, modifier: String?,
        participants: [GameParticipant], admissions: [ControllerID: UUID],
        cup: CupLedger? = nil, eventIndex: Int = 0, seed: UInt64 = 0, modifierID: String? = nil
    ) {
        self.id = id
        self.gameID = gameID
        self.title = title
        self.startedAt = startedAt
        self.modifier = modifier
        self.participants = participants
        self.admissions = admissions
        self.cup = cup
        self.eventIndex = eventIndex
        self.seed = seed
        self.modifierID = modifierID
    }
}

public struct PendingFinish: Equatable, Sendable {
    public let batch: FinishBatch
    public let outcome: GameOutcome
    public let participants: [GameParticipant]
    public let admissions: [ControllerID: UUID]
    public let ledger: CupLedger?
}

public enum MatchProgress: Equatable, Sendable {
    case idle
    case playing(MatchStart)
    case finishing(PendingFinish)

    /// Capture names and metrics once. The caller supplies identity-checked live players.
    public mutating func finish(
        _ id: FinishID, outcome: GameOutcome, endedAt: Date,
        livePlayers: [ControllerID: PlayerInfo]
    ) -> PendingFinish? {
        guard case .playing(let start) = self, start.id == id else { return nil }
        let participants = start.participants.map { person in
            let player = person.player
            let result = outcome.playerOutcomes.first { $0.playerID == player.id }
            return MatchParticipant(
                controllerID: person.controllerID,
                displayName: livePlayers[person.controllerID]?.displayName ?? player.displayName,
                colorHex: player.colorHex, outcome: result?.outcome ?? .lost, kind: player.kind
            )
        }
        let match = MatchRecord(
            id: id.match, gameID: start.gameID, gameTitle: start.title, endedAt: endedAt,
            durationSeconds: endedAt.timeIntervalSince(start.startedAt), modifierTitle: start.modifier,
            participants: participants, metrics: outcome.metrics
        )
        var ledger = start.cup
        ledger?.score(outcome, participants: start.participants)
        ledger?.cupMatchRecordIDs.append(match.id)
        let cup = ledger.flatMap { current in
            start.eventIndex + 1 == current.selectedCupGameIDs.count
                ? current.makeRecord(endedAt: endedAt, livePlayers: livePlayers) : nil
        }
        let pending = PendingFinish(
            batch: FinishBatch(scope: id.scope, match: match, cup: cup),
            outcome: outcome, participants: start.participants, admissions: start.admissions, ledger: ledger
        )
        self = .finishing(pending)
        return pending
    }
}
