import Foundation
import PartyBoxCore
import PartyNet

/// Standings follow controllers even when their player slots change between events.
public struct CupLedger: Equatable, Sendable {
    public let id: UUID
    public let selectedCupGameIDs: [String]
    public private(set) var cupParticipants: [GameParticipant]
    public private(set) var cupPoints: [ControllerID: Int]
    public private(set) var cupEventWins: [ControllerID: Int]
    public internal(set) var cupMatchRecordIDs: [UUID]

    public init(
        id: UUID, games: [String], participants: [GameParticipant],
        points: [ControllerID: Int] = [:], wins: [ControllerID: Int] = [:], matches: [UUID] = []
    ) {
        self.id = id
        selectedCupGameIDs = games
        cupParticipants = participants
        let zeros = Dictionary(uniqueKeysWithValues: participants.map { ($0.controllerID, 0) })
        cupPoints = zeros.merging(points) { _, value in value }
        cupEventWins = zeros.merging(wins) { _, value in value }
        cupMatchRecordIDs = matches
    }

    public mutating func reconcileParticipants(_ current: [GameParticipant]) {
        let floor = cupPoints.values.min() ?? 0
        for participant in current {
            if let index = cupParticipants.firstIndex(where: { $0.controllerID == participant.controllerID }) {
                cupParticipants[index] = participant
            } else {
                cupParticipants.append(participant)
                cupPoints[participant.controllerID] = floor
                cupEventWins[participant.controllerID] = 0
            }
        }
    }

    public mutating func score(_ outcome: GameOutcome, participants: [GameParticipant]) {
        let forfeits = Set(outcome.playerOutcomes.filter { $0.outcome == .forfeited }.map(\.playerID))
        let ranks = Dictionary(outcome.standings.map { ($0.playerID, $0.rank) }, uniquingKeysWith: min)
        let soloFinisher = participants.count == 1
            ? outcome.playerOutcomes.first(where: { $0.outcome == .practice })?.playerID : nil
        let winner = outcome.winner ?? soloFinisher
        let eligible = participants.filter { !forfeits.contains($0.player.id) }.sorted { lhs, rhs in
            let left = lhs.player.id
            let right = rhs.player.id
            if (left == winner) != (right == winner) { return left == winner }
            let leftRank = ranks[left] ?? Int.max
            let rightRank = ranks[right] ?? Int.max
            if leftRank != rightRank { return leftRank < rightRank }
            return left.rawValue < right.rawValue
        }
        let pointsByRank = [8, 6, 5, 4, 3, 2, 1, 0]
        var pointsIndex = -1
        var previousRank: Int?
        for participant in eligible {
            let playerID = participant.player.id
            let rank = playerID == winner ? nil : ranks[playerID]
            if rank == nil || rank != previousRank { pointsIndex += 1 }
            previousRank = rank
            let points = pointsByRank[min(pointsIndex, pointsByRank.count - 1)]
            cupPoints[participant.controllerID, default: 0] += points
            if playerID == winner { cupEventWins[participant.controllerID, default: 0] += 1 }
        }
    }

    public func standings(livePlayers: [ControllerID: PlayerInfo]) -> [CupStandingRecord] {
        let sorted = cupParticipants.sorted { lhs, rhs in
            let leftPoints = cupPoints[lhs.controllerID, default: 0]
            let rightPoints = cupPoints[rhs.controllerID, default: 0]
            if leftPoints != rightPoints { return leftPoints > rightPoints }
            let leftWins = cupEventWins[lhs.controllerID, default: 0]
            let rightWins = cupEventWins[rhs.controllerID, default: 0]
            if leftWins != rightWins { return leftWins > rightWins }
            return lhs.player.id.rawValue < rhs.player.id.rawValue
        }
        var rank = 0
        var previous: (points: Int, eventWins: Int)?
        return sorted.map { participant in
            let points = cupPoints[participant.controllerID, default: 0]
            let eventWins = cupEventWins[participant.controllerID, default: 0]
            if points != previous?.points || eventWins != previous?.eventWins { rank += 1 }
            previous = (points, eventWins)
            return CupStandingRecord(
                controllerID: participant.controllerID,
                displayName: livePlayers[participant.controllerID]?.displayName ?? participant.player.displayName,
                colorHex: participant.player.colorHex,
                kind: participant.player.kind,
                rank: rank,
                points: points,
                eventWins: eventWins
            )
        }
    }

    public func makeRecord(endedAt: Date, livePlayers: [ControllerID: PlayerInfo]) -> CupRecord {
        CupRecord(
            id: id, endedAt: endedAt, gameIDs: selectedCupGameIDs,
            matchRecordIDs: cupMatchRecordIDs, standings: standings(livePlayers: livePlayers)
        )
    }
}
