import Foundation
import PartyBoxCore
import PartyNet

public struct MatchSeries: Equatable, Sendable {
    public enum Request: Sendable {
        case freePlay(String)
        case firstCupEvent(UUID)
        case nextCupEvent
    }

    public private(set) var turnOrder = TurnOrder()
    public private(set) var cup: CupLedger?
    public private(set) var cupEventIndex = 0
    public private(set) var selection: [String] = []

    public init() {}

    public mutating func observe(_ commit: MembershipCommit) {
        for change in commit.changes where change.previous?.admissionID != change.current?.admissionID {
            if let previous = change.previous { turnOrder.left(previous.player.id) }
            if let current = change.current { turnOrder.joined(current.player.id) }
        }
    }

    @discardableResult
    public mutating func toggle(_ game: GameDescriptor) -> Bool {
        guard cup == nil, game.isCupEligible else { return false }
        if let index = selection.firstIndex(of: game.id) {
            selection.remove(at: index)
        } else if selection.count < 3 {
            selection.append(game.id)
        } else {
            return false
        }
        return true
    }

    public mutating func resetCup() {
        selection = []
        cup = nil
        cupEventIndex = 0
    }

    public static func available(
        in roster: SessionRoster, readyBots: [ControllerID: PlayerID]
    ) -> [GameParticipant] {
        roster.members.compactMap { member in
            let player = member.player
            guard player.isConnected, member.connectionID != nil || (member.isLocal && player.kind == .bot),
                  player.kind == .human || readyBots[member.controllerID] == player.id else { return nil }
            return GameParticipant(player: player, controllerID: member.controllerID)
        }
    }

    public static func participantsForStart(
        _ participants: [GameParticipant], descriptor: GameDescriptor
    ) -> [GameParticipant]? {
        let eligible = Array(participants.prefix(descriptor.maximumPlayers))
        return eligible.count >= descriptor.minimumPlayers ? eligible : nil
    }

    public static func applicableModifier(
        _ candidate: GameModifierDescriptor?, available: [GameModifierDescriptor]
    ) -> GameModifierDescriptor? {
        guard let candidate else { return nil }
        return available.first { $0.id == candidate.id }
    }

    /// Validate against a copy. A rejected start cannot advance the index, reconcile
    /// newcomers into the active standings, or replace an outstanding finish.
    public mutating func start(
        _ request: Request, id: FinishID, at now: Date, seed: UInt64,
        games: [GameDescriptor], roster: SessionRoster, readyBots: [ControllerID: PlayerID],
        candidate: GameModifierDescriptor?, modifiers: (Int, Int) -> [GameModifierDescriptor],
        results: inout ResultSession
    ) -> MatchStart? {
        let available = Self.available(in: roster, readyBots: readyBots)
        let bySlot = Dictionary(uniqueKeysWithValues: available.map { ($0.player.id, $0) })
        let ordered = turnOrder.participants(connected: Set(bySlot.keys), maximum: PartyNetConstants.maximumControllers)
            .compactMap { bySlot[$0] }
        var ledger = cup
        let index: Int
        let gameID: String
        switch request {
        case .freePlay(let selected):
            guard cup == nil else { return nil }
            index = 0
            gameID = selected
        case .firstCupEvent(let cupID):
            guard cup == nil, selection.count == 3, Set(selection).count == 3,
                  Set(selection).isSubset(of: Set(games.filter(\.isCupEligible).map(\.id))) else { return nil }
            index = 0
            gameID = selection[index]
            ledger = CupLedger.starting(id: cupID, games: selection, participants: ordered)
        case .nextCupEvent:
            index = cupEventIndex + 1
            guard selection.indices.contains(index), ledger?.cupMatchRecordIDs.count == index else { return nil }
            gameID = selection[index]
            ledger?.reconcileParticipants(available)
        }
        guard let gameIndex = games.firstIndex(where: { $0.id == gameID }) else { return nil }
        let game = games[gameIndex]
        let playing = ledger?.cupParticipants.filter { bySlot[$0.player.id]?.controllerID == $0.controllerID } ?? ordered
        guard let participants = Self.participantsForStart(playing, descriptor: game) else { return nil }
        let modifier = ledger == nil
            ? Self.applicableModifier(candidate, available: modifiers(gameIndex, participants.count)) : nil
        let admissions = participants.reduce(into: [ControllerID: UUID]()) { map, participant in
            map[participant.controllerID] = roster.admissionID(for: participant.controllerID)
        }
        let match = MatchStart(
            id: id, gameID: gameID, title: game.title, startedAt: now, modifier: modifier?.title,
            participants: participants, admissions: admissions, cup: ledger, eventIndex: index,
            seed: seed, modifierID: modifier?.id
        )
        guard results.start(match) else { return nil }
        cup = ledger
        cupEventIndex = index
        return match
    }

    /// Only called for the single publishMatch effect of an accepted receipt.
    public mutating func publish(_ pending: PendingFinish, roster: SessionRoster) {
        let active = pending.participants.compactMap { participant -> PlayerID? in
            guard let owner = roster.member(for: participant.player.id),
                  owner.controllerID == participant.controllerID,
                  pending.admissions[owner.controllerID] == owner.admissionID else { return nil }
            return participant.player.id
        }
        turnOrder.rotateAfterMatch(active: active, winner: pending.outcome.winner)
        cup = pending.ledger
    }

#if DEBUG
    public mutating func installFixture(games: [String], ledger: CupLedger? = nil, event: Int = 0) {
        selection = games
        cup = ledger
        cupEventIndex = event
    }
#endif
}

extension CupLedger {
    public static func starting(id: UUID, games: [String], participants: [GameParticipant]) -> Self {
        let zeros = Dictionary(uniqueKeysWithValues: participants.map { ($0.controllerID, 0) })
        return Self(id: id, games: games, participants: participants, points: zeros, wins: zeros)
    }
}
