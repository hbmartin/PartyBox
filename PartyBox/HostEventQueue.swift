import Foundation
import PartySession

/// Main-actor turns finish synchronously. A callback can add a later turn but cannot
/// nest a second transition inside the first transition's effects.
@MainActor
final class HostEventQueue {
    private var turns: [@MainActor () -> Void] = []
    private var dispatching = false

    func send(_ turn: @escaping @MainActor () -> Void) {
        turns.append(turn)
        guard !dispatching else { return }
        dispatching = true
        defer {
            turns.removeAll(keepingCapacity: true)
            dispatching = false
        }
        var index = 0
        while index < turns.count {
            let next = turns[index]
            index += 1
            next()
        }
    }
}

/// A new run invalidates every asynchronous task from the previous run. Only an
/// automatic recovery carries the party identity through the shutdown interval.
struct HostLifetime {
    private(set) var scope = SessionScope(party: UUID(), run: UUID())
    private(set) var running = false

    mutating func begin(recovering: Bool) -> UUID {
        scope = SessionScope(party: recovering ? scope.party : UUID(), run: UUID())
        running = true
        return scope.run
    }

    @discardableResult
    mutating func end(preservingParty: Bool) -> UUID {
        scope = SessionScope(party: preservingParty ? scope.party : UUID(), run: UUID())
        running = false
        return scope.run
    }
}
