import Foundation
import Observation
import PartyBoxCore
import PartyGameRuntime
import PartyNet
import PartySession
import SpriteKit

/// A session factory may report an event before it returns the scene. Buffer those
/// callbacks until the host has published the match, then use the host's FIFO turns.
@MainActor
@Observable
final class HostGameAdapter {
    typealias Sink = @MainActor (FinishID, [GameEvent]) -> Void

    private(set) var scene: SKScene?
    @ObservationIgnored private(set) var session: (any PartyGameSession)?
    @ObservationIgnored private(set) var match: MatchStart?
    @ObservationIgnored private var sink: Sink?
    @ObservationIgnored private var buffer: [[GameEvent]] = []
    @ObservationIgnored private var active = false

    func attach(
        _ game: any PartyGame, match start: MatchStart, inputs: InputStore, sink: @escaping Sink
    ) -> Bool {
        guard match == nil, start.gameID == game.descriptor.id else { return false }
        let id = start.id
        match = start
        self.sink = sink
        inputs.neutralize()
        let context = GameSessionContext(
            participants: start.participants, inputs: inputs, seed: start.seed, modifierID: start.modifierID
        )
        let newSession = game.makeSession(context: context) { [weak self] batch in
            self?.receive(batch, for: id)
        }
        guard match?.id == id else { return false }
        session = newSession
        scene = newSession.scene
        return true
    }

    func activate(_ id: FinishID) {
        guard match?.id == id, !active, session != nil else { return }
        // Keep buffering during the flush so a nested callback follows the
        // already buffered batches. Teardown invalidates the remaining batches.
        var index = 0
        while match?.id == id, index < buffer.count {
            let batch = buffer[index]
            index += 1
            sink?(id, batch)
        }
        guard match?.id == id else { return }
        buffer.removeAll()
        active = true
    }

    func receive(_ batch: [GameEvent], for id: FinishID) {
        guard match?.id == id, !batch.isEmpty else { return }
        if active { sink?(id, batch) } else { buffer.append(batch) }
    }

    func forfeit(_ owner: HostMember) {
        guard active, let match, match.admissions[owner.controllerID] == owner.admissionID,
              match.participants.contains(where: {
                  $0.controllerID == owner.controllerID && $0.player.id == owner.player.id
              }) else { return }
        session?.forfeit(owner.player.id)
    }

    func detach() {
        active = false
        sink = nil
        match = nil
        buffer.removeAll()
        scene = nil
        session = nil
    }
}
