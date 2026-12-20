import Foundation
import PartyBoxCore

/// A run owns the screen. A party can span multiple runs after overload recovery.
public struct SessionScope: Hashable, Sendable {
    public let party: UUID
    public let run: UUID

    public init(party: UUID, run: UUID) {
        self.party = party
        self.run = run
    }
}

/// The match record ID is reserved on start and doubles as the finish operation ID.
/// Other history operations (load, clear and drain) get their own IDs on submission.
public struct FinishID: Hashable, Sendable {
    public let scope: SessionScope
    public let match: UUID

    public init(scope: SessionScope, match: UUID) {
        self.scope = scope
        self.match = match
    }
}

public struct FinishBatch: Equatable, Sendable {
    public let id: FinishID
    public let match: MatchRecord
    public let cup: CupRecord?

    public init(scope: SessionScope, match: MatchRecord, cup: CupRecord?) {
        id = FinishID(scope: scope, match: match.id)
        self.match = match
        self.cup = cup
    }

    /// A retry may have a different timestamp or localized title. Never score a different result.
    public func agreesWithResult(of stored: MatchRecord) -> Bool {
        match.id == stored.id && match.gameID == stored.gameID && match.participants == stored.participants
            && match.modifierTitle == stored.modifierTitle && match.metrics == stored.metrics
    }
}

/// A duplicate carries the original stored value, even if the proposed winner differs.
public enum FinishReceipt: Equatable, Sendable {
    case match(FinishID, MatchRecord, JSONRecordAppendResult)
    case cup(FinishID, CupRecord, JSONRecordAppendResult)

    public var id: FinishID {
        switch self {
        case .match(let id, _, _), .cup(let id, _, _): id
        }
    }
}
