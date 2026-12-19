import Foundation
import Testing
@testable import PartyNet
@testable import PartySession

private func occupant(
    _ seat: UInt8, _ admission: Int, connection: Int?, kind: PlayerKind = .human, name: String = "Peer"
) -> HostMember {
    HostMember(
        player: PlayerInfo(id: PlayerID(seat), displayName: name, colorHex: "#123456",
                           isConnected: connection != nil, kind: kind),
        controllerID: ControllerID(rawValue: fixtureID(admission + 100)),
        admissionID: fixtureID(admission), connectionID: connection.map(fixtureID)
    )
}

@Test func committedWelcomeOrderSurvivesPromotionReplacementAndSlotReuse() {
    var roster = SessionRoster()
    func commit(_ members: [HostMember]) {
        let update = MembershipCommit(revision: roster.revision + 1, previous: roster.members, members: members)
        let applied = roster.apply(update)
        #expect(applied)
    }
    let captain = occupant(2, 1, connection: 11)
    let next = occupant(1, 2, connection: 12)
    let third = occupant(0, 3, connection: 13)
    commit([captain])
    #expect(roster.captainID == PlayerID(2))
    commit([next, captain])
    commit([third, next, captain])
    roster.readyPlayerIDs.insert(PlayerID(0))
    let bot = occupant(3, 4, connection: 14, kind: .bot)
    let replacement = occupant(2, 1, connection: 15, name: "New name")
    commit([third, next, replacement, bot])
    #expect(roster.readyPlayerIDs == [PlayerID(0)])
    #expect(roster.captainID == PlayerID(2))
    commit([third, next, occupant(2, 1, connection: nil), bot])
    #expect(roster.captainID == PlayerID(1))
    #expect(roster.readyPlayerIDs.isEmpty)
    commit([third, next, captain, bot])
    #expect(roster.captainID == PlayerID(1))
    commit([third, occupant(1, 5, connection: 16), captain, bot])
    #expect(roster.captainID == PlayerID(2))
    commit([bot])
    #expect(roster.captainID == nil)
    commit([captain, bot])
    #expect(roster.captainID == PlayerID(2))
}

@Test func delayedCommandsRequireEveryIdentityAndAGapCannotCommit() {
    var roster = SessionRoster()
    let owner = occupant(1, 2, connection: 5)
    roster.apply(MembershipCommit(revision: 1, previous: [], members: [owner]))
    func command(revision: UInt64 = 1, admission: Int = 2, connection: Int = 5) -> HostCommand {
        HostCommand(revision: revision, playerID: owner.player.id, controllerID: owner.controllerID,
                    admissionID: fixtureID(admission), connectionID: fixtureID(connection), payload: Data())
    }
    #expect(roster.accepts(command()))
    #expect(!roster.accepts(command(revision: 0)))
    #expect(!roster.accepts(command(admission: 7)))
    #expect(!roster.accepts(command(connection: 4)))
    let original = roster
    let accepted = roster.apply(MembershipCommit(revision: 3, previous: [owner], members: []))
    #expect(!accepted)
    #expect(roster == original)
    roster.apply(MembershipCommit(revision: 2, previous: [owner], members: [occupant(1, 9, connection: 10)]))
    #expect(!roster.accepts(command(revision: 2)))
}
