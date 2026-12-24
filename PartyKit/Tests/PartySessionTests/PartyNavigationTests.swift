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

private func navigationContext(cupSetupSelection: Int) -> PartyNavigation.Context {
    .init(
        menuLayout: .init(games: (0..<3).map {
            GameDescriptor(id: String($0), title: "Game", summary: "", minimumPlayers: 1, maximumPlayers: 8)
        }),
        cupSetupSelection: cupSetupSelection, selectedCupGameCount: 3, canStart: true,
        historySelection: 1, historyRecordCount: 2
    )
}

// Entry 3 starts the Cup. Entries 0 through 2 are games.
private let context = navigationContext(cupSetupSelection: 3)
private let emptyOutcome = GameOutcome(title: "", subtitle: "", winner: nil, playerOutcomes: [], metrics: [])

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
    let outcome = emptyOutcome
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

@Test(arguments: [2, 3, 5], [HostPhase.gameMenu, .gameOver(emptyOutcome)])
func guestVotesNeverStartFreePlay(humans: Int, phase: HostPhase) {
    let now = ContinuousClock().now
    var flow = navigation(phase, humans: humans)
    for guest in 1..<humans {
        let vote = flow.apply(.select, source: .controller(PlayerID(UInt8(guest))), now: now, context: context)
        #expect(vote == [.requestLayout])
    }
    #expect(flow.readyCount == humans)
    #expect(flow.phase == phase)
    for source in [HostInputSource.controller(PlayerID(0)), .local] {
        var decided = flow
        let start = decided.apply(.select, source: source, now: now, context: context)
        #expect(start == [.startSelectedGame])
    }
}

@Test func guestReadyFromResultsCannotInterruptTheCaptainChoosingAGame() {
    let now = ContinuousClock().now
    var flow = navigation(.gameOver(emptyOutcome), humans: 2)
    let captain = HostInputSource.controller(PlayerID(0))
    let menu = flow.apply(.back, source: captain, now: now, context: context)
    #expect(menu == [.clearPendingModifier, .clearBotDifficulty, .requestLayout, .reconcileBots])

    // The guest tapped READY on the results screen, and the tap arrives after the menu opened.
    let late = flow.apply(.select, source: .controller(PlayerID(1)), now: now, context: context)
    #expect(late == [.requestLayout])
    #expect(flow.phase == .gameMenu)

    let browse = flow.apply(.down, source: captain, now: now, context: context)
    #expect(browse == [.clearBotDifficulty, .requestLayout])
    #expect(flow.menuSelection == 1)
    #expect(flow.readyPlayerIDs.isEmpty)
    let start = flow.apply(.select, source: captain, now: now.advanced(by: .seconds(1)), context: context)
    #expect(start == [.startSelectedGame])
}

@Test func renamePreservesPendingGuestVotesButConnectionReplacementInvalidatesThem() {
    var flow = navigation(.cupSetup, humans: 2)
    let guest = PlayerID(1)
    let vote = PartyControlStatus.ReadyContext(
        revision: flow.readinessRevision, rosterRevision: flow.roster.votingRevision, mode: .cupSelection
    )
    func updateCaptain(_ name: String, reconnect: Bool = false) {
        var members = flow.roster.members
        let old = members[0]
        members[0] = HostMember(
            player: PlayerInfo(id: old.player.id, displayName: name, colorHex: old.player.colorHex,
                               isConnected: true, kind: .human),
            controllerID: old.controllerID, admissionID: old.admissionID,
            connectionID: reconnect ? UUID() : old.connectionID
        )
        flow.roster.apply(.init(revision: flow.roster.revision + 1, previous: flow.roster.members, members: members))
    }
    updateCaptain("Ada")
    #expect(flow.setReady(true, for: guest, vote: vote, context: context) == [.requestLayout])
    updateCaptain("Grace")
    #expect(flow.setReady(false, for: guest, vote: vote, context: context) == [.requestLayout])
    updateCaptain("Grace", reconnect: true)
    #expect(flow.setReady(true, for: guest, vote: vote, context: context).isEmpty)
}

@Test func delayedCupVoteRetainsItsIntentAndCanBeCancelledImmediately() {
    var flow = navigation(.cupSetup, humans: 2)
    let guest = PlayerID(1)
    let vote = PartyControlStatus.ReadyContext(
        revision: flow.readinessRevision, rosterRevision: flow.roster.revision, mode: .cupSelection
    )
    #expect(flow.setReady(true, for: guest, vote: vote, context: context) == [.requestLayout])
    #expect(flow.setReady(true, for: guest, vote: vote, context: context).isEmpty)
    #expect(flow.setReady(false, for: guest, vote: vote, context: context) == [.requestLayout])
    #expect(flow.readyCount == 1)
    flow.clearReadiness()
    #expect(flow.setReady(true, for: guest, vote: vote, context: context).isEmpty)
    let current = PartyControlStatus.ReadyContext(
        revision: flow.readinessRevision, rosterRevision: flow.roster.revision, mode: .cup
    )
    #expect(flow.setReady(true, for: guest, vote: current, context: context) == [.requestLayout, .startCup])
}

@Test func cupVotesWaitForTheCaptainToFinishChoosing() {
    let now = ContinuousClock().now
    let choosing = navigationContext(cupSetupSelection: 1)
    var flow = navigation(.cupSetup)
    for guest in 1...2 {
        let vote = flow.apply(.select, source: .controller(PlayerID(UInt8(guest))), now: now, context: choosing)
        #expect(vote == [.requestLayout])
    }
    #expect(flow.readyCount == 3 && flow.requiredReadyCount == 2)

    // Two ready people remain a majority after this guest withdraws.
    var withdrawn = flow
    let cancel = withdrawn.apply(
        .select, source: .controller(PlayerID(1)), now: now.advanced(by: .seconds(1)), context: context
    )
    #expect(cancel == [.requestLayout])
    #expect(withdrawn.readyCount == withdrawn.requiredReadyCount)

    let start = flow.apply(.select, source: .controller(PlayerID(0)), now: now, context: context)
    #expect(start == [.startCup])
}

@Test func majorityStillAdvancesBetweenCupEvents() {
    var flow = navigation(.cupStandings(emptyOutcome))
    let vote = flow.apply(.select, source: .controller(PlayerID(1)), now: ContinuousClock().now, context: context)
    #expect(vote == [.requestLayout, .startNextCupEvent])
}
