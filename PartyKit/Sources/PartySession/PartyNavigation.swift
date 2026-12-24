import Foundation
import PartyBoxCore
import PartyNet

public enum HostPhase: Equatable, Sendable {
    case lobby
    case gameMenu
    case cupSetup
    case playing
    case finishing(GameOutcome)
    case gameOver(GameOutcome)
    case cupStandings(GameOutcome)
    case cupComplete(CupRecord)
    case history

    public var holdsMatch: Bool {
        switch self {
        case .playing, .finishing: true
        default: false
        }
    }
}

public enum HostInputSource: Equatable, Sendable {
    case local
    case controller(PlayerID)
}

public struct HostMenuLayout: Sendable {
    public enum MainEntry: Sendable {
        case game(GameDescriptor)
        case cup
        case history

        public var title: String {
            switch self {
            case .game(let game): game.title
            case .cup: "PARTY CUP"
            case .history: "HISTORY & LEADERBOARD"
            }
        }

        public var detail: String {
            switch self {
            case .game(let game): game.summary
            case .cup: "Captain picks three events  •  One champion"
            case .history: "All-time results and match details"
            }
        }
    }

    public enum CupEntry: Sendable {
        case game(GameDescriptor)
        case start

        public func title(selectedIDs: Set<String>) -> String {
            switch self {
            case .game(let game):
                return selectedIDs.contains(game.id) ? "✓  \(game.title)" : "○  \(game.title)"
            case .start: return "START PARTY CUP"
            }
        }

        public func detail(selectedCount: Int) -> String {
            switch self {
            case .game(let game): return game.summary
            case .start: return "\(selectedCount)/3 events selected"
            }
        }
    }

    public let mainEntries: [MainEntry]
    public let cupEntries: [CupEntry]
    public let gameCount: Int

    public init(games: [GameDescriptor]) {
        mainEntries = games.map(MainEntry.game) + [.cup, .history]
        cupEntries = games.filter(\.isCupEligible).map(CupEntry.game) + [.start]
        gameCount = games.count
    }

    public var cupMenuIndex: Int { mainEntries.firstIndex { if case .cup = $0 { true } else { false } }! }
    public var historyMenuIndex: Int { mainEntries.firstIndex { if case .history = $0 { true } else { false } }! }
    public var menuItemCount: Int { mainEntries.count }
    public var cupSetupItemCount: Int { cupEntries.count }
    public var cupStartIndex: Int { cupEntries.firstIndex { if case .start = $0 { true } else { false } }! }
    public var cupEligibleGames: [GameDescriptor] {
        cupEntries.compactMap { if case .game(let game) = $0 { game } else { nil } }
    }
}

public struct PartyNavigation: Sendable {
    public enum Intent: Equatable, Sendable {
        case requestLayout
        case reconcileBots
        case clearBotDifficulty
        case clearCupSelection
        case setCupSelection(Int)
        case toggleCupGame(Int)
        case startSelectedGame
        case startCup
        case startNextCupEvent
        case resetCup
        case clearPendingModifier
        case setHistorySelection(Int)
        case cancelHistoryClear
    }

    public struct Context: Sendable {
        let menuLayout: HostMenuLayout
        let cupSetupSelection: Int
        let selectedCupGameCount: Int
        let canStart: Bool
        let historySelection: Int
        let historyRecordCount: Int

        public init(
            menuLayout: HostMenuLayout, cupSetupSelection: Int, selectedCupGameCount: Int,
            canStart: Bool, historySelection: Int, historyRecordCount: Int
        ) {
            self.menuLayout = menuLayout
            self.cupSetupSelection = cupSetupSelection
            self.selectedCupGameCount = selectedCupGameCount
            self.canStart = canStart
            self.historySelection = historySelection
            self.historyRecordCount = historyRecordCount
        }
    }

    public init() {}

    private(set) var readinessRevision: UInt64 = 0
    public var phase: HostPhase = .lobby {
        didSet { if phase != oldValue { readinessRevision &+= 1 } }
    }
    public var menuSelection = 0
    public var roster = SessionRoster()
    public var captainID: PlayerID? { roster.captainID }
    public var readyPlayerIDs: Set<PlayerID> {
        get { roster.readyPlayerIDs }
        set { roster.readyPlayerIDs = newValue }
    }
    private var lastDirectionAt: [PlayerID: ContinuousClock.Instant] = [:]
    private var lastDecisionAt: [PlayerID: ContinuousClock.Instant] = [:]

    public var readyCount: Int {
        let connected = Set(roster.players.filter { $0.isConnected && $0.kind == .human }.map(\.id))
        return connected.count { $0 == captainID || readyPlayerIDs.contains($0) }
    }

    public var requiredReadyCount: Int {
        let count = roster.players.count { $0.isConnected && $0.kind == .human }
        return count == 0 ? 0 : (count / 2) + 1
    }

    /// Free Play waits for the captain or the TV, so a guest vote can't interrupt their choice.
    /// Cup votes can start the Cup once the captain has finished choosing and moved to its start entry.
    func majorityStarts(menuLayout: HostMenuLayout, cupSetupSelection: Int) -> Bool {
        switch phase {
        case .cupSetup: cupSetupSelection == menuLayout.cupStartIndex
        case .cupStandings: true
        default: false
        }
    }

    public mutating func clearReadiness() {
        // Invalidate commands still in flight even if nobody has voted yet.
        readinessRevision &+= 1
        readyPlayerIDs.removeAll()
    }

    public mutating func forgetInput(from playerID: PlayerID) {
        lastDirectionAt.removeValue(forKey: playerID)
        lastDecisionAt.removeValue(forKey: playerID)
    }

    public enum LobbyRequest: Equatable, Sendable {
        case assignMark(PlayerMark, PlayerID)
        case fill(Int)
    }

    public func lobbyRequest(
        _ action: LobbyAction, from seat: PlayerID, configuredCount: Int, currentTarget: Int
    ) -> LobbyRequest? {
        guard phase == .lobby, let player = roster.member(for: seat)?.player,
              player.isConnected, player.kind == .human else { return nil }
        switch action {
        case .selectMark(let mark):
            return .assignMark(mark, seat)
        case .setBotFillTarget(let requested):
            guard seat == captainID, configuredCount == 0 else { return nil }
            let target = min(max(requested, 0), PartyBoxRuntimeLimits.maximumLobbyBots)
            return target == currentTarget ? nil : .fill(target)
        }
    }

    public func desiredBots(configuredCount: Int, target: Int) -> Int {
        let humans = roster.players.count { $0.kind == .human && $0.isConnected }
        let requested = configuredCount > 0 ? configuredCount : min(target, PartyBoxRuntimeLimits.maximumLobbyBots)
        return max(0, min(requested, PartyNetConstants.maximumControllers - humans))
    }

    public func mayClearHistory(from source: HostInputSource, confirmed: Bool) -> Bool {
        source == .local && confirmed
    }

    private mutating func setMenuSelection(_ selection: Int) -> [Intent] {
        guard selection != menuSelection else { return [] }
        menuSelection = selection
        clearReadiness()
        return [.clearBotDifficulty, .requestLayout]
    }

    private mutating func transition(to newPhase: HostPhase) -> [Intent] {
        guard phase != newPhase else { return [] }
        phase = newPhase
        readyPlayerIDs.removeAll()
        var intents: [Intent] = []
        if newPhase == .gameMenu { intents.append(.clearBotDifficulty) }
        intents += [.requestLayout, .reconcileBots]
        return intents
    }

    /// Returns nil for rejected input. Accepted actions can have an empty list of intents.
    public mutating func apply(
        _ action: MenuAction,
        source: HostInputSource,
        now: ContinuousClock.Instant,
        context: Context
    ) -> [Intent]? {
        guard accepts(action, from: source, now: now, context: context) else { return nil }
        switch phase {
        case .lobby:
            if action == .select, context.canStart { return transition(to: .gameMenu) }
        case .gameMenu:
            switch action {
            case .up, .left:
                return setMenuSelection(max(0, menuSelection - 1))
            case .down, .right:
                return setMenuSelection(min(context.menuLayout.menuItemCount - 1, menuSelection + 1))
            case .select:
                if menuSelection < context.menuLayout.gameCount {
                    if isCaptainControl(source) { return context.canStart ? [.startSelectedGame] : [] }
                    if case let .controller(playerID) = source { return toggleReadiness(for: playerID, context: context) }
                } else if menuSelection == context.menuLayout.cupMenuIndex, isCaptainControl(source) {
                    return [.clearCupSelection] + transition(to: .cupSetup)
                } else if menuSelection == context.menuLayout.historyMenuIndex {
                    return transition(to: .history)
                }
            case .back:
                return transition(to: .lobby)
            }
        case .cupSetup:
            switch action {
            case .up, .left:
                return [.setCupSelection(max(0, context.cupSetupSelection - 1)), .requestLayout]
            case .down, .right:
                return [.setCupSelection(min(context.menuLayout.cupSetupItemCount - 1, context.cupSetupSelection + 1)), .requestLayout]
            case .select:
                if isCaptainControl(source) {
                    if context.cupSetupSelection == context.menuLayout.cupStartIndex {
                        if context.canStart,
                           readyCount >= requiredReadyCount {
                            return [.startCup]
                        }
                    } else {
                        return [.toggleCupGame(context.cupSetupSelection)]
                    }
                } else if case let .controller(playerID) = source {
                    return toggleReadiness(for: playerID, context: context)
                }
            case .back:
                return [.clearCupSelection] + transition(to: .gameMenu)
            }
        case .playing, .finishing:
            break
        case .gameOver:
            switch action {
            case .select:
                if isCaptainControl(source) { return context.canStart ? [.startSelectedGame] : [] }
                if case let .controller(playerID) = source { return toggleReadiness(for: playerID, context: context) }
            case .back:
                return [.clearPendingModifier] + transition(to: .gameMenu)
            default: break
            }
        case .history:
            switch action {
            case .up: return [.setHistorySelection(max(0, context.historySelection - 1))]
            case .down: return [.setHistorySelection(min(max(0, context.historyRecordCount - 1), context.historySelection + 1))]
            case .back: return [.cancelHistoryClear] + transition(to: .gameMenu)
            default: break
            }
        case .cupStandings:
            if action == .select {
                if isCaptainControl(source) {
                    if context.canStart, readyCount >= requiredReadyCount {
                        return [.startNextCupEvent]
                    }
                } else if case let .controller(playerID) = source {
                    return toggleReadiness(for: playerID, context: context)
                }
            }
        case .cupComplete:
            if action == .select || action == .back {
                return [.resetCup] + setMenuSelection(context.menuLayout.cupMenuIndex) + transition(to: .gameMenu)
            }
        }
        return []
    }

    public mutating func setReady(
        _ ready: Bool, for playerID: PlayerID, vote: PartyControlStatus.ReadyContext?, context: Context
    ) -> [Intent] {
        guard readyPlayerIDs.contains(playerID) != ready else { return [] }
        switch phase {
        case .gameMenu where menuSelection < context.menuLayout.gameCount, .gameOver, .cupStandings: break
        case .cupSetup where context.selectedCupGameCount == 3: break
        default: return []
        }
        if let vote {
            guard vote.revision == readinessRevision, vote.rosterRevision == roster.votingRevision else { return [] }
        }
        // Moving the highlight preserves the lineup but cannot promote an informational tap.
        return toggleReadiness(for: playerID, context: context, mayStart: vote == nil || vote?.mode == .cup)
    }

    private mutating func toggleReadiness(
        for playerID: PlayerID, context: Context, mayStart: Bool = true
    ) -> [Intent] {
        guard context.canStart, playerID != captainID,
              roster.players.contains(where: { $0.id == playerID && $0.isConnected && $0.kind == .human })
        else { return [] }
        // Votes can pass the majority without starting, so withdrawing one must never start the match.
        guard readyPlayerIDs.remove(playerID) == nil else { return [.requestLayout] }
        readyPlayerIDs.insert(playerID)
        var intents: [Intent] = [.requestLayout]
        if mayStart, readyCount >= requiredReadyCount,
           majorityStarts(menuLayout: context.menuLayout, cupSetupSelection: context.cupSetupSelection) {
            switch phase {
            case .cupSetup where context.selectedCupGameCount == 3: intents.append(.startCup)
            case .cupStandings: intents.append(.startNextCupEvent)
            default: break
            }
        }
        return intents
    }

    private mutating func accepts(
        _ action: MenuAction,
        from source: HostInputSource,
        now: ContinuousClock.Instant,
        context: Context
    ) -> Bool {
        guard !phase.holdsMatch else { return false }
        guard case let .controller(playerID) = source else { return true }
        guard let player = roster.players.first(where: {
            $0.id == playerID && $0.isConnected && $0.kind == .human
        }) else { return false }

        let isAuthorized: Bool
        if action == .select {
            switch phase {
            case .gameMenu:
                isAuthorized = menuSelection < context.menuLayout.gameCount || player.id == captainID
            case .cupSetup, .cupStandings, .gameOver:
                isAuthorized = true
            case .lobby, .history, .cupComplete:
                isAuthorized = player.id == captainID
            case .playing, .finishing:
                isAuthorized = false
            }
        } else {
            isAuthorized = player.id == captainID
        }
        guard isAuthorized else { return false }

        let isDecision = action == .select || action == .back
        let previous = isDecision ? lastDecisionAt[player.id] : lastDirectionAt[player.id]
        let cooldown: Duration = isDecision ? .milliseconds(750) : .milliseconds(150)
        guard previous.map({ $0.duration(to: now) >= cooldown }) ?? true else { return false }
        if isDecision { lastDecisionAt[player.id] = now }
        else { lastDirectionAt[player.id] = now }
        return true
    }

    private func isCaptainControl(_ source: HostInputSource) -> Bool {
        if source == .local { return true }
        if case let .controller(playerID) = source { return playerID == captainID }
        return false
    }

    public mutating func reset() {
        phase = .lobby
        menuSelection = 0
        roster = SessionRoster()
        lastDirectionAt = [:]
        lastDecisionAt = [:]
    }
}
