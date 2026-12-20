import PartyNet

public struct GameParticipant: Equatable, Sendable {
    public let player: PlayerInfo
    public let controllerID: ControllerID

    public init(player: PlayerInfo, controllerID: ControllerID) {
        self.player = player
        self.controllerID = controllerID
    }
}

public struct GameStanding: Equatable, Sendable {
    public let playerID: PlayerID
    public let rank: Int
    public let score: Int
    public let detail: String

    public init(playerID: PlayerID, rank: Int, score: Int, detail: String = "") {
        self.playerID = playerID
        self.rank = max(1, rank)
        self.score = score
        self.detail = detail
    }
}

public struct PlayerMatchOutcome: Equatable, Sendable {
    public let playerID: PlayerID
    public let outcome: MatchParticipantOutcome

    public init(playerID: PlayerID, outcome: MatchParticipantOutcome) {
        self.playerID = playerID
        self.outcome = outcome
    }
}

public struct GameOutcome: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let winner: PlayerID?
    public let playerOutcomes: [PlayerMatchOutcome]
    public let metrics: [MatchMetric]
    public let standings: [GameStanding]

    public init(
        title: String,
        subtitle: String,
        winner: PlayerID?,
        playerOutcomes: [PlayerMatchOutcome],
        metrics: [MatchMetric],
        standings: [GameStanding] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.winner = winner
        self.playerOutcomes = playerOutcomes
        self.metrics = metrics
        self.standings = standings
    }
}
