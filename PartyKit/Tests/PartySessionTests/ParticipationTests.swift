import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartySession

@Test func onlyTheOriginalActiveAdmissionMayPlay() {
    let pilot = Pilot()
    var policy = Participation()
    var roster = SessionRoster()
    let match = pilot.start(0, ledger: nil)
    let person = pilot.people[0]
    let seat = person.player.id
    let order = TurnOrder(joinOrder: [seat])
    func join(_ id: Int) {
        let member = HostMember(player: person.player, controllerID: person.controllerID,
                                admissionID: fixtureID(id), connectionID: fixtureID(99))
        roster.apply(MembershipCommit(revision: roster.revision + 1, previous: roster.members, members: [member]))
    }
    join(21)
    let role = policy.role(of: seat, in: match, roster: roster, order: order)
    #expect(role == .active)
    #expect(policy.allowsGame(match.gameID, schema: ControllerScreen.schemaVersion, match: match, role: role))
    #expect(!policy.allowsGame("wrong", schema: ControllerScreen.schemaVersion, match: match, role: role))
    #expect(!policy.allowsGame(match.gameID, schema: .max, match: match, role: role))
    #expect(!policy.allowsSpectator(role))
    policy.eliminate(person.controllerID)
    #expect(policy.role(of: seat, in: match, roster: roster, order: order) == .eliminated)
    join(41)
    let waiting = policy.role(of: seat, in: match, roster: roster, order: order)
    #expect(waiting == .waiting(position: 1))
    #expect(policy.allowsSpectator(waiting))
    #expect(!policy.allowsSpectator(nil))
}

@Test func reactionBoundsAndExpiryAreIndependentOfTimerOrder() throws {
    var policy = Participation()
    let now = ContinuousClock().now
    let emoji = try #require(SpectatorScreenFactory.reactions.first)
    func send(_ index: Int, _ ms: Int) -> Participation.Burst? {
        policy.react(emoji, from: PlayerID(UInt8(index % 8)), id: fixtureID(index), now: now.advanced(by: .milliseconds(ms)))
    }
    let initial = try #require(send(0, 0))
    #expect(send(0, 999) == nil)
    for index in 1...12 { #expect(send(index, index < 8 ? 0 : 1000) != nil) }
    #expect(policy.bursts.count == 12)
    let latest = try #require(policy.bursts.last)
    policy.expire(initial, now: initial.expires)
    #expect(policy.bursts.count == 12)
    policy.expire(latest, now: now.advanced(by: .milliseconds(2799)))
    #expect(policy.bursts.contains(latest))
    policy.expire(latest, now: now.advanced(by: .milliseconds(2800)))
    #expect(!policy.bursts.contains(latest))
}

@Test func votesThrottleResolveAndDisappearWithTheirSeat() {
    var policy = Participation()
    let choices = ["a", "b"].map { GameModifierDescriptor(id: $0, title: $0, detail: "") }
    let now = ContinuousClock().now
    func vote(_ choice: String, _ player: UInt8, _ ms: Int) -> Bool {
        policy.vote(choice, from: PlayerID(player), choices: choices, now: now.advanced(by: .milliseconds(ms)))
    }
    #expect(vote("b", 0, 0))
    #expect(!vote("b", 0, 249))
    #expect(!vote("a", 0, 249))
    #expect(vote("a", 0, 250))
    #expect(vote("b", 1, 250))
    #expect(policy.resolve(choices: choices, seed: 2) == choices[0])
    #expect(policy.resolve(choices: choices, seed: 3) == choices[1])
    policy.expireSeat(PlayerID(1))
    #expect(policy.tallies == ["a": 1])
    policy.beginMatch()
    #expect(policy.votes.isEmpty && policy.tallies.isEmpty)
}
