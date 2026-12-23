import Foundation
import PartyBoxCore
import PartyGameRuntime
import PartyNet

/// Ground coordinates are centered on the district. Only the camera and
/// controller axes use the rotated, foreshortened TV coordinate system.
enum ChaseCity {
    static let angle = 0.24
    static let tilt = 0.81
    static let columns = [-540.0, -270, 0, 270, 540]
    static let rows = [-330.0, -110, 110, 330]
    static let crossings = rows.flatMap { y in columns.map { ArcadeVector(x: $0, y: y) } }
    static let spawnPoints = crossings + rows.flatMap { y in
        columns.dropLast().map { ArcadeVector(x: $0 + 135, y: y) }
    }
    static let parks = [ArcadeVector(x: -135, y: 0), ArcadeVector(x: 405, y: 220)]
    static let station = ArcadeVector(x: 135, y: -220)
    static let buildings = [-220.0, 0, 220].flatMap { y in
        [-405.0, -135, 135, 405].map { ArcadeVector(x: $0, y: y) }
    }.filter { !parks.contains($0) && $0 != station }

    static func screen(_ v: ArcadeVector) -> ArcadeVector {
        let axis = ArcadeVector(angle: angle)
        let rotated = axis * v.x + axis.perpendicular * v.y
        return ArcadeVector(x: rotated.x, y: rotated.y * tilt)
    }

    static func steering(_ input: ArcadeVector) -> ArcadeVector {
        let axis = ArcadeVector(angle: angle)
        let v = ArcadeVector(x: input.x, y: input.y / tilt)
        return ArcadeVector(x: v.dot(axis), y: v.dot(axis.perpendicular)).normalized()
    }

    static func onGrass(_ p: ArcadeVector) -> Bool {
        parks.contains { abs(p.x - $0.x) < 80 && abs(p.y - $0.y) < 55 }
    }

    // Facades measure 144 × 94. Include a 16-point vehicle radius.
    static func blocked(_ p: ArcadeVector) -> Bool {
        buildings.contains { abs(p.x - $0.x) < 88 && abs(p.y - $0.y) < 63 }
    }

    /// Slide along walls instead of stopping on diagonal contact.
    static func move(_ p: ArcadeVector, by delta: ArcadeVector) -> ArcadeVector {
        var next = p
        next.x = min(584, max(-584, p.x + delta.x))
        if blocked(next) { next.x = p.x }
        next.y = min(374, max(-374, p.y + delta.y))
        if blocked(next) { next.y = p.y }
        return next
    }

    /// On this rectangular grid every pair of junctions has a Manhattan
    /// route. Choose the first turn, cutting straight across open lots.
    static func route(from p: ArcadeVector, to goal: ArcadeVector) -> ArcadeVector {
        func clear(_ offset: ArcadeVector) -> Bool {
            let steps = Int(offset.length / 18) + 1
            return !(1..<steps).contains { blocked(p + offset * (Double($0) / Double(steps))) }
        }
        if clear(goal - p) { return (goal - p).normalized() }
        var best = Double.infinity
        var direction = goal - p
        for junction in crossings {
            let leg = junction - p
            guard leg.length > 35, leg.length < 340 else { continue }
            let remaining = goal - junction
            let distance = leg.length + abs(remaining.x) + abs(remaining.y)
            if distance < best && clear(leg) {
                best = distance
                direction = leg
            }
        }
        return direction.normalized()
    }
}

struct CashChaseSimulation: ArcadeSimulation {
    static let protectionTime = 2.0
    static let captureTime = 0.65

    struct Driver: Sendable, Equatable {
        let id: PlayerID
        var position: ArcadeVector
        var velocity = ArcadeVector.zero
        var cash = 0
        var shield = CashChaseSimulation.protectionTime
        var pursuit = 0.0
        var active = true
    }

    struct Cruiser: Sendable, Equatable {
        var position: ArcadeVector
        var velocity = ArcadeVector.zero
        var stun = 0.0
        var aim = ArcadeVector.zero
    }

    static let duration = 60.0
    private var random: ArcadeRandomNumberGenerator
    private(set) var elapsed = 0.0
    var drivers: [Driver]
    var police: [Cruiser] = []
    private(set) var bills: [ArcadeVector] = []
    private var nextDecision = 0.0
    var timeRemaining: Double? { Self.duration - elapsed }
    var isFinished: Bool { elapsed >= Self.duration || !drivers.contains(where: \.active) }

    init(players: [PlayerID], seed: UInt64) {
        random = .init(seed: seed)
        let seats = [5, 14, 3, 16, 1, 18, 9, 10]
        drivers = zip(players, seats).map { Driver(id: $0, position: ChaseCity.crossings[$1]) }
        for _ in 0..<(2 + players.count / 2) { addCruiser() }
        for _ in 0..<(4 + players.count / 2) { addBill() }
    }

    func isActive(_ playerID: PlayerID) -> Bool {
        drivers.contains { $0.id == playerID && $0.active }
    }

    private func safestSpawn() -> ArcadeVector {
        let occupied = drivers.filter(\.active).map(\.position) + police.map(\.position)
        // A capture must not immediately pay back the penalty with a pickup.
        var safest = ArcadeVector.zero
        var best = -1.0
        for point in ChaseCity.spawnPoints where !bills.contains(point) {
            let clearance = occupied.map { ($0 - point).lengthSquared }.min() ?? 0
            if clearance > best {
                best = clearance
                safest = point
            }
        }
        return safest
    }

    private mutating func addCruiser() {
        let point = safestSpawn()
        police.append(Cruiser(position: point))
    }

    private mutating func addBill() {
        let available = ChaseCity.crossings.filter { p in
            !bills.contains(p) && !drivers.contains { $0.active && $0.position.distance(to: p) < 65 }
        }
        guard !available.isEmpty else { return }
        bills.append(available[random.index(below: available.count)])
    }

    mutating func step(deltaTime: Double, inputs: [PlayerID: ArcadeInput]) -> [ArcadeEvent] {
        guard !isFinished, deltaTime > 0 else { return [] }
        var events: [ArcadeEvent] = []
        let end = min(Self.duration, elapsed + deltaTime)
        while elapsed < end {
            let dt = min(1.0 / 60, end - elapsed)
            elapsed = min(end, elapsed + dt)
            for i in drivers.indices where drivers[i].active {
                let input = inputs[drivers[i].id] ?? .idle
                let speed = ChaseCity.onGrass(drivers[i].position) ? 190.0 : 345.0
                let direction = ChaseCity.steering(input.vector)
                let desired: ArcadeVector = direction * (speed * input.magnitude)
                drivers[i].velocity += (desired - drivers[i].velocity) * (dt * 7)
                drivers[i].position = ChaseCity.move(drivers[i].position, by: drivers[i].velocity * dt)
                drivers[i].shield = max(0, drivers[i].shield - dt)
            }
            updatePolice(dt)
            collect(&events)
            separateVehicles()
            checkCaptures(dt, events: &events)
        }
        if Self.duration - elapsed < 1e-8 { elapsed = Self.duration }
        return events
    }

    private mutating func collect(_ events: inout [ArcadeEvent]) {
        for slot in bills.indices.reversed() {
            let point = bills[slot]
            var nearest: Int?
            var best = 35.0 * 35.0
            for i in drivers.indices where drivers[i].active {
                let distance = (drivers[i].position - point).lengthSquared
                if distance < best {
                    nearest = i
                    best = distance
                }
            }
            guard let i = nearest else { continue }
            drivers[i].cash += 100
            events.append(.cue(drivers[i].id, colorHex: ArcadeOutcomeBuilder.winnerColor, haptic: .lightImpact))
            bills.remove(at: slot)
            addBill()
        }
    }

    /// Resolve overlaps in stable seat order. Police yield to drivers so a
    /// cruiser cannot pin a player against a wall during spawn protection.
    private mutating func separateVehicles() {
        for i in drivers.indices where drivers[i].active {
            for j in 0..<i where drivers[j].active {
                let offset = drivers[i].position - drivers[j].position
                guard offset.lengthSquared < 36 * 36 else { continue }
                let axis = offset.length > 0.001 ? offset.normalized() : ArcadeVector(x: 1, y: 0)
                let correction = axis * ((36 - offset.length) / 2)
                drivers[i].position = ChaseCity.move(drivers[i].position, by: correction)
                drivers[j].position = ChaseCity.move(drivers[j].position, by: -correction)
            }
            for j in police.indices {
                let offset = police[j].position - drivers[i].position
                guard offset.lengthSquared < 36 * 36 else { continue }
                let axis = offset.length > 0.001 ? offset.normalized() : ArcadeVector(x: 1, y: 0)
                police[j].position = ChaseCity.move(police[j].position, by: axis * (36 - offset.length))
            }
        }
    }

    private mutating func updatePolice(_ dt: Double) {
        let speed = arcadeRamp(from: 205, to: 305, start: 0, end: 60, at: elapsed)
        if elapsed >= nextDecision {
            nextDecision = elapsed + 0.2
            if police.count < 2 + drivers.count / 2 + Int(elapsed / 15), elapsed < Self.duration {
                addCruiser()
            }
            let targets = drivers.filter { $0.active && $0.shield <= 0 }
            for i in police.indices {
                let p = police[i].position
                guard let target = targets.min(by: {
                    ($0.position - p).lengthSquared < ($1.position - p).lengthSquared
                }) else {
                    police[i].aim = .zero
                    continue
                }
                let intercept = target.position + target.velocity * (i.isMultiple(of: 2) ? 0.24 : 0)
                let goal = ChaseCity.blocked(intercept) ? target.position : intercept
                police[i].aim = ChaseCity.route(from: p, to: goal)
            }
        }
        for i in police.indices {
            if police[i].stun > 0 {
                police[i].stun -= dt
                continue
            }
            police[i].velocity += (police[i].aim * speed - police[i].velocity) * (dt * 5)
            police[i].position = ChaseCity.move(police[i].position, by: police[i].velocity * dt)
            for j in 0..<i where police[j].stun <= 0 {
                guard police[i].position.distance(to: police[j].position) < 34,
                      (police[i].velocity - police[j].velocity).length > 170 else { continue }
                for index in [i, j] {
                    police[index].velocity = -police[index].velocity * 0.4
                    police[index].stun = 0.85
                }
                break
            }
        }
    }

    private mutating func checkCaptures(_ dt: Double, events: inout [ArcadeEvent]) {
        for i in drivers.indices where drivers[i].active && drivers[i].shield <= 0 {
            let p = drivers[i].position
            let close = police.filter { $0.stun <= 0 && $0.position.distance(to: p) < 51 }.count
            drivers[i].pursuit = max(0, drivers[i].pursuit + dt * (close == 0 ? -2 : Double(close)))
            guard drivers[i].pursuit >= Self.captureTime else { continue }
            let spawn = safestSpawn()
            drivers[i].position = spawn
            drivers[i].velocity = .zero
            drivers[i].cash = max(0, drivers[i].cash - 100)
            drivers[i].shield = Self.protectionTime
            drivers[i].pursuit = 0
            events += [.sound(.heavyImpact), .cue(drivers[i].id, colorHex: ArcadeOutcomeBuilder.hitColor, haptic: .heavyImpact)]
        }
    }

    func botDecision(for playerID: PlayerID, difficulty: GameBotDifficulty,
                     random: inout ArcadeRandomNumberGenerator) -> ArcadeBotDecision {
        guard !isFinished, let driver = drivers.first(where: { $0.id == playerID && $0.active }) else { return .idle }
        func cost(_ bill: ArcadeVector) -> Double {
            let danger = difficulty == .easy ? 0 : police.filter { $0.position.distance(to: bill) < 100 }.count
            return driver.position.distance(to: bill) + Double(danger) * 150
        }
        guard let target = bills.min(by: { cost($0) < cost($1) }) else { return .idle }
        let direction = ChaseCity.route(from: driver.position, to: target)
        return .init(vector: ChaseCity.screen(direction).normalized())
    }

    mutating func forfeit(_ playerID: PlayerID) -> [ArcadeEvent] {
        guard !isFinished, let i = drivers.firstIndex(where: { $0.id == playerID && $0.active }) else { return [] }
        drivers[i].active = false
        return [.eliminated(playerID)]
    }

    func scoreLine(for playerID: PlayerID) -> String {
        "$\(drivers.first { $0.id == playerID }?.cash ?? 0)"
    }

    func ranking() -> [ArcadeRankEntry] {
        drivers.sorted {
            if $0.active != $1.active { return $0.active }
            return $0.cash > $1.cash
        }.map { .init(playerID: $0.id, score: $0.cash, detail: "$\($0.cash)", placementGroup: $0.cash) }
    }

    var resultMetric: MatchMetric {
        .init(id: "most-cash", label: "Most cash", value: "$\(drivers.filter(\.active).map(\.cash).max() ?? 0)")
    }
}
