import Foundation
import PartyBoxCore
import PartyGameRuntime
import PartyNet
import PartySession
import SpriteKit
import Testing
@testable import PartyBox

@MainActor
struct HostGameAdapterTests {
    @MainActor private final class Game: PartyGame, PartyGameSession {
        let descriptor = GameDescriptor(id: "test", title: "Test", summary: "", minimumPlayers: 1, maximumPlayers: 8)
        let scene = SKScene()
        var callback: (@MainActor ([GameEvent]) -> Void)?
        var duringCreation: (() -> Void)?
        var forfeits: [PlayerID] = []
        func makeSession(
            context: GameSessionContext, onEvents: @escaping @MainActor ([GameEvent]) -> Void
        ) -> any PartyGameSession {
            callback = onEvents
            onEvents([.audio(.lightImpact)])
            duringCreation?()
            return self
        }
        func handle(action: ControllerAction, from playerID: PlayerID) {}
        func controllerScreen(for playerID: PlayerID) -> ControllerScreen {
            ControllerScreen(accessibilityID: "test", accentColorHex: "#123456", components: [])
        }
        func forfeit(_ playerID: PlayerID) { forfeits.append(playerID) }
    }

    private func match() -> MatchStart {
        MatchStart(
            id: FinishID(scope: SessionScope(party: UUID(), run: UUID()), match: UUID()),
            gameID: "test", title: "Test", startedAt: .distantPast, modifier: nil, participants: [], admissions: [:]
        )
    }

    @Test func synchronousCompletionWaitsForAttachmentAndTeardownRejectsOldEvents() {
        let adapter = HostGameAdapter()
        let first = Game()
        let start = match()
        let inputs = InputStore()
        let seat = PlayerID(0)
        inputs.update(InputFrame(token: 1, sequence: 1, clientTimeMs: 0, axisX: 1, axisY: 1, buttons: .primary), for: seat)
        let outcome = GameOutcome(title: "", subtitle: "", winner: nil, playerOutcomes: [], metrics: [])
        first.duringCreation = { [weak first] in first?.callback?([.completed(outcome)]) }
        var trace: [GameEvent] = []
        let attached = adapter.attach(first, match: start, inputs: inputs) { id, batch in
            #expect(id == start.id)
            #expect(adapter.scene === first.scene)
            trace += batch
            if batch == [.completed(outcome)] { adapter.detach() }
        }
        #expect(attached && trace.isEmpty)
        #expect(inputs.snapshot()[seat]?.buttons == [])
        #expect(inputs.snapshot()[seat]?.axisX == 0)
        adapter.activate(start.id)
        #expect(trace == [.audio(.lightImpact), .completed(outcome)])
        #expect(adapter.scene == nil)
        let next = match()
        let second = Game()
        let accepted = adapter.attach(second, match: next, inputs: inputs) { _, batch in trace += batch }
        #expect(accepted)
        adapter.activate(next.id)
        first.callback?([.audio(.error)])
        #expect(trace == [.audio(.lightImpact), .completed(outcome), .audio(.lightImpact)])
        #expect(adapter.scene === second.scene)
        adapter.detach()
    }

    @Test func stopDuringConstructionCannotInstallTheScene() {
        let game = Game()
        let adapter = HostGameAdapter()
        game.duringCreation = { adapter.detach() }
        let start = match()
        let attached = adapter.attach(game, match: start, inputs: InputStore()) { _, _ in
            Issue.record("A cancelled start published a batch")
        }
        adapter.activate(start.id)
        game.callback?([.audio(.error)])
        #expect(!attached && adapter.match == nil && adapter.scene == nil && adapter.session == nil)
    }
}
