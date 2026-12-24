import Foundation
import PartyBoxCore
import PartyGameRuntime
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
        #expect(camera.cashGuide(bills: [.zero], size: size, players: 1) == nil)
        #expect(camera.cashGuide(bills: [.init(x: 540, y: 330)], size: size, players: 1) != nil)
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
        let wall = ChaseCity.buildings[0] - ArcadeVector(x: 95.5, y: 0)
        #expect(ChaseCity.move(wall, by: .init(x: 4, y: 5), heading: 0) == wall + ArcadeVector(x: 0, y: 5))
    }

    @Test func diagonalApproachClearsTheCornerUntilTheBumperTouches() {
        let corner = ChaseCity.buildings[0] + ArcadeVector(x: 72, y: 47)
        for angle in [Double.pi / 4, -.pi / 4] {
            let start = corner + ArcadeVector(x: 26, y: 26)
            let approach = ArcadeVector(x: -2, y: -2)
            #expect(ChaseCity.move(start, by: approach, heading: angle) == start + approach)
            let reach = angle > 0 ? ChaseFootprint.length / 2 : ChaseFootprint.width / 2
            let contact = corner + ArcadeVector(angle: .pi / 4, length: reach)
            #expect(ChaseCity.move(contact, by: approach, heading: angle) == contact)
        }
    }

    @Test func heldSteeringSlidesPastEitherSideOfACorner() {
        let corner = ChaseCity.buildings[0] + ArcadeVector(x: 72, y: 47)
        let step = ArcadeVector(x: -4, y: -4)
        for offset in [-1.0, 1.0] {
            var p = corner + ArcadeVector(x: 26 + offset, y: 26)
            for _ in 0..<36 {
                p = ChaseCity.move(p, by: step, heading: step.angle)
                let corrected = ChaseCity.move(p, by: .zero, heading: step.angle)
                #expect(p.distance(to: corrected) < 1e-7)
            }
            #expect(offset < 0 ? p.x < corner.x : p.y < corner.y)
        }
    }

    @Test func cruisersReachDriversParkedAgainstAWall() {
        for x in [-435.0, -420.0] {
            var game = CashChaseSimulation(players: [ids[0]], seed: 42)
            game.drivers[0].position = .init(x: x, y: -156)
            game.drivers[0].shield = 0
            for _ in 0..<30 {
                _ = game.step(deltaTime: 1, inputs: [:])
                if game.drivers[0].shield > 0 { break }
            }
            #expect(game.drivers[0].shield > 0)
        }
    }

    @Test func diagonalShoveCannotCutAcrossAFacadeCorner() {
        let building = ChaseCity.buildings[0]
        let start = building + ArcadeVector(x: 96, y: 62)
        // The destination clears the top, but halfway there the car is inside both faces.
        let result = ChaseCity.move(start, by: .init(x: -2, y: 4), heading: 0)
        #expect(result == start + ArcadeVector(x: -0.5, y: 4))
        // A tangent that just grazes the same corner can continue diagonally.
        let tangent = ArcadeVector(x: -1, y: 4)
        #expect(ChaseCity.move(start, by: tangent, heading: 0) == start + tangent)
    }

    @Test func turningAtAWallClearsTheFrontCorner() {
        let building = ChaseCity.buildings[0]
        let position = building - ArcadeVector(x: 89, y: 0)
        let turned = ChaseCity.move(position, by: .zero, heading: .pi / 4)
        #expect(building.x - turned.x >= 72 + 40.5 / sqrt(2.0) - 1e-8)
    }

    @Test func aBillBehindTheScoreBarStillNeedsAGuide() {
        let game = CashChaseSimulation(players: [ids[0]], seed: 3)
        let size = CGSize(width: 1920, height: 1080)
        let point = game.bills[0] - ArcadeVector(angle: .pi / 2 - ChaseCity.angle, length: 499 / 2.35 / ChaseCity.tilt)
        var camera = ChaseCamera()
        camera.update(points: [ChaseCity.screen(point)], size: size, delta: 0)
        for players in 1...8 {
            #expect(camera.cashGuide(bills: [game.bills[0]], size: size, players: players) != nil)
            #expect(camera.cashGuide(bills: [game.bills[0], point], size: size, players: players) == nil)
        }
    }

    @Test func collisionCorrectionPrecedesPickup() {
        var game = CashChaseSimulation(players: ids, seed: 7)
        let bill = game.bills[0]
        var inputs: [PlayerID: ArcadeInput] = [:]
        for i in ids.indices {
            let sign = i == 0 ? -1.0 : 1.0
            game.drivers[i].position = bill + ArcadeVector(x: 32, y: sign * 17.1)
            game.drivers[i].velocity = ArcadeVector(x: -120, y: 0)
            let aim = ChaseCity.screen(.init(x: 0, y: -sign)).normalized()
            inputs[ids[i]] = ArcadeInput(axisX: aim.x, axisY: aim.y)
        }
        _ = game.step(deltaTime: 1.0 / 60, inputs: inputs)
        #expect(game.drivers.allSatisfy { $0.position.distance(to: bill) > 35 })
        #expect(game.bills.contains(bill))
    }

    @Test func simultaneousPickupPaysOnceAndIsReplacedAwayFromDrivers() {
        var game = CashChaseSimulation(players: ids, seed: 7)
        let bill = game.bills[0]
        let count = game.bills.count
        // A true tie at two legal positions after separation.
        game.drivers[0].position = bill - ArcadeVector(x: 0, y: 20)
        game.drivers[1].position = bill + ArcadeVector(x: 0, y: 20)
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

    @Test func footprintsMatchTheDrawnCarFromEverySide() throws {
        let car = ChaseFootprint(position: .zero)
        func gap(_ x: Double, _ y: Double, heading: Double) -> Double? {
            car.clearance(from: .init(position: .init(x: x, y: y), heading: heading))?.length
        }
        // Nose to tail, side by side, and one car across the other's nose.
        for (x, y, heading) in [(47.0, 0.0, 0.0), (0, 34, .pi), (40.5, 0, .pi / 2)] {
            #expect(gap(x * 1.01, y * 1.01, heading: heading) == nil)
            #expect(try #require(gap(x * 0.99, y * 0.99, heading: heading)) < 0.6)
        }
        // The corners of a turned car reach further than its sides.
        #expect(gap(47.5, 0, heading: .pi / 4) != nil)
        #expect(gap(53, 0, heading: .pi / 4) == nil)
    }

    @Test(arguments: [ArcadeVector(x: -584, y: 374), .init(x: 270, y: 110)])
    func vehiclesNeverOverlapInAPileUp(target: ArcadeVector) {
        let players = (0..<8).map { PlayerID($0) }
        var game = CashChaseSimulation(players: players, seed: 3)
        var overlaps = 0
        while game.elapsed < 20 {
            var inputs: [PlayerID: ArcadeInput] = [:]
            for driver in game.drivers {
                let route = ChaseCity.screen(ChaseCity.route(from: driver.position, to: target)).normalized()
                inputs[driver.id] = ArcadeInput(axisX: route.x, axisY: route.y)
            }
            _ = game.step(deltaTime: 1.0 / 60, inputs: inputs)
            let bodies = game.drivers.map(\.body) + game.police.map(\.body)
            for i in bodies.indices {
                overlaps += (0..<i).count { bodies[i].clearance(from: bodies[$0]) != nil }
            }
        }
        #expect(overlaps == 0)
    }

    @Test func aDriverCanShoveAQueueOfCruisers() {
        var game = CashChaseSimulation(players: [ids[0]], seed: 11)
        let start = ArcadeVector(x: -400, y: 110)
        game.drivers[0].position = start
        for (index, x) in [-352.0, -304].enumerated() {
            game.police[index].position = ArcadeVector(x: x, y: 110)
        }
        game.police.append(.init(body: .init(position: ArcadeVector(x: -256, y: 110))))
        let right = ChaseCity.screen(ArcadeVector(x: 1, y: 0)).normalized()
        // The driver is still protected, so the cruisers do not push back.
        _ = game.step(deltaTime: 1, inputs: [ids[0]: ArcadeInput(axisX: right.x, axisY: right.y)])
        #expect(game.drivers[0].position.x > start.x + 200)
    }

    @Test func onlyClosingCruisersCrashAndTheyRollBackBeforeSettingOff() {
        let middle = ChaseCity.crossings[7]
        let side = ArcadeVector(x: 20, y: 0)
        var game = CashChaseSimulation(players: [ids[0]], seed: 11)
        // The driver is still protected, so neither cruiser steers.
        func meet(speed: Double) -> CashChaseSimulation {
            var game = game
            game.police[0].position = middle - side
            game.police[1].position = middle + side
            game.police[0].velocity = ArcadeVector(x: speed, y: 0)
            game.police[1].velocity = ArcadeVector(x: -speed, y: 0)
            _ = game.step(deltaTime: 1.0 / 60, inputs: [:])
            return game
        }
        #expect(meet(speed: -250).police.allSatisfy { $0.stun == 0 })

        game = meet(speed: 250)
        #expect(game.police.allSatisfy { $0.stun > 0 })
        let headings = game.police.map(\.body.heading)
        #expect(headings == [0, .pi])
        let impact = game.police.map(\.position.x)
        _ = game.step(deltaTime: 0.4, inputs: [:])
        #expect(game.police[0].position.x < impact[0] - 10)
        #expect(game.police[1].position.x > impact[1] + 10)
        #expect(game.police.map(\.body.heading) == headings)
        _ = game.step(deltaTime: 0.6, inputs: [:])
        #expect(game.police.allSatisfy { $0.stun <= 0 && $0.velocity == .zero })
    }

    @Test func theSeedDealsOutTheStartingJunctions() {
        let players = (0..<4).map { PlayerID($0) }
        let starts = (1...12).map { seed in
            CashChaseSimulation(players: players, seed: seed).drivers.map(\.position)
        }
        let junctions = Set(starts[0].map { "\($0)" })
        #expect(junctions.count == 4)
        #expect(starts.allSatisfy { Set($0.map { "\($0)" }) == junctions })
        for seat in players.indices {
            #expect(Set(starts.map { "\($0[seat])" }).count > 1)
        }
    }

    @Test func harderBotsEarnMore() {
        func cash(_ difficulty: GameBotDifficulty) -> Int {
            (UInt64(1)...6).reduce(0) { total, seed in
                var game = CashChaseSimulation(players: [ids[0]], seed: seed)
                var random = ArcadeRandomNumberGenerator(seed: seed)
                while !game.isFinished {
                    let decision = game.botDecision(for: ids[0], difficulty: difficulty, random: &random)
                    let input = ArcadeInput(axisX: decision.axisX, axisY: decision.axisY)
                    _ = game.step(deltaTime: CashChaseSimulation.botReactionInterval(for: difficulty), inputs: [ids[0]: input])
                }
                return total + game.drivers[0].cash
            }
        }
        let easy = cash(.easy)
        let normal = cash(.normal)
        let hard = cash(.hard)
        #expect(Double(normal) > Double(easy) * 1.2)
        #expect(Double(hard) > Double(normal) * 1.15)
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
