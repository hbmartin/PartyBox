import Foundation
import PartyBoxCore
import PartyGameRuntime
import PartyNet

/// Ground coordinates are centered on the district. Only the camera and
/// controller axes use the rotated, foreshortened TV coordinate system.
enum ChaseCity {
    static let angle = 0.59
    static let tilt = 0.68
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

    // Plan for the widest turn. Actual contacts use the vehicle's current heading.
    static func blocked(_ p: ArcadeVector) -> Bool {
        let radius = hypot(ChaseFootprint.length, ChaseFootprint.width) / 2
        return buildings.contains { abs(p.x - $0.x) < 72 + radius && abs(p.y - $0.y) < 47 + radius }
    }

    /// Project the car onto the facade axes. A turn against a wall can widen
    /// the car even without translation, so first resolve any new penetration.
    static func move(_ p: ArcadeVector, by delta: ArcadeVector, heading: Double) -> ArcadeVector {
        let forward = ArcadeVector(angle: heading)
        let c = abs(forward.x)
        let s = abs(forward.y)
        let dx = 72 + (c * ChaseFootprint.length + s * ChaseFootprint.width) / 2
        let dy = 47 + (s * ChaseFootprint.length + c * ChaseFootprint.width) / 2
        let along = 72 * c + 47 * s + ChaseFootprint.length / 2
        let across = 72 * s + 47 * c + ChaseFootprint.width / 2

        // A facade corner can lie inside the car's bounding box but outside its body.
        func overlaps(_ offset: ArcadeVector) -> Bool {
            let tolerance = 1e-8
            return abs(offset.x) < dx - tolerance && abs(offset.y) < dy - tolerance
                && abs(offset.dot(forward)) < along - tolerance
                && abs(offset.dot(forward.perpendicular)) < across - tolerance
        }

        var next = p
        for building in buildings {
            let offset = next - building
            guard overlaps(offset) else { continue }
            // Resolve a turn along the least penetrating axis, including the
            // bumper or side when just one building corner touched the car.
            var depth = Double.infinity
            var correction = ArcadeVector.zero
            func consider(_ axis: ArcadeVector, limit: Double) {
                let distance = offset.dot(axis)
                let overlap = limit - abs(distance)
                if overlap < depth {
                    depth = overlap
                    correction = axis * copysign(overlap, distance)
                }
            }
            consider(.init(x: 1, y: 0), limit: dx)
            consider(.init(x: 0, y: 1), limit: dy)
            consider(forward, limit: along)
            consider(forward.perpendicular, limit: across)
            next += correction
        }

        // A shove can cross a corner even when both endpoints are clear. Clip
        // the path to each projected interval. Contact blocks travel only if
        // all four projections overlap at the same time during the move.
        func firstContact(_ travel: ArcadeVector) -> (time: Double, normal: ArcadeVector, building: ArcadeVector)? {
            var hit: (time: Double, normal: ArcadeVector, building: ArcadeVector)?
            for building in buildings {
                let offset = next - building
                guard abs(offset.x) < dx + abs(travel.x), abs(offset.y) < dy + abs(travel.y) else { continue }
                var entry = -Double.infinity
                var exit = 1.0
                var normal = ArcadeVector.zero
                func clip(_ axis: ArcadeVector, _ limit: Double) -> Bool {
                    let start = offset.dot(axis)
                    let change = travel.dot(axis)
                    guard abs(change) > 1e-10 else { return abs(start) < limit - 1e-8 }
                    let a = (-limit - start) / change
                    let b = (limit - start) / change
                    if min(a, b) > entry {
                        entry = min(a, b)
                        normal = axis
                    }
                    exit = min(exit, max(a, b))
                    return max(0, entry) < exit
                }
                guard clip(.init(x: 1, y: 0), dx), clip(.init(x: 0, y: 1), dy),
                      clip(forward, along), clip(forward.perpendicular, across),
                      entry >= -1e-7, entry < (hit?.time ?? 1) else { continue }
                hit = (max(0, entry), normal, building)
            }
            return hit
        }

        // Advance to contact before sliding. Sweep the slide too, in case it reaches another wall.
        var remaining = delta
        for _ in 0..<3 {
            let target = ArcadeVector(
                x: min(584, max(-584, next.x + remaining.x)),
                y: min(374, max(-374, next.y + remaining.y))
            )
            let travel = target - next
            guard let hit = firstContact(travel) else { return target }
            next += travel * hit.time
            let tangent = hit.normal.perpendicular
            var slide = travel.dot(tangent)
            // A driver pushes straight along its own heading. When a corner hits
            // off-center on the bumper, steer around it toward the nearer end.
            if abs(slide) < 1e-8, hit.normal == forward, c > 1e-8, s > 1e-8 {
                let offset = next - hit.building
                let corner = ArcadeVector(x: copysign(72, offset.x), y: copysign(47, offset.y))
                let lateral = (offset - corner).dot(tangent)
                if abs(lateral) > 1e-8 {
                    slide = travel.length * lateral / (ChaseFootprint.width / 2)
                }
            }
            guard abs(slide) > 1e-8 else { break }
            remaining = tangent * (slide * (1 - hit.time))
        }
        return next
    }

    /// On this rectangular grid every pair of junctions has a Manhattan
    /// route. Choose the first turn, cutting straight across open lots.
    static func route(from p: ArcadeVector, to goal: ArcadeVector, contactDistance: Double = 0) -> ArcadeVector {
        func clear(_ offset: ArcadeVector) -> Bool {
            let steps = Int(offset.length / 18) + 1
            return !(1..<steps).contains { blocked(p + offset * (Double($0) / Double(steps))) }
        }
        // Police only need a clear path up to body contact. The parked
        // driver's center can be inside the turning clearance beside a wall.
        let direct = goal - p
        let approach = direct.normalized() * max(0, direct.length - contactDistance)
        if clear(approach) { return direct.normalized() }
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

/// The ground a vehicle covers. The renderer draws bumpers and wheels to this
/// size, so what players see touching is what the simulation treats as contact.
struct ChaseFootprint: Sendable, Equatable {
    static let length = 47.0
    static let width = 34.0

    var position: ArcadeVector
    var heading = 0.0

    /// The shortest shift that takes this footprint just clear of `other`, or nil
    /// if they are clear already. `margin` widens the gap that counts as clear.
    func clearance(from other: ChaseFootprint, margin: Double = 0) -> ArcadeVector? {
        let offset = position - other.position
        guard offset.length < Self.length + Self.width + margin else { return nil }
        let axes = [heading, other.heading].flatMap { angle in
            [ArcadeVector(angle: angle), ArcadeVector(angle: angle).perpendicular]
        }
        // Two rectangles are apart exactly when one of their sides separates them.
        func reach(_ index: Int, along axis: ArcadeVector) -> Double {
            (abs(axes[index].dot(axis)) * Self.length + abs(axes[index + 1].dot(axis)) * Self.width) / 2
        }
        var shift = ArcadeVector.zero
        var least = Double.infinity
        for axis in axes {
            let along = offset.dot(axis)
            let depth = reach(0, along: axis) + reach(2, along: axis) + margin - abs(along)
            guard depth > 0 else { return nil }
            if depth < least {
                least = depth
                // The extra sliver lets a queue of cars settle in a few passes.
                shift = axis * (along < 0 ? -depth - 0.05 : depth + 0.05)
            }
        }
        return shift
    }

    /// Shift by `delta` as far as the walls allow.
    mutating func slide(by delta: ArcadeVector) {
        position = ChaseCity.move(position, by: delta, heading: heading)
    }
}

struct CashChaseSimulation: ArcadeSimulation {
    static let protectionTime = 2.0
    static let captureTime = 0.65
    /// Police this close to a driver's bodywork fill the capture ring.
    static let captureReach = 4.0

    struct Driver: Sendable, Equatable {
        let id: PlayerID
        var body: ChaseFootprint
        var velocity = ArcadeVector.zero {
            didSet { if velocity.length > 1 { body.heading = velocity.angle } }
        }
        var cash = 0
        var shield = CashChaseSimulation.protectionTime
        var pursuit = 0.0
        var active = true

        var position: ArcadeVector {
            get { body.position }
            set { body.position = newValue }
        }
    }

    struct Cruiser: Sendable, Equatable {
        var body: ChaseFootprint
        var velocity = ArcadeVector.zero {
            // A stunned cruiser rolls backwards, so it keeps the heading it crashed with.
            didSet { if stun <= 0, velocity.length > 1 { body.heading = velocity.angle } }
        }
        var stun = 0.0
        var aim = ArcadeVector.zero

        var position: ArcadeVector {
            get { body.position }
            set { body.position = newValue }
        }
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
        // The seed deals out the starting junctions so no seat always gets the
        // one closest to a cruiser.
        var seats = Array([5, 14, 3, 16, 1, 18, 9, 10].prefix(players.count))
        for index in stride(from: seats.count - 1, to: 0, by: -1) {
            seats.swapAt(index, random.index(below: index + 1))
        }
        drivers = zip(players, seats).map { Driver(id: $0, body: .init(position: ChaseCity.crossings[$1])) }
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
        police.append(Cruiser(body: .init(position: point)))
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
            let before = vehicles
            for i in drivers.indices where drivers[i].active {
                let input = inputs[drivers[i].id] ?? .idle
                let speed = ChaseCity.onGrass(drivers[i].position) ? 190.0 : 345.0
                let direction = ChaseCity.steering(input.vector)
                let desired: ArcadeVector = direction * (speed * input.magnitude)
                drivers[i].velocity += (desired - drivers[i].velocity) * (dt * 7)
                drivers[i].body.slide(by: drivers[i].velocity * dt)
                drivers[i].shield = max(0, drivers[i].shield - dt)
            }
            updatePolice(dt)
            separateVehicles(before: before)
            collect(&events)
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

    /// Every footprint in play, by seat and then by cruiser. Nil once a driver leaves.
    private var vehicles: [ChaseFootprint?] {
        get { drivers.map { $0.active ? $0.body : nil } + police.map(\.body) }
        set {
            for (index, body) in newValue.enumerated() {
                guard let body else { continue }
                if index < drivers.count {
                    drivers[index].body = body
                } else {
                    police[index - drivers.count].body = body
                }
            }
        }
    }

    /// Push touching vehicles apart until none overlap. Equals share the push.
    /// Police yield to drivers, so a cruiser only holds a driver up when a wall
    /// stops it from giving way.
    private mutating func separateVehicles(before: [ChaseFootprint?]) {
        var bodies = vehicles
        for _ in 0..<24 {
            var settled = true
            for i in bodies.indices {
                for j in 0..<i {
                    guard var upper = bodies[i], var lower = bodies[j],
                          let push = upper.clearance(from: lower) else { continue }
                    settled = false
                    upper.slide(by: i >= drivers.count && j < drivers.count ? push : push * 0.5)
                    // Whatever a wall stopped the first vehicle from giving falls to the other.
                    if let rest = lower.clearance(from: upper) { lower.slide(by: rest) }
                    if let rest = upper.clearance(from: lower) { upper.slide(by: rest) }
                    bodies[i] = upper
                    bodies[j] = lower
                }
            }
            if settled { break }
        }
        // In a jam with no room to give, vehicles stay where they last fitted.
        var held = Set<Int>()
        while let stuck = bodies.indices.first(where: { i in
            !held.contains(i) && i < before.count && bodies.indices.contains { j in
                guard i != j, let body = bodies[i], let other = bodies[j] else { return false }
                return body.clearance(from: other) != nil
            }
        }) {
            held.insert(stuck)
            bodies[stuck] = before[stuck]
        }
        vehicles = bodies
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
                police[i].aim = ChaseCity.route(from: p, to: goal, contactDistance: ChaseFootprint.width)
            }
        }
        for i in police.indices {
            if police[i].stun > 0 {
                // Roll back from the impact, then set off again from rest.
                police[i].stun -= dt
                police[i].velocity = police[i].stun > 0 ? police[i].velocity * (1 - dt * 5) : .zero
                police[i].body.slide(by: police[i].velocity * dt)
                continue
            }
            police[i].velocity += (police[i].aim * speed - police[i].velocity) * (dt * 5)
            police[i].body.slide(by: police[i].velocity * dt)
            for j in 0..<i where police[j].stun <= 0 {
                let closing = police[i].velocity - police[j].velocity
                guard closing.length > 170, (police[i].position - police[j].position).dot(closing) < 0,
                      police[i].body.clearance(from: police[j].body) != nil else { continue }
                for index in [i, j] {
                    // Stun first: it stops the rebound from turning the car round.
                    police[index].stun = 0.85
                    police[index].velocity = -police[index].velocity * 0.4
                }
                break
            }
        }
    }

    private mutating func checkCaptures(_ dt: Double, events: inout [ArcadeEvent]) {
        for i in drivers.indices where drivers[i].active && drivers[i].shield <= 0 {
            let body = drivers[i].body
            let close = police.filter {
                $0.stun <= 0 && $0.body.clearance(from: body, margin: Self.captureReach) != nil
            }.count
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
        // Easy bots dawdle, weave and ignore the police. Hard bots drive flat out
        // and leave a bill to any rival who will reach it first.
        let (throttle, weave): (Double, Double) = switch difficulty {
        case .easy: (0.65, 0.5)
        case .normal: (0.82, 0.2)
        case .hard: (1, 0)
        }
        func cost(_ bill: ArcadeVector) -> Double {
            let distance = driver.position.distance(to: bill)
            guard difficulty != .easy else { return distance }
            let danger = police.filter { $0.position.distance(to: bill) < 100 }.count
            let contested = difficulty == .hard && drivers.contains {
                $0.active && $0.id != playerID && $0.position.distance(to: bill) < distance
            }
            return distance + Double(danger) * 150 + (contested ? 150 : 0)
        }
        guard let target = bills.min(by: { cost($0) < cost($1) }) else { return .idle }
        let route = ChaseCity.route(from: driver.position, to: target)
        let heading = ArcadeVector(angle: route.angle + random.double(in: -weave...weave))
        return .init(vector: ChaseCity.screen(heading).normalized() * throttle)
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
