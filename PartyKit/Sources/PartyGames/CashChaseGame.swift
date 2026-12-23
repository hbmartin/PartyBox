import PartyBoxCore
import PartyGameRuntime
import PartyNet
import SpriteKit

@MainActor
struct CashChaseGame: PartyGame {
    let descriptor = GameDescriptor(
        id: "cash-chase",
        title: "CASH CHASE",
        summary: "1–8 players  •  Grab cash and dodge police for 60 seconds",
        minimumPlayers: 1,
        maximumPlayers: 8,
        estimatedDurationSeconds: 60,
        supportsMotion: true
    )

    static let controls: [ScreenComponent] = [
        .text(.init(id: "chase.rule", text: "GRAB CASH • DODGE POLICE • MOST CASH WINS", style: .caption, tint: .secondary)),
        .axisSurface(.init(
            id: "chase.steer",
            binding: .twoDimensional,
            instruction: "POINT WHERE TO DRIVE  •  MOTION OPTIONAL",
            swipe: .heading
        )),
    ]

    func makeSession(context: GameSessionContext, onEvents: @escaping @MainActor ([GameEvent]) -> Void) -> any PartyGameSession {
        ArcadeSession(
            configuration: .init(
                gameID: descriptor.id,
                title: descriptor.title,
                supportsMotion: descriptor.supportsMotion,
                controls: Self.controls,
                showsBorder: false
            ),
            context: context,
            simulation: CashChaseSimulation(players: context.participants.map(\.player.id), seed: context.seed),
            renderer: CashChaseRenderer(),
            onEvents: onEvents
        )
    }
}
