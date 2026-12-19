import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartySession

private func navigation(_ phase: HostPhase, humans: Int = 3) -> PartyNavigation {
    var flow = PartyNavigation()
    flow.phase = phase
    // One connected bot and one disconnected human follow the voting humans.
    let members = (0..<(humans + 2)).map { index -> HostMember in
        let connected = index != humans + 1
        let kind: PlayerKind = index == humans ? .bot : .human
        let player = PlayerInfo(
            id: PlayerID(UInt8(index)), displayName: "P", colorHex: "#112233",
            isConnected: connected, kind: kind
        )
        return HostMember(
            player: player, controllerID: ControllerID(rawValue: fixtureID(index + 30)),
            admissionID: fixtureID(index + 10), connectionID: connected ? fixtureID(index) : nil
        )
    }
    flow.roster.apply(MembershipCommit(revision: 1, previous: [], members: members))
    return flow
}

private let context = PartyNavigation.Context(
    menuLayout: .init(games: (0..<3).map {
        GameDescriptor(id: String($0), title: "Game", summary: "", minimumPlayers: 1, maximumPlayers: 8)
    }),
    cupSetupSelection: 3, selectedCupGameCount: 3, canStart: true, historySelection: 1, historyRecordCount: 2
)

@Test func menuActionsUseSeparateInclusiveDeadlines() {
    var flow = navigation(.gameMenu)
    let origin = ContinuousClock().now
    func send(_ action: MenuAction, at milliseconds: Int) -> [PartyNavigation.Intent]? {
        flow.apply(action, source: .controller(PlayerID(0)),
                   now: origin.advanced(by: .milliseconds(milliseconds)), context: context)
    }
    #expect(send(.up, at: 0) == [])
    #expect(send(.select, at: 0) == [.startSelectedGame])
    #expect(send(.down, at: 149) == nil)
    #expect(send(.down, at: 150) == [.clearBotDifficulty, .requestLayout])
    #expect(send(.select, at: 749) == nil)
    #expect(send(.select, at: 750) == [.startSelectedGame])
}

@Test func menuAuthorizationAcrossRolesAndScreens() {
    let outcome = GameOutcome(title: "", subtitle: "", winner: nil, playerOutcomes: [], metrics: [])
    let record = CupRecord(id: fixtureID(1), endedAt: .distantPast, gameIDs: [], matchRecordIDs: [], standings: [])
    let phases: [HostPhase] = [.lobby, .gameMenu, .cupSetup, .gameOver(outcome), .cupStandings(outcome),
                               .cupComplete(record), .history, .playing, .finishing(outcome)]
    let now = ContinuousClock().now
    for phase in phases {
        for action in MenuAction.allCases {
            for role in [HostInputSource.local, .controller(PlayerID(0)), .controller(PlayerID(1)),
                         .controller(PlayerID(3)), .controller(PlayerID(4))] {
                var flow = navigation(phase)
                let authorized = flow.apply(action, source: role, now: now, context: context) != nil
                let canVote = [.gameMenu, .cupSetup, .gameOver(outcome), .cupStandings(outcome)].contains(phase)
                let expected = !phase.holdsMatch && (role == .local || role == .controller(PlayerID(0))
                    || (role == .controller(PlayerID(1)) && action == .select && canVote))
                #expect(authorized == expected, "\(phase) \(action) \(role)")
            }
        }
    }
}

@Test func majorityFillAndLocalConfirmation() {
    let now = ContinuousClock().now
    for count in 0...6 {
        let flow = navigation(.lobby, humans: count)
        #expect(flow.requiredReadyCount == (count == 0 ? 0 : count / 2 + 1))
    }
    var flow = navigation(.cupSetup, humans: 4)
    let direct = flow.apply(.select, source: .local, now: now, context: context)
    #expect(direct == [])
    let first = flow.apply(.select, source: .controller(PlayerID(1)), now: now, context: context)
    #expect(first == [.requestLayout])
    let second = flow.apply(.select, source: .controller(PlayerID(2)), now: now, context: context)
    #expect(second == [.requestLayout, .startCup])
    flow.phase = .lobby
    #expect(flow.lobbyRequest(.setBotFillTarget(99), from: PlayerID(0), configuredCount: 0, currentTarget: 0) == .fill(7))
    #expect(flow.lobbyRequest(.setBotFillTarget(2), from: PlayerID(1), configuredCount: 0, currentTarget: 0) == nil)
    #expect(flow.lobbyRequest(.setBotFillTarget(2), from: PlayerID(0), configuredCount: 3, currentTarget: 0) == nil)
    #expect(flow.lobbyRequest(.selectMark(.star), from: PlayerID(4), configuredCount: 0, currentTarget: 0) == nil)
    #expect(flow.desiredBots(configuredCount: 0, target: 7) == 4)
    #expect(flow.desiredBots(configuredCount: 2, target: 7) == 2)
    #expect(!flow.mayClearHistory(from: .controller(PlayerID(0)), confirmed: true))
    #expect(!flow.mayClearHistory(from: .local, confirmed: false))
    #expect(flow.mayClearHistory(from: .local, confirmed: true))
}
