import Foundation
import PartyBoxCore
import PartyNet

public struct Participation: Sendable {
    public struct Burst: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let emoji: String
        public let expires: ContinuousClock.Instant
    }

    public private(set) var bursts: [Burst] = []
    public private(set) var votes: [PlayerID: String] = [:]
    public private(set) var tallies: [String: Int] = [:]
    private var reactionTimes: [PlayerID: ContinuousClock.Instant] = [:]
    private var voteTimes: [PlayerID: ContinuousClock.Instant] = [:]
    private var eliminated: Set<ControllerID> = []

    public init() {}

    public mutating func beginMatch() {
        eliminated = []
        votes = [:]
        voteTimes = [:]
        tallies = [:]
    }

    public mutating func expireSeat(_ seat: PlayerID) {
        if votes.removeValue(forKey: seat) != nil { recount() }
        reactionTimes.removeValue(forKey: seat)
        voteTimes.removeValue(forKey: seat)
    }

    public mutating func eliminate(_ controller: ControllerID) { eliminated.insert(controller) }

    public func role(
        of seat: PlayerID, in match: MatchStart, roster: SessionRoster, order: TurnOrder
    ) -> PlayerRole? {
        guard let owner = roster.member(for: seat), owner.player.isConnected else { return nil }
        let participants = match.participants.compactMap { participant -> PlayerID? in
            guard let member = roster.member(for: participant.player.id),
                  member.controllerID == participant.controllerID,
                  match.admissions[member.controllerID] == member.admissionID else { return nil }
            return participant.player.id
        }
        if participants.contains(seat) {
            return eliminated.contains(owner.controllerID) ? .eliminated : .active
        }
        return .waiting(position: order.waitingPosition(of: seat, active: participants) ?? 1)
    }

    public func allowsGame(_ gameID: String, schema: UInt16, match: MatchStart, role: PlayerRole?) -> Bool {
        role == .active && gameID == match.gameID && schema == ControllerScreen.schemaVersion
    }

    public func allowsSpectator(_ role: PlayerRole?) -> Bool {
        role != nil && role != .active
    }

    public mutating func react(
        _ emoji: String, from seat: PlayerID, id: UUID, now: ContinuousClock.Instant
    ) -> Burst? {
        guard SpectatorScreenFactory.reactions.contains(emoji),
              reactionTimes[seat].map({ $0.duration(to: now) >= .seconds(1) }) ?? true else { return nil }
        reactionTimes[seat] = now
        let burst = Burst(id: id, emoji: emoji, expires: now.advanced(by: .milliseconds(1800)))
        if bursts.count == 12 { bursts.removeFirst() }
        bursts.append(burst)
        return burst
    }

    public mutating func expire(_ burst: Burst, now: ContinuousClock.Instant) {
        guard now >= burst.expires else { return }
        bursts.removeAll { $0 == burst }
    }

    public mutating func vote(
        _ choice: String, from seat: PlayerID, choices: [GameModifierDescriptor], now: ContinuousClock.Instant
    ) -> Bool {
        guard choices.contains(where: { $0.id == choice }), votes[seat] != choice,
              voteTimes[seat].map({ $0.duration(to: now) >= .milliseconds(250) }) ?? true else { return false }
        voteTimes[seat] = now
        votes[seat] = choice
        recount()
        return true
    }

    public func resolve(choices: [GameModifierDescriptor], seed: UInt64) -> GameModifierDescriptor? {
        guard let maximum = tallies.values.max() else { return nil }
        let tied = choices.filter { tallies[$0.id] == maximum }
        return tied.isEmpty ? nil : tied[Int(seed % UInt64(tied.count))]
    }

    private mutating func recount() {
        tallies = Dictionary(grouping: votes.values, by: { $0 }).mapValues(\.count)
    }

    public enum DifficultyChange: Sendable { case harder, easier, unchanged }

    public static func difficultyChange(
        after outcome: GameOutcome, participants: [GameParticipant]
    ) -> DifficultyChange {
        guard participants.contains(where: { $0.player.kind == .human }),
              participants.contains(where: { $0.player.kind == .bot }),
              let winner = outcome.winner,
              let kind = participants.first(where: { $0.player.id == winner })?.player.kind else { return .unchanged }
        return kind == .human ? .harder : .easier
    }
}
