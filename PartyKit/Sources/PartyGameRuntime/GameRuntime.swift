import PartyBoxCore
import PartyNet
import SpriteKit

public typealias GameParticipant = PartyBoxCore.GameParticipant

public struct GameSessionContext: Sendable {
    public let participants: [GameParticipant]
    public let inputs: InputStore
    public let localInputs: LocalBotInputs?
    public let seed: UInt64
    public let modifierID: String?

    public init(
        participants: [GameParticipant],
        inputs: InputStore,
        seed: UInt64,
        modifierID: String?,
        localInputs: LocalBotInputs? = nil
    ) {
        self.participants = participants
        self.inputs = inputs
        self.localInputs = localInputs
        self.seed = seed
        self.modifierID = modifierID
    }
}

public typealias GameStanding = PartyBoxCore.GameStanding

public typealias PlayerMatchOutcome = PartyBoxCore.PlayerMatchOutcome

public typealias GameOutcome = PartyBoxCore.GameOutcome

public enum GameEvent: Equatable, Sendable {
    case audio(HapticPattern)
    case haptic(PlayerID, HapticPattern)
    case deviceCue(PlayerID, DeviceCue)
    case eliminated(PlayerID)
    case completed(GameOutcome)
}

public enum GameBotDifficulty: Int, Codable, CaseIterable, Equatable, Sendable {
    case easy
    case normal
    case hard

    public var title: String { String(describing: self).uppercased() }

    public var harder: Self {
        Self(rawValue: min(Self.hard.rawValue, rawValue + 1)) ?? .hard
    }

    public var easier: Self {
        Self(rawValue: max(Self.easy.rawValue, rawValue - 1)) ?? .easy
    }
}

public struct GameBotInput: Equatable, Sendable {
    public let axisX: Float
    public let axisY: Float
    public let buttons: Buttons

    public init(axisX: Float, axisY: Float = 0, buttons: Buttons = []) {
        self.axisX = axisX.isFinite ? min(max(axisX, -1), 1) : 0
        self.axisY = axisY.isFinite ? min(max(axisY, -1), 1) : 0
        self.buttons = buttons
    }
}

/// One match owns this buffer. A replacement in the same slot cannot drive
/// the departing paddle, even if a network frame arrives before the forfeit.
@MainActor
public final class LocalBotInputs {
    private let owners: [PlayerID: ControllerID]
    public private(set) var values: [PlayerID: GameBotInput]

    public init(participants: [GameParticipant]) {
        owners = Dictionary(uniqueKeysWithValues: participants.filter { $0.player.kind == .bot }.map {
            ($0.player.id, $0.controllerID)
        })
        values = owners.mapValues { _ in GameBotInput(axisX: 0) }
    }

    public func owns(_ seat: PlayerID) -> Bool { owners[seat] != nil }

    public func write(_ value: GameBotInput, for seat: PlayerID, owner: ControllerID) {
        guard owners[seat] == owner, values[seat] != nil else { return }
        values[seat] = value
    }

    public func retire(_ seat: PlayerID) { values[seat] = nil }

    public func stop() { values.removeAll() }
}

@MainActor
public protocol PartyGameSession: AnyObject {
    var scene: SKScene { get }
    func controllerScreen(for playerID: PlayerID) -> ControllerScreen
    func handle(action: ControllerAction, from playerID: PlayerID)
    func forfeit(_ playerID: PlayerID)
    func botInput(
        for playerID: PlayerID,
        difficulty: GameBotDifficulty,
        deltaTime: Duration
    ) -> GameBotInput?
}

public extension PartyGameSession {
    func botInput(
        for playerID: PlayerID,
        difficulty: GameBotDifficulty,
        deltaTime: Duration
    ) -> GameBotInput? { nil }
}

@MainActor
public protocol PartyGame {
    var descriptor: GameDescriptor { get }
    func availableModifiers(participantCount: Int) -> [GameModifierDescriptor]
    func makeSession(
        context: GameSessionContext,
        onEvents: @escaping @MainActor ([GameEvent]) -> Void
    ) -> any PartyGameSession
}

public extension PartyGame {
    func availableModifiers(participantCount: Int) -> [GameModifierDescriptor] {
        descriptor.modifiers
    }
}
