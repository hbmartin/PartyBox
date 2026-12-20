import Foundation
import PartyBoxCore
import PartyGameRuntime
import PartyNet
import Testing
@testable import PartyGames

@MainActor
struct LocalInputTests {
    // Each delivery has a fresh UUID. Preserve recipient, order and every field the device renders.
    private func comparableEvents(_ events: [GameEvent]) -> [GameEvent] {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        return events.map { event in
            guard case let .deviceCue(seat, cue) = event else { return event }
            return .deviceCue(seat, DeviceCue(
                id: id, colorHex: cue.colorHex, durationMilliseconds: cue.durationMilliseconds, haptic: cue.haptic
            ))
        }
    }

    @Test func localAndFrameReplaysAgreeThroughCompletion() throws {
        let games = PartyGames.all()
        #expect(games.count == 8)
        for game in games {
            let count = min(6, game.descriptor.maximumPlayers)
            let players = ArcadeHarness.participants(count)
            let reference = ArcadeHarness.playOut(game, players: count, roster: players)
            let local = ArcadeHarness.playOut(game, players: count, roster: players, useLocalInputs: true)
            try #require(reference.outcome != nil, "Unfinished reference for \(game.descriptor.id)")
            #expect(local.outcome == reference.outcome, "\(game.descriptor.id)")
            let actual = comparableEvents(local.events)
            let expected = comparableEvents(reference.events)
            #expect(actual.count == expected.count)
            if let difference = zip(actual, expected).first(where: { $0 != $1 }) {
                Issue.record("\(game.descriptor.id) first different event: \(difference)")
            }
            #expect(local.seconds == reference.seconds, "\(game.descriptor.id)")
        }
    }

    @Test func localButtonEdgesDoNotConsumeHumanTurnsOrSurviveRetirement() throws {
        let seats = ArcadeHarness.participants(2)
        let bot = seats[0].player.id
        let human = seats[1].player.id
        let owner = seats[0].controllerID
        let local = LocalBotInputs(participants: [seats[0]])
        let store = InputStore()
        let sampler = ArcadeInputSampler(store: store, localInputs: local)
        let ids = [bot, human]
        #expect(sampler.sample(players: ids)[bot] == .idle)
        let press = GameBotInput(axisX: -0.75, axisY: 0.5, buttons: .primary)
        local.write(press, for: bot, owner: ControllerID())
        #expect(sampler.sample(players: ids)[bot] == .idle)
        store.update(.init(token: 1, sequence: 1, clientTimeMs: 0, axisX: 0.5, axisY: 0), for: human)
        sampler.queueTurn(.left, for: human)
        sampler.queueTurn(.down, for: human)
        local.write(press, for: bot, owner: owner)
        let first = sampler.sample(players: ids)
        #expect(first[bot] == ArcadeInput(axisX: -0.75, axisY: 0.5, pressed: true))
        #expect(first[human] == ArcadeInput(axisX: 0.5, turns: [.left, .down]))
        #expect(sampler.sample(players: ids)[bot]?.pressed == false)
        local.write(.init(axisX: 0), for: bot, owner: owner)
        #expect(sampler.sample(players: ids)[bot] == .idle)
        local.write(press, for: bot, owner: owner)
        #expect(sampler.sample(players: ids)[bot]?.pressed == true)

        sampler.queuePress(for: bot)
        sampler.queueTurn(.right, for: bot)
        local.retire(bot)
        local.write(press, for: bot, owner: owner)
        store.update(.init(token: 2, sequence: 1, clientTimeMs: 0, axisX: 1, axisY: 0), for: bot)
        #expect(sampler.sample(players: ids)[bot] == .idle)
        let fresh = LocalBotInputs(participants: [seats[0]])
        #expect(ArcadeInputSampler(store: store, localInputs: fresh).sample(players: ids)[bot] == .idle)
        fresh.stop()
        fresh.write(press, for: bot, owner: owner)
        #expect(fresh.values.isEmpty)
    }
}
