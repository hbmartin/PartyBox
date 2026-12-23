import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartyGames

@Suite("Cash Chase")
struct CashChaseTests {
    private let ids = [PlayerID(0), PlayerID(1)]

    @Test func cameraFollowsSoloAndKeepsDistantRespawnsBelowTheHUD() {
        var camera = ChaseCamera()
        let size = CGSize(width: 1920, height: 1080)
        camera.update(points: [.zero], size: size, delta: 0)
        let close = camera.zoom
        #expect(close > 2)
        #expect(camera.cashGuide(bills: [.zero], size: size) == nil)
        #expect(camera.cashGuide(bills: [.init(x: 540, y: 330)], size: size) != nil)
        let corners = [-584.0, 584].flatMap { x in
            [-374.0, 374].map { ChaseCity.screen(.init(x: x, y: $0)) }
        }
        for viewport in [size, CGSize(width: 1000, height: 800), CGSize(width: 2300, height: 900)] {
            camera.update(points: corners, size: viewport, delta: 1.0 / 60)
            let scale = min(viewport.width / 1920, viewport.height / 1080)
            #expect(camera.zoom < close)
            for corner in corners {
                let p = camera.origin + corner * camera.zoom
                #expect(p.x > 0 && p.x < viewport.width)
                #expect(p.y > 0 && p.y < viewport.height - 110 * scale)
            }
        }
    }

    @Test func steeringMatchesTheProjectedStreets() {
        for input in [ArcadeVector(x: 1, y: 0), .init(x: 0, y: -1), .init(angle: 2.4)] {
            let actual = ChaseCity.screen(ChaseCity.steering(input)).normalized()
            #expect(actual.distance(to: input) < 0.00001)
        }
        let wall = ChaseCity.buildings[0] - ArcadeVector(x: 88, y: 0)
        #expect(ChaseCity.move(wall, by: .init(x: 4, y: 5)) == wall + ArcadeVector(x: 0, y: 5))
    }

    @Test func simultaneousPickupPaysOnceAndIsReplacedAwayFromDrivers() {
        var game = CashChaseSimulation(players: ids, seed: 7)
        let bill = game.bills[0]
        let count = game.bills.count
        game.drivers[0].position = bill
        game.drivers[1].position = bill
        let events = game.step(deltaTime: 0.01, inputs: [:])
        #expect(events.count == 1)
        #expect(game.drivers.map(\.cash) == [100, 0])
        #expect(game.bills.count == count)
        #expect(!game.bills.contains(bill))
    }

    @Test func sustainedContactCostsOneBillAndRespawnsWithProtection() {
        var game = CashChaseSimulation(players: [ids[0]], seed: 11)
        let start = game.drivers[0].position
        game.drivers[0].cash = 200
        game.drivers[0].shield = 0
        game.police[0].position = start
        _ = game.step(deltaTime: 0.5, inputs: [:])
        #expect(game.drivers[0].cash == 200)
        let events = game.step(deltaTime: 0.2, inputs: [:])
        #expect(events.contains(.sound(.heavyImpact)))
        #expect(game.drivers[0].position != start)
        #expect(!game.bills.contains(game.drivers[0].position))
        #expect(game.drivers[0].cash == 100)
        #expect(game.drivers[0].shield > 1.9)
        game.police[0].position = game.drivers[0].position
        _ = game.step(deltaTime: 1, inputs: [:])
        #expect(game.drivers[0].pursuit == 0)
        #expect(!game.isFinished)
    }

    @Test @MainActor func roundEndsOnceWithSharedPlacementsAndForfeitsLast() throws {
        var game = CashChaseSimulation(players: ids, seed: 42)
        var forfeited = game
        forfeited.drivers[0].cash = 500
        #expect(forfeited.forfeit(ids[0]) == [.eliminated(ids[0])])
        #expect(forfeited.forfeit(ids[0]).isEmpty)
        #expect(forfeited.ranking().last?.playerID == ids[0])
        _ = forfeited.forfeit(ids[1])
        #expect(forfeited.isFinished)
        _ = game.step(deltaTime: 61, inputs: [:])
        #expect(game.elapsed == 60)
        #expect(game.step(deltaTime: 1, inputs: [:]).isEmpty)
        let outcome = try #require(ArcadeHarness.finishedDuel(game))
        #expect(outcome.standings.map(\.rank) == [1, 1])
    }

    @Test func seededPursuitReplaysExactly() {
        var first = CashChaseSimulation(players: ids, seed: 42)
        var second = first
        for turn in 0..<120 {
            let inputs = [ids[0]: ArcadeInput(axisX: turn.isMultiple(of: 2) ? 1 : -1)]
            let events = first.step(deltaTime: 0.5, inputs: inputs)
            let replay = second.step(deltaTime: 0.5, inputs: inputs)
            #expect(events == replay)
            #expect(first.drivers == second.drivers)
            #expect(first.police == second.police)
            #expect(first.bills == second.bills)
        }
    }

    @Test(arguments: [1, 2, 8]) @MainActor
    func botsFinishWithCash(players: Int) throws {
        let result = ArcadeHarness.playOut(CashChaseGame(), players: players, maximumSeconds: 63)
        let outcome = try #require(result.outcome)
        #expect((61...62).contains(result.seconds))
        #expect(outcome.standings.count == players)
        #expect(outcome.standings.first?.score ?? 0 > 0)
        #expect(outcome.metrics.first?.label == "Most cash")
        #expect(result.eliminated.isEmpty)
    }
}
