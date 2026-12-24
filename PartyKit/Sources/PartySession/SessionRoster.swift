import Foundation
import PartyNet

/// Membership, captaincy and votes are published as a single value. Welcome order
/// follows admissions, including when a new arrival takes a lower numbered slot.
public struct SessionRoster: Equatable, Sendable {
    public private(set) var revision: UInt64 = 0
    /// Last change to a voting seat, independent of display names, marks and bots.
    private(set) var votingRevision: UInt64 = 0
    public private(set) var members: [HostMember] = []
    private var welcomeOrder: [UUID] = []
    private var captainAdmission: UUID?
    public var readyPlayerIDs: Set<PlayerID> = []

    public init() {}

    public var players: [PlayerInfo] { members.map(\.player) }
    public var captainID: PlayerID? {
        members.first { $0.admissionID == captainAdmission }?.player.id
    }

    public func member(for slot: PlayerID) -> HostMember? {
        members.first { $0.player.id == slot }
    }

    public func controllerID(for slot: PlayerID) -> ControllerID? { member(for: slot)?.controllerID }

    public func admissionID(for controller: ControllerID) -> UUID? {
        members.first { $0.controllerID == controller }?.admissionID
    }

    public func accepts(_ command: HostCommand) -> Bool {
        guard command.revision == revision, let owner = member(for: command.playerID) else { return false }
        return owner.player.isConnected && command.controllerID == owner.controllerID
            && command.admissionID == owner.admissionID && command.connectionID == owner.connectionID
    }

    private var connectedHumans: Set<UUID> {
        Set(members.filter { $0.player.isConnected && $0.player.kind == .human }.map(\.admissionID))
    }

    /// A missing revision requires a fresh host run. Do not infer a welcome order from slot order.
    @discardableResult
    public mutating func apply(_ commit: MembershipCommit) -> Bool {
        guard commit.revision == revision &+ 1 else { return false }
        let previousHumans = connectedHumans
        let previousCaptain = captainAdmission
        let arrivals = commit.members.filter { $0.player.kind == .human }.map(\.admissionID)
        welcomeOrder.removeAll { !arrivals.contains($0) }
        for id in arrivals where !welcomeOrder.contains(id) { welcomeOrder.append(id) }
        revision = commit.revision
        members = commit.members
        let connected = connectedHumans
        if !connected.contains(where: { $0 == captainAdmission }) {
            captainAdmission = welcomeOrder.first { connected.contains($0) }
        }
        let replacedConnection = commit.changes.contains { change in
            guard let member = change.current, connected.contains(member.admissionID) else { return false }
            return change.previous?.connectionID != member.connectionID
                || change.previous?.controllerID != member.controllerID
                || change.previous?.admissionID != member.admissionID
        }
        if previousHumans != connected || previousCaptain != captainAdmission || replacedConnection {
            votingRevision = revision
        }
        if previousHumans != connected || previousCaptain != captainAdmission {
            readyPlayerIDs.removeAll()
        }
        return true
    }
}
