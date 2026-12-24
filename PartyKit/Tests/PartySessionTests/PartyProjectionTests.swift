import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartySession

@Test func privateScreensRequireTheSameOwnerRevisionAndMatch() throws {
    let pilot = Pilot()
    let start = pilot.start(0, ledger: nil)
    let game = GameDescriptor(id: start.gameID, title: "Game", summary: "Test", minimumPlayers: 1, maximumPlayers: 8)
    let members = pilot.players.enumerated().map { i, person in
        HostMember(player: person.player, controllerID: person.controllerID,
                   admissionID: fixtureID(21 + i), connectionID: fixtureID(31 + i))
    }
    var flow = PartyNavigation()
    var series = MatchSeries()
    let commit = MembershipCommit(revision: 1, previous: [], members: members)
    flow.roster.apply(commit)
    series.observe(commit)
    let lobby = PartyProjection(flow: flow, series: series, games: [game])
    let seat = members[0].player.id
    #expect(lobby.captainID == seat)
    #expect(lobby.canStart)
    guard case .lobby(let controls) = lobby.layout(for: seat) else {
        Issue.record("Missing lobby")
        return
    }
    #expect(controls.isCaptain && controls.captainID == seat)
    flow.phase = .playing
    let snapshot = PartyProjection(flow: flow, series: series, games: [game], match: start)
    let screen = ControllerScreen(accessibilityID: "private", accentColorHex: "#123456", components: [])
    let capture = MatchScreen(match: start.id, revision: 1, owner: members[0], screen: screen)
    guard case .game(let envelope) = snapshot.layout(for: seat, capture: capture) else {
        Issue.record("Missing game")
        return
    }
    let decoded = try PartyBoxWireCodec.decode(ControllerScreen.self, from: envelope.payload)
    #expect(decoded == screen)
    let stale = MatchScreen(match: start.id, revision: 0, owner: members[0], screen: screen)
    let other = MatchScreen(match: pilot.start(0, ledger: nil, offset: 1).id, revision: 1, owner: members[0], screen: screen)
    for rejected in [
        snapshot.layout(for: members[1].player.id, capture: capture),
        snapshot.layout(for: seat, capture: stale),
        snapshot.layout(for: seat, capture: other),
    ] {
        guard case .game(let unavailable) = rejected else {
            Issue.record("Missing fallback game layout")
            continue
        }
        #expect(unavailable.gameID == start.gameID)
        let fallback = try PartyBoxWireCodec.decode(ControllerScreen.self, from: unavailable.payload)
        #expect(fallback.accessibilityID == "controller.layout.unavailable")
        #expect(fallback != screen)
    }
    #expect(lobby.phase == .lobby)
}

@Test func firstWelcomeThroughFreePlayReplayAndStop() throws {
    let pilot = Pilot()
    let games = [GameDescriptor(id: "pong", title: "Pong", summary: "", minimumPlayers: 1, maximumPlayers: 8)]
    var flow = PartyNavigation()
    var series = MatchSeries()
    var results = ResultSession(scope: pilot.scope)
    var visible: [HostPhase] = []
    func snapshot() -> PartyProjection {
        let state = PartyProjection(flow: flow, series: series, games: games)
        visible.append(state.phase)
        return state
    }
    let members = pilot.players.enumerated().map { i, person in
        HostMember(player: person.player, controllerID: person.controllerID,
                   admissionID: fixtureID(21 + i), connectionID: fixtureID(31 + i))
    }
    #expect(!snapshot().canStart)
    for index in members.indices {
        let commit = MembershipCommit(revision: UInt64(index + 1), previous: flow.roster.members,
                                      members: Array(members.prefix(index + 1)))
        flow.roster.apply(commit)
        series.observe(commit)
    }
    let now = ContinuousClock().now
    func select(_ time: ContinuousClock.Instant) -> [PartyNavigation.Intent]? {
        let state = snapshot()
        return flow.apply(.select, source: .controller(PlayerID(0)), now: time, context: .init(
            menuLayout: state.menuLayout, cupSetupSelection: 0, selectedCupGameCount: 0,
            canStart: state.canStart, historySelection: 0, historyRecordCount: 0
        ))
    }
    #expect(select(now) == [.clearBotDifficulty, .requestLayout, .reconcileBots])
    #expect(select(now.advanced(by: .seconds(1))) == [.startSelectedGame])
    let id = FinishID(scope: pilot.scope, match: fixtureID(40))
    let start = series.start(.freePlay("pong"), id: id, at: .distantPast, seed: 42,
                             games: games, roster: flow.roster, readyBots: [:],
                             candidate: nil, modifiers: { _, _ in [] }, results: &results)
    try #require(start != nil)
    flow.phase = .playing
    _ = snapshot()
    let pending = results.finish(id, outcome: pilot.outcome, endedAt: .distantPast, livePlayers: [:])
    let match = try #require(pending?.batch.match)
    flow.phase = .finishing(pilot.outcome)
    #expect(!snapshot().canStart)
    for effect in results.receive(.match(id, match, .inserted), admissions: pilot.admissions) {
        if case .publishMatch(let finish) = effect {
            series.publish(finish, roster: flow.roster)
            flow.phase = .gameOver(finish.outcome)
        }
    }
    guard case .gameOver(let screen) = snapshot().layout(for: PlayerID(0)) else {
        Issue.record("Expected the result on the phone")
        return
    }
    #expect(screen.title == pilot.outcome.title)
    let returning = ResultRecipient(controller: members[1].controllerID, admission: members[1].admissionID,
                                    connection: fixtureID(99))
    let replay = results.claim(for: returning)
    #expect(replay == [.match(id.match)])
    results.changeScope(to: nil)
    flow.reset()
    series = MatchSeries()
    let stopped = snapshot()
    #expect(stopped.players.isEmpty)
    let afterStop = results.claim(for: returning)
    #expect(afterStop.isEmpty)
    #expect(visible == [.lobby, .lobby, .gameMenu, .playing, .finishing(pilot.outcome), .gameOver(pilot.outcome), .lobby])
}

@Test func phonesLearnWhenOnlyTheCaptainCanStart() {
    let pilot = Pilot()
    let games = pilot.games.map {
        GameDescriptor(id: $0, title: $0, summary: "", minimumPlayers: 1, maximumPlayers: 8)
    }
    let members = pilot.players.enumerated().map { i, person in
        HostMember(player: person.player, controllerID: person.controllerID,
                   admissionID: fixtureID(21 + i), connectionID: fixtureID(31 + i))
    }
    var flow = PartyNavigation()
    flow.roster.apply(MembershipCommit(revision: 1, previous: [], members: members))
    var series = MatchSeries()
    for game in games { series.toggle(game) }
    func guest(_ phase: HostPhase, cupSetupSelection: Int = 0) -> PartyControlStatus {
        flow.phase = phase
        return PartyProjection(flow: flow, series: series, games: games, cupSetupSelection: cupSetupSelection)
            .controlStatus(for: PlayerID(1))
    }
    for status in [guest(.gameMenu), guest(.gameOver(pilot.outcome)), guest(.cupSetup, cupSetupSelection: 2)] {
        #expect(status.canToggleReady && status.captainStarts)
    }
    for status in [guest(.cupSetup, cupSetupSelection: 3), guest(.cupStandings(pilot.outcome))] {
        #expect(status.canToggleReady && !status.captainStarts)
    }
    #expect(!guest(.lobby).captainStarts)
}

@Test func readyPhonesLearnTheCaptainMustStartACupWithAnEarlierMajority() {
    let games = (0..<3).map {
        GameDescriptor(id: String($0), title: "Game", summary: "", minimumPlayers: 1, maximumPlayers: 8)
    }
    let members = (0..<4).map { index in
        HostMember(
            player: PlayerInfo(id: PlayerID(UInt8(index)), displayName: "P", colorHex: "#112233"),
            controllerID: ControllerID(rawValue: fixtureID(index + 10)),
            admissionID: fixtureID(index + 20), connectionID: fixtureID(index + 30)
        )
    }
    var flow = PartyNavigation()
    flow.roster.apply(MembershipCommit(revision: 1, previous: [], members: members))
    flow.phase = .cupSetup
    var series = MatchSeries()
    func snapshot(selection: Int = 3) -> PartyProjection {
        PartyProjection(flow: flow, series: series, games: games, cupSetupSelection: selection)
    }
    func checkHidden() {
        #expect(snapshot().readyStatus.isEmpty)
        for id in [PlayerID(0), PlayerID(1)] {
            let status = snapshot().controlStatus(for: id)
            #expect(!status.showsReadySummary)
            #expect(status.readyContext == nil)
        }
    }
    checkHidden()
    flow.phase = .gameMenu
    for entry in [games.count, games.count + 1] {
        flow.menuSelection = entry
        checkHidden()
    }
    flow.menuSelection = 0
    flow.phase = .cupSetup
    for game in games { series.toggle(game) }
    func status(_ guest: UInt8, ready: Set<PlayerID>) -> PartyControlStatus {
        flow.readyPlayerIDs = ready
        // Entry 3 starts the Cup.
        return PartyProjection(flow: flow, series: series, games: games, cupSetupSelection: 3)
            .controlStatus(for: PlayerID(guest))
    }
    // The captain and one guest are two of the three votes needed, so another vote starts the Cup.
    let waiting = status(1, ready: [PlayerID(1)])
    #expect(waiting.showsReadySummary)
    #expect(waiting.selectCommand == .vote(false, context: .init(
        revision: flow.readinessRevision, rosterRevision: 1, mode: .cup
    )))
    #expect(snapshot().readyStatus == "2 READY  •  3 REQUIRED")
    #expect(waiting.isReady && waiting.readyCount < waiting.requiredReadyCount)
    #expect(!waiting.captainStarts)

    let majority: Set<PlayerID> = [PlayerID(1), PlayerID(2)]
    let ready = status(1, ready: majority)
    #expect(snapshot().readyStatus.hasSuffix("CAPTAIN CAN START NOW"))
    #expect(snapshot(selection: 1).readyStatus.hasSuffix("HIGHLIGHT START PARTY CUP"))
    #expect(ready.captainStarts)
    // The remaining guest can still start the Cup by voting.
    let undecided = status(3, ready: majority)
    #expect(undecided.canToggleReady && !undecided.captainStarts)
    #expect(undecided.selectCommand == .vote(true, context: .init(
        revision: flow.readinessRevision, rosterRevision: 1, mode: .cup
    )))
    flow.phase = .gameMenu
    flow.readyPlayerIDs.insert(PlayerID(3))
    #expect(snapshot().readyStatus == "4 READY  •  CAPTAIN CAN START NOW")
    #expect(snapshot().controlStatus(for: PlayerID(1)).readySummary == "4 READY")
    #expect(snapshot().controlStatus(for: PlayerID(0)).selectCommand == .menu(.select))
}
