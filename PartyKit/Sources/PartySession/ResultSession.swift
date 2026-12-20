import Foundation
import PartyBoxCore
import PartyNet

public enum ResultReference: Equatable, Sendable {
    case match(UUID)
    case cup(UUID)
}

public struct ResultRecipient: Equatable, Sendable {
    public let controller: ControllerID
    public let admission: UUID
    public let connection: UUID

    public init(controller: ControllerID, admission: UUID, connection: UUID) {
        self.controller = controller
        self.admission = admission
        self.connection = connection
    }
}

public enum ResultEffect: Equatable, Sendable {
    case deliver(ResultReference)
    case matchConflict
    case publishMatch(PendingFinish)
    case publishCup(CupRecord)
}

/// Archive contents live in the writer. Keep only bounded entitlement and connection state here.
public struct ResultSession: Sendable {
    private struct Replay: Sendable {
        let reference: ResultReference
        var queued: [ControllerID: UUID] = [:]
    }

    private struct Admission: Hashable, Sendable {
        let controller: ControllerID
        let id: UUID
    }

    private struct CupReplay: Sendable {
        let controllers: Set<ControllerID>
        var replay: Replay
    }

    private var matches: [Admission: [Replay]] = [:]
    private var cups: [CupReplay] = []
    private var awaitingCup = false
    public private(set) var scope: SessionScope?
    public private(set) var progress = MatchProgress.idle

    public init(scope: SessionScope? = nil) {
        self.scope = scope
    }

    public mutating func changeScope(to next: SessionScope?) {
        guard next != scope else { return }
        matches.removeAll()
        if next?.party != scope?.party {
            cups.removeAll()
            progress = .idle
            awaitingCup = false
        } else if case .playing = progress {
            progress = .idle
        }
        // A pending batch remains eligible to register a Cup during automatic recovery.
        // The recovery load is ordered behind its final receipt.
        scope = next
    }

    @discardableResult
    public mutating func start(_ match: MatchStart) -> Bool {
        guard case .idle = progress, match.id.scope == scope else { return false }
        progress = .playing(match)
        return true
    }

    public mutating func finish(
        _ id: FinishID, outcome: GameOutcome, endedAt: Date, livePlayers: [ControllerID: PlayerInfo]
    ) -> PendingFinish? {
        guard id.scope == scope else { return nil }
        return progress.finish(id, outcome: outcome, endedAt: endedAt, livePlayers: livePlayers)
    }

    public mutating func receive(
        _ receipt: FinishReceipt, admissions: [ControllerID: UUID]
    ) -> [ResultEffect] {
        guard case .finishing(let pending) = progress,
              receipt.id == pending.batch.id, receipt.id.scope.party == scope?.party else { return [] }
        let current = receipt.id.scope == scope
        var effects: [ResultEffect] = []
        switch receipt {
        case let .match(_, record, result):
            guard !awaitingCup, record.id == pending.batch.match.id else { return [] }
            guard result.wasInserted || pending.batch.agreesWithResult(of: record) else {
                progress = .idle
                return current ? [.matchConflict] : []
            }
            awaitingCup = pending.batch.cup != nil
            if !awaitingCup { progress = .idle }
            guard current else { return [] }
            if result.wasInserted {
                let reference = ResultReference.match(record.id)
                for participant in pending.participants {
                    let controller = participant.controllerID
                    guard let id = pending.admissions[controller], admissions[controller] == id else { continue }
                    let key = Admission(controller: controller, id: id)
                    var window = matches[key, default: []]
                    if window.count == 8 { window.removeFirst() }
                    window.append(Replay(reference: reference))
                    matches[key] = window
                }
                effects.append(.deliver(reference))
                effects.append(.publishMatch(pending))
            } else {
                let batch = FinishBatch(scope: receipt.id.scope, match: record, cup: pending.batch.cup)
                effects.append(.publishMatch(PendingFinish(
                    batch: batch, outcome: pending.outcome, participants: pending.participants,
                    admissions: pending.admissions, ledger: pending.ledger
                )))
            }
        case let .cup(_, record, result):
            guard awaitingCup, record.id == pending.batch.cup?.id else { return [] }
            awaitingCup = false
            progress = .idle
            if result.wasInserted {
                let reference = ResultReference.cup(record.id)
                cups.append(CupReplay(
                    controllers: Set(record.standings.map(\.controllerID)), replay: Replay(reference: reference)
                ))
                if cups.count > 8 { cups.removeFirst() }
                if current { effects.append(.deliver(reference)) }
            }
            if current { effects.append(.publishCup(record)) }
        }
        return effects
    }

    public mutating func expire(_ controller: ControllerID, keeping admission: UUID?) {
        matches = matches.filter { $0.key.controller != controller || $0.key.id == admission }
    }

    public mutating func cleared(matches didClearMatches: Bool, cups didClearCups: Bool) {
        if didClearMatches { matches.removeAll() }
        if didClearCups { cups.removeAll() }
    }

    /// Lifetime is the welcomed connection, even if the sender drains and is recreated.
    public mutating func claim(for recipient: ResultRecipient) -> [ResultReference] {
        let controller = recipient.controller
        let key = Admission(controller: controller, id: recipient.admission)
        var results: [ResultReference] = []
        if var list = matches[key] {
            for i in list.indices where list[i].queued[controller] != recipient.connection {
                list[i].queued[controller] = recipient.connection
                results.append(list[i].reference)
            }
            matches[key] = list
        }
        for i in cups.indices where cups[i].controllers.contains(controller)
            && cups[i].replay.queued[controller] != recipient.connection {
            cups[i].replay.queued[controller] = recipient.connection
            results.append(cups[i].replay.reference)
        }
        return results
    }
}
