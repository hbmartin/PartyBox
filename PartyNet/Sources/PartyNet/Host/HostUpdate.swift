import Foundation

/// The owner of one slot at a committed roster revision. Grace keeps the admission
/// while retiring its connection. No transport tokens cross this boundary.
public struct HostMember: Equatable, Sendable {
    public let player: PlayerInfo
    public let controllerID: ControllerID
    public let admissionID: UUID
    public let connectionID: UUID?
    public let isLocal: Bool

    public init(player: PlayerInfo, controllerID: ControllerID, admissionID: UUID, connectionID: UUID?, isLocal: Bool = false) {
        self.player = player
        self.controllerID = controllerID
        self.admissionID = admissionID
        self.connectionID = connectionID
        self.isLocal = isLocal
    }
}

public struct MembershipCommit: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let previous: HostMember?
        public let current: HostMember?

        public var displaced: HostMember? {
            guard let previous, let current, previous.admissionID != current.admissionID else { return nil }
            return previous
        }
    }

    public let revision: UInt64
    public let members: [HostMember]
    public let changes: [Change]

    public init(revision: UInt64, previous: [HostMember], members: [HostMember]) {
        self.revision = revision
        self.members = members
        let slots = Set(previous.map(\.player.id)).union(members.map(\.player.id))
        self.changes = slots.sorted().compactMap { slot in
            let old = previous.first { $0.player.id == slot }
            let new = members.first { $0.player.id == slot }
            return old == new ? nil : Change(previous: old, current: new)
        }
    }
}

/// Captured on acceptance, before a later welcome can reassign the connection or seat.
public struct HostCommand: Equatable, Sendable {
    public let revision: UInt64
    public let playerID: PlayerID
    public let controllerID: ControllerID
    public let admissionID: UUID
    public let connectionID: UUID
    public let payload: Data
}

public enum HostUpdate: Equatable, Sendable {
    case membership(MembershipCommit)
    case command(HostCommand)
    case failure(String)
}
