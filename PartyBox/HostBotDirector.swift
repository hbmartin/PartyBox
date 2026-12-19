import Foundation
import Observation
import PartyBoxCore
import PartyGameRuntime
import PartyNet
import PartySession

@MainActor
@Observable
final class HostBotDirector {
    enum Provider { case loopback, local }
    let provider: Provider
    @ObservationIgnored private(set) var localSeats: [ControllerID: PlayerID] = [:]

    init(provider: Provider = .loopback) {
        self.provider = provider
    }

    var readySeats: [ControllerID: PlayerID] {
        provider == .local ? localSeats : bots.compactMapValues { $0.player?.id }
    }

    enum ReconciliationResult {
        case completed
        case joinFailed
        case cancelled
    }

#if DEBUG
    @ObservationIgnored var decisionCounts: [ControllerID: UInt64] = [:]
#endif
    var botFillTarget = 0
    var botDifficultyChange: String?
    @ObservationIgnored var needsReconciliation = false
    @ObservationIgnored var bots: [ControllerID: PartyClient] = [:]
    @ObservationIgnored private var nextBotNumber = 1
    @ObservationIgnored private var difficultyByGameID: [String: GameBotDifficulty] = [:]

    func difficulty(for gameID: String?) -> GameBotDifficulty {
        guard let gameID else { return .normal }
        return difficultyByGameID[gameID] ?? .normal
    }

    func setDifficulty(_ difficulty: GameBotDifficulty, for gameID: String) {
        difficultyByGameID[gameID] = difficulty
    }

    func reconcile(
        host: PartyHost,
        port: UInt16,
        desired: Int,
        isCurrentLifecycle: @MainActor () -> Bool,
        canChangeRoster: @MainActor () -> Bool,
        isMatchParticipant: @MainActor (ControllerID) -> Bool
    ) async -> ReconciliationResult {
        if provider == .local {
            guard isCurrentLifecycle(), canChangeRoster() else { return .cancelled }
            // Admission and retirement are synchronous main-actor operations.
            while localSeats.count > desired, let last = localSeats.max(by: { $0.value < $1.value }) {
                retire(last.key, host: host)
            }
            while localSeats.count < desired {
                let id = ControllerID()
                let number = nextBotNumber
                let mark = PlayerMark.allCases[(number - 1) % PlayerMark.allCases.count]
                guard let seat = host.admitLocalBot(
                    controllerID: id, displayName: "Bot \(number)", preferredMark: mark
                ) else { return .joinFailed }
                nextBotNumber += 1
                localSeats[id] = seat
            }
            return .completed
        }

        while isCurrentLifecycle(), canChangeRoster(),
              let entry = bots.first(where: { Self.isTerminalUnready($0.value) }) {
            if let retirement = retire(entry.key, host: host) { await retirement.value }
            guard isCurrentLifecycle() else { return .cancelled }
        }

        while bots.count > desired, isCurrentLifecycle(), canChangeRoster(),
              let entry = bots.sorted(by: { lhs, rhs in
                  let leftUnavailable = lhs.value.player == nil
                  let rightUnavailable = rhs.value.player == nil
                  if leftUnavailable != rightUnavailable { return leftUnavailable }
                  return lhs.value.displayName.localizedStandardCompare(rhs.value.displayName) == .orderedDescending
              }).first {
            if let retirement = retire(entry.key, host: host) { await retirement.value }
            guard isCurrentLifecycle() else { return .cancelled }
        }

        while bots.count < desired, isCurrentLifecycle(), canChangeRoster() {
            let controllerID = ControllerID()
            let number = nextBotNumber
            nextBotNumber += 1
            let preferred = PlayerMark.allCases[(number - 1) % PlayerMark.allCases.count]
            let bot = PartyClient(
                controllerID: controllerID,
                displayName: "Bot \(number)",
                preferredMark: preferred,
                inputSendInterval: .seconds(1.0 / 60.0)
            )
            host.registerLocalBot(controllerID: controllerID)
            bots[controllerID] = bot
            await bot.connect(host: "127.0.0.1", port: port)
#if DEBUG
            if let afterConnectForTesting { await afterConnectForTesting() }
#endif
            guard isCurrentLifecycle() else {
                if let retirement = retire(controllerID, host: host) { await retirement.value }
                return .cancelled
            }
            guard bot.player != nil else {
                if isMatchParticipant(controllerID) { return .completed }
                if let retirement = retire(controllerID, host: host) { await retirement.value }
#if DEBUG
                if let afterFailedJoinStopForTesting { await afterFailedJoinStopForTesting() }
#endif
                guard isCurrentLifecycle() else { return .cancelled }
                return .joinFailed
            }
        }
        return isCurrentLifecycle() ? .completed : .cancelled
    }

#if DEBUG
    @ObservationIgnored var afterConnectForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var afterFailedJoinStopForTesting: (@MainActor () async -> Void)?
#endif

    private static func isTerminalUnready(_ bot: PartyClient) -> Bool {
        guard bot.player == nil else { return false }
        switch bot.state {
        case .browsing, .disconnected, .rejected: return true
        case .connecting, .connected, .reconnecting: return false
        }
    }

    @discardableResult
    func retire(_ controllerID: ControllerID, host: PartyHost) -> Task<Void, Never>? {
        if localSeats.removeValue(forKey: controllerID) != nil {
            host.removeLocalBot(controllerID: controllerID)
#if DEBUG
            decisionCounts[controllerID] = nil
#endif
            return nil
        }
        guard let bot = bots.removeValue(forKey: controllerID) else { return nil }
        host.unregisterLocalBot(controllerID: controllerID)
        return Task { @MainActor in
            await bot.stop()
        }
    }

    func drive(
        session: any PartyGameSession,
        participants: [GameParticipant],
        difficulty: GameBotDifficulty,
        deltaTime: TimeInterval,
        localInputs: LocalBotInputs? = nil
    ) {
        if let localInputs {
            for participant in participants {
                let seat = participant.player.id
                let id = participant.controllerID
                guard localSeats[id] == seat, let input = session.botInput(
                    for: seat, difficulty: difficulty, deltaTime: .seconds(deltaTime)
                ) else { continue }
#if DEBUG
                decisionCounts[id, default: 0] &+= 1
#endif
                localInputs.write(input, for: seat, owner: id)
            }
            return
        }
        for bot in bots.values {
            guard let player = bot.player,
                  player.kind == .bot,
                  participants.contains(where: { $0.player.id == player.id }),
                  let input = session.botInput(
                      for: player.id,
                      difficulty: difficulty,
                      deltaTime: .seconds(deltaTime)
                  ) else { continue }
#if DEBUG
            decisionCounts[bot.controllerID, default: 0] &+= 1
#endif
            bot.setInput(axisX: input.axisX, axisY: input.axisY, buttons: input.buttons)
        }
    }

    @discardableResult
    func updateDifficulty(after outcome: GameOutcome, participants: [GameParticipant], gameID: String) -> String? {
        let previous = difficultyByGameID[gameID] ?? .normal
        let updated = switch Participation.difficultyChange(after: outcome, participants: participants) {
        case .harder: previous.harder
        case .easier: previous.easier
        case .unchanged: previous
        }
        guard updated != previous else {
            botDifficultyChange = nil
            return nil
        }
        difficultyByGameID[gameID] = updated
        let direction = updated.rawValue > previous.rawValue ? "increased" : "reduced"
        botDifficultyChange = "BOT DIFFICULTY \(direction.uppercased()) TO \(updated.title.uppercased())"
        return botDifficultyChange
    }

    func takeBotsForShutdown() -> [PartyClient] {
        let clients = Array(bots.values)
        bots.removeAll()
        localSeats.removeAll()
#if DEBUG
        decisionCounts.removeAll()
#endif
        needsReconciliation = false
        return clients
    }
}
