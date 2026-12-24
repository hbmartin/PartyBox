import Foundation
import PartyBoxCore
import PartyNet

/// A private screen is valid for one match, recipient and membership revision.
public struct MatchScreen: Sendable {
    public let match: FinishID
    public let revision: UInt64
    public let owner: HostMember
    public let screen: ControllerScreen

    public init(match: FinishID, revision: UInt64, owner: HostMember, screen: ControllerScreen) {
        self.match = match
        self.revision = revision
        self.owner = owner
        self.screen = screen
    }
}

/// Captured once for a view evaluation or delivery turn. Roster and layout
/// remain separate messages in the v5 protocol.
public struct PartyProjection: Sendable {
    public let flow: PartyNavigation
    public let series: MatchSeries
    public let match: MatchStart?
    public let participation: Participation
    public let games: [GameDescriptor]
    public let menuLayout: HostMenuLayout
    public let modifiers: [GameModifierDescriptor]
    public let cupSetupSelection: Int
    public let botFillTarget: Int
    public let difficulty: String
    public let botDifficultyChange: String?
    public let nextModifier: String?
    private let availableCount: Int

    public init(
        flow: PartyNavigation, series: MatchSeries, games: [GameDescriptor],
        match: MatchStart? = nil, participation: Participation = Participation(),
        modifiers: [GameModifierDescriptor] = [], cupSetupSelection: Int = 0,
        readyBots: [ControllerID: PlayerID] = [:], botFillTarget: Int = 0,
        difficulty: String = "NORMAL", botDifficultyChange: String? = nil, nextModifier: String? = nil
    ) {
        self.flow = flow
        self.series = series
        self.games = games
        self.menuLayout = HostMenuLayout(games: games)
        self.match = match
        self.participation = participation
        self.modifiers = modifiers
        self.cupSetupSelection = cupSetupSelection
        self.botFillTarget = botFillTarget
        self.difficulty = difficulty
        self.botDifficultyChange = botDifficultyChange
        self.nextModifier = nextModifier
        self.availableCount = MatchSeries.available(in: flow.roster, readyBots: readyBots).count
    }

    public var phase: HostPhase { flow.phase }
    public var menuSelection: Int { flow.menuSelection }
    public var captainID: PlayerID? { flow.captainID }
    public var readyPlayerIDs: Set<PlayerID> { flow.readyPlayerIDs }
    public var readyCount: Int { flow.readyCount }
    public var requiredReadyCount: Int { flow.requiredReadyCount }
    public var players: [PlayerInfo] { flow.roster.players }
    public var activeBotCount: Int { players.count { $0.isConnected && $0.kind == .bot } }
    public var connectedHumanCount: Int { players.count { $0.isConnected && $0.kind == .human } }
    public var selectedCupGameIDs: [String] { series.selection }
    public var cupEventIndex: Int { series.cupEventIndex }
    public var menuItems: [String] { menuLayout.mainEntries.map(\.title) }
    public var menuDetails: [String] { menuLayout.mainEntries.map(\.detail) }
    public var cupSetupItems: [String] {
        let ids = Set(selectedCupGameIDs)
        return menuLayout.cupEntries.map { $0.title(selectedIDs: ids) }
    }
    public var cupSetupDetails: [String] {
        menuLayout.cupEntries.map { $0.detail(selectedCount: selectedCupGameIDs.count) }
    }
    public var cupLeaderboard: [CupStandingRecord] {
        let live = Dictionary(uniqueKeysWithValues: flow.roster.members.map { ($0.controllerID, $0.player) })
        return series.cup?.standings(livePlayers: live) ?? []
    }
    public var canStart: Bool {
        switch phase {
        case .lobby: return players.contains(where: \.isConnected)
        case .cupSetup: return selectedCupGameIDs.count == 3 && availableCount > 0
        case .cupStandings: return cupEventIndex + 1 < selectedCupGameIDs.count
        case .gameMenu, .gameOver:
            guard games.indices.contains(menuSelection) else {
                return menuSelection == menuLayout.cupMenuIndex && availableCount > 0
            }
            return availableCount >= games[menuSelection].minimumPlayers
        case .playing, .finishing, .cupComplete, .history: return false
        }
    }

    public func role(for playerID: PlayerID) -> PlayerRole? {
        guard phase == .playing, let match else { return nil }
        return participation.role(of: playerID, in: match, roster: flow.roster, order: series.turnOrder)
    }

    public func layout(for playerID: PlayerID, capture: MatchScreen? = nil) -> PartyBoxCore.ControllerLayout {
        switch phase {
        case .lobby:
            return lobbyLayout(for: playerID)
        case .gameMenu:
            return .menu(.init(
                items: menuItems,
                details: menuDetails,
                selected: menuSelection,
                control: controlStatus(for: playerID)
            ))
        case .cupSetup:
            return .menu(.init(
                kind: .cupSetup,
                items: cupSetupItems,
                details: cupSetupDetails,
                selected: cupSetupSelection,
                control: controlStatus(for: playerID)
            ))
        case .history: return .historyNavigation
        case .finishing(let outcome):
            return .gameOver(.init(
                title: outcome.title, subtitle: "Saving results…", control: controlStatus(for: playerID)
            ))
        case .gameOver(let outcome):
            return .gameOver(.init(
                title: outcome.title,
                subtitle: outcome.subtitle,
                nextUp: nextModifier,
                control: controlStatus(for: playerID),
                botDifficultyChange: botDifficultyChange
            ))
        case .cupStandings:
            let leaders = cupLeaderboard.filter { $0.rank == 1 }
            let subtitle: String
            if let leader = leaders.first {
                subtitle = leaders.count == 1
                    ? "\(leader.displayName) leads with \(leader.points) points"
                    : "\(leaders.count) players tied for the lead with \(leader.points) points"
            } else {
                subtitle = "Party Cup continues"
            }
            return .gameOver(.init(
                title: "EVENT \(cupEventIndex + 1) COMPLETE",
                subtitle: subtitle,
                nextUp: selectedCupGameIDs.indices.contains(cupEventIndex + 1)
                    ? games.first(where: { $0.id == selectedCupGameIDs[cupEventIndex + 1] })?.title
                    : nil,
                control: controlStatus(for: playerID)
            ))
        case .cupComplete(let record):
            let own = record.standings.first { standing in
                flow.roster.controllerID(for: playerID) == standing.controllerID
            }
            let title: String
            if own?.rank == 1 {
                title = record.champions.count > 1 ? "YOU SHARE THE PARTY CUP TITLE" : "YOU WON THE PARTY CUP"
            } else {
                title = "PARTY CUP COMPLETE"
            }
            return .gameOver(.init(
                title: title,
                subtitle: own.map { "#\($0.rank)  •  \($0.points) POINTS  •  \($0.eventWins) EVENT WINS" } ?? "See the final standings on the TV",
                control: controlStatus(for: playerID)
            ))
        case .playing:
            guard let match, games.indices.contains(menuSelection),
                  games[menuSelection].id == match.gameID else { return lobbyLayout(for: playerID) }
            let game = games[menuSelection]
            let role = role(for: playerID) ?? .waiting(position: 1)
            let screen: ControllerScreen
            if role == .active {
                guard let capture, capture.match == match.id, capture.revision == flow.roster.revision,
                      capture.owner == flow.roster.member(for: playerID) else {
                    return unavailableGameLayout(gameID: game.id)
                }
                screen = capture.screen
            } else {
                screen = SpectatorScreenFactory.make(
                    game: game,
                    state: .init(
                        role: role, choices: modifiers, tallies: participation.tallies,
                        selection: participation.votes[playerID]
                    )
                )
            }
            guard let payload = try? PartyBoxWireCodec.encode(screen) else { return unavailableGameLayout(gameID: game.id) }
            return .game(.init(gameID: game.id, payload: payload))
        }
    }

    public func lobbyLayout(for playerID: PlayerID) -> PartyBoxCore.ControllerLayout {
        .lobby(.init(
            captainID: captainID,
            isCaptain: playerID == captainID,
            botFillTarget: botFillTarget,
            activeBotCount: activeBotCount,
            maximumBotCount: PartyBoxRuntimeLimits.maximumLobbyBots,
            botDifficulty: difficulty
        ))
    }

    private var readyMode: PartyControlStatus.ReadyMode? {
        switch phase {
        case .gameMenu, .gameOver: .freePlay
        case .cupSetup: cupSetupSelection == menuLayout.cupStartIndex ? .cup : .cupSelection
        case .cupStandings: .cup
        default: nil
        }
    }

    public var readyStatus: String {
        guard let readyMode, canToggleReadiness else { return "" }
        let summary = readyMode.summary(ready: readyCount, required: requiredReadyCount)
        if readyMode == .cupSelection { return summary + "  •  HIGHLIGHT START PARTY CUP" }
        if readyMode == .cup && readyCount < requiredReadyCount { return summary }
        return summary + "  •  CAPTAIN CAN START NOW"
    }

    public func controlStatus(for playerID: PlayerID) -> PartyControlStatus {
        let isReady = readyPlayerIDs.contains(playerID)
        // A majority reached while the captain was still choosing doesn't start the Cup later by itself.
        let hasSpentVote = isReady && readyCount >= requiredReadyCount
        let voteCanStart = !hasSpentVote
            && flow.majorityStarts(menuLayout: menuLayout, cupSetupSelection: cupSetupSelection)
        return PartyControlStatus(
            captainID: captainID,
            isCaptain: playerID == captainID,
            isReady: isReady,
            readyCount: readyCount,
            requiredReadyCount: requiredReadyCount,
            canToggleReady: playerID != captainID && canToggleReadiness && players.contains {
                $0.id == playerID && $0.kind == .human && $0.isConnected
            },
            captainStarts: canToggleReadiness && !voteCanStart,
            readyMode: readyMode,
            readyContext: canToggleReadiness ? readyMode.map {
                .init(revision: flow.readinessRevision, rosterRevision: flow.roster.votingRevision, mode: $0)
            } : nil,
            showsReadySummary: connectedHumanCount > 1 && canToggleReadiness
        )
    }

    private var canToggleReadiness: Bool {
        guard canStart else { return false }
        switch phase {
        case .gameMenu:
            return games.indices.contains(menuSelection)
        case .cupSetup, .gameOver, .cupStandings:
            return true
        case .lobby, .playing, .finishing, .history, .cupComplete:
            return false
        }
    }

    public func unavailableGameLayout(gameID: String) -> PartyBoxCore.ControllerLayout {
        let screen = ControllerScreen(
            accessibilityID: "controller.layout.unavailable",
            accentColorHex: "#FF9F0A",
            components: [
                .text(.init(id: "unavailable", text: "CONTROLLER UNAVAILABLE", style: .title)),
                .text(.init(id: "detail", text: "This game sent a controller screen that was too large.", style: .body)),
            ]
        )
        return .game(.init(gameID: gameID, payload: (try? PartyBoxWireCodec.encode(screen)) ?? Data()))
    }

}
