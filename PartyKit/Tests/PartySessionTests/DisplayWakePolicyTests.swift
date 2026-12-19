import PartyBoxCore
import Testing
@testable import PartySession

@Test func wakeGraceBelongsToTheCurrentVisibleResult() {
    let start = ContinuousClock().now
    let outcome = GameOutcome(title: "Done", subtitle: "", winner: nil, playerOutcomes: [], metrics: [])
    let saving = HostPhase.finishing(outcome)
    let result = HostPhase.gameOver(outcome)
    var wake = DisplayWakePolicy()
    wake.transition(from: .lobby, to: .playing, at: start)
    #expect(wake.decision(for: .playing, at: start) == .off)
    wake.visibility = .inactive
    wake.transition(from: .playing, to: saving, at: start)
    #expect(wake.decision(for: saving, at: start) == .match)
    #expect(wake.deadline == nil)
    wake.transition(from: saving, to: result, at: start)
    let first = start.advanced(by: .seconds(300))
    #expect(wake.decision(for: result, at: start) == .grace(until: first))
    let later = start.advanced(by: .seconds(30))
    wake.acceptedActivity(in: result, at: later)
    wake.transition(from: result, to: result, at: later)
    wake.expire(first, at: later)
    #expect(wake.deadline == first)
    wake.visibility = .active
    wake.acceptedActivity(in: .gameMenu, at: later)
    let renewed = first.advanced(by: .seconds(30))
    wake.expire(first, at: renewed)
    #expect(wake.deadline == renewed)
    wake.visibility = .hidden
    #expect(wake.decision(for: result, at: first) == .off)
    wake.visibility = .active
    wake.acceptedActivity(in: result, at: renewed)
    #expect(wake.decision(for: result, at: renewed) == .off)
    wake.expire(renewed, at: renewed)
    #expect(wake.deadline == nil)
    wake.transition(from: .playing, to: result, at: renewed)
    wake.transition(from: result, to: .playing, at: renewed)
    #expect(wake.deadline == nil)
    wake.transition(from: .playing, to: result, at: renewed)
    wake.stop()
    #expect(wake.deadline == nil)
}
