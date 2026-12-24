import PartyNet
import SpriteKit

/// Frame the projected positions, keeping space above the action for scores.
/// Follow smoothly, but immediately include a driver who respawns across town.
struct ChaseCamera {
    private(set) var origin = ArcadeVector.zero
    private(set) var zoom = 1.0
    private var previousSize = CGSize.zero

    /// A single guide toward the nearest bill when the camera or score bar hides every pickup.
    func cashGuide(bills: [ArcadeVector], size: CGSize, players: Int) -> ArcadeVector? {
        let scale = min(size.width / 1920, size.height / 1080)
        guard scale > 0 else { return nil }
        let center = ArcadeVector(x: size.width / 2, y: size.height / 2 - 40 * scale)
        let halfWidth = center.x - 100 * scale
        let halfHeight = size.height / 2 - 165 * scale
        let offsets = bills.map { origin + ChaseCity.screen($0) * zoom - center }
        let inset = 22 * zoom
        let covered = ArcadeScoreBar(size: size, players: players).bounds.insetBy(dx: -inset, dy: -inset)
        guard !offsets.contains(where: {
            let p = $0 + center
            return !covered.contains(CGPoint(x: p.x, y: p.y))
                && p.x >= inset && p.x <= size.width - inset && p.y >= inset && p.y <= size.height - inset
        }),
              let closest = offsets.min(by: { $0.lengthSquared < $1.lengthSquared }) else { return nil }
        let ratio = max(abs(closest.x) / halfWidth, abs(closest.y) / halfHeight)
        return closest / ratio
    }

    mutating func update(points: [ArcadeVector], size: CGSize, delta: Double) {
        guard let first = points.first, size.width > 0, size.height > 0 else { return }
        var left = first.x
        var right = first.x
        var bottom = first.y
        var top = first.y
        for point in points.dropFirst() {
            left = min(left, point.x)
            right = max(right, point.x)
            bottom = min(bottom, point.y)
            top = max(top, point.y)
        }
        let scale = min(size.width / 1920, size.height / 1080)
        let width = size.width - 200 * scale
        let height = size.height - 230 * scale
        let targetZoom = min(2.35 * scale, width / (right - left + 280), height / (top - bottom + 200))
        let reset = previousSize != size
        previousSize = size
        let blend = reset ? 1 : 1 - exp(-delta * 6)
        let nextZoom = zoom + (targetZoom - zoom) * blend
        zoom = min(nextZoom, width / (right - left + 90), height / (top - bottom + 90))
        let center = ArcadeVector(x: size.width / 2, y: size.height / 2 - 40 * scale)
        let focus = ArcadeVector(x: (left + right) / 2, y: (top + bottom) / 2)
        let target = center - focus * zoom
        origin += (target - origin) * blend
        let padding = 40 * zoom
        origin.x = min(center.x + width / 2 - padding - right * zoom,
                       max(center.x - width / 2 + padding - left * zoom, origin.x))
        origin.y = min(center.y + height / 2 - padding - top * zoom,
                       max(center.y - height / 2 + padding - bottom * zoom, origin.y))
    }
}

@MainActor
final class CashChaseRenderer: ArcadeRenderer {
    private struct Vehicle {
        let body: SKNode
        let deck: SKNode
        let indicator: SKShapeNode
        let mark: SKLabelNode

        func position(at point: CGPoint, heading: Double) {
            body.position = point
            body.zRotation = heading
            // Raise the roof toward screen-up regardless of which way the car faces.
            let rise = ArcadeVector(angle: .pi / 2 - ChaseCity.angle - body.zRotation, length: 6)
            deck.position = CGPoint(x: rise.x, y: rise.y)
        }
    }

    private let viewport = SKNode()
    private var framing = ChaseCamera()
    private var lastFrame = 0.0
    private var districtTiles: [SKSpriteNode] = []
    private let ground = SKNode()
    private var cars: [Vehicle] = []
    private var cruisers: [Vehicle] = []
    private var cash: [SKNode] = []
    private let guide = SKNode()
    private let badge = SKShapeNode(circleOfRadius: 27)
    private var lastTrail = 0.0

    func build(in scene: ArcadeScene, simulation: CashChaseSimulation) {
        ground.zRotation = ChaseCity.angle
        viewport.addChild(ground)
        scene.gameLayer.addChild(viewport)
        let texture = ChaseDistrict.texture()
        let tile = SKSpriteNode(texture: texture)
        tile.zPosition = -1
        ground.addChild(tile)
        districtTiles.append(tile)
        guide.zPosition = 29
        scene.addChild(guide)
        let arrow = label("➤", size: 44)
        arrow.fontColor = .partyHex("#4AEA70")
        arrow.position.x = 38
        guide.addChild(arrow)
        badge.fillColor = .partyHex("#103C2B")
        badge.strokeColor = .partyHex("#4AEA70")
        badge.lineWidth = 4
        badge.addChild(label("$", size: 35))
        guide.addChild(badge)
        for driver in simulation.drivers {
            let car = vehicle(color: scene.color(for: driver.id), police: false)
            car.mark.text = scene.info(for: driver.id)?.mark.glyph
            cars.append(car)
        }
        for _ in simulation.bills {
            let bill = box(ground, "#FFFBA4", 0, 0, 41, 27, 6)
            box(bill, "#4AEA70", 0, 0, 36, 22, 1)
            let symbol = label("$", size: 23)
            symbol.fontColor = .partyHex("#103C2B")
            bill.addChild(symbol)
            bill.run(.repeatForever(.sequence([.scale(to: 1.13, duration: 0.4), .scale(to: 1, duration: 0.4)])))
            cash.append(bill)
        }
    }

    private func frameDrivers(_ simulation: CashChaseSimulation, in scene: ArcadeScene) {
        let points = simulation.drivers.filter(\.active).map { ChaseCity.screen($0.position) }
        let dt = max(0, simulation.elapsed - lastFrame)
        lastFrame = simulation.elapsed
        framing.update(points: points, size: scene.size, delta: dt)
        viewport.xScale = framing.zoom
        viewport.yScale = framing.zoom * ChaseCity.tilt
        viewport.position = scene.point(framing.origin)
        if let offset = framing.cashGuide(bills: simulation.bills, size: scene.size, players: scene.players.count) {
            let scale = min(scene.size.width / 1920, scene.size.height / 1080)
            guide.isHidden = false
            guide.setScale(scale)
            guide.position = CGPoint(x: scene.size.width / 2 + offset.x,
                                     y: scene.size.height / 2 - 40 * scale + offset.y)
            guide.zRotation = offset.angle
            badge.zRotation = -offset.angle
        } else {
            guide.isHidden = true
        }

        // Tile only as far as the current window can see, including ultrawide Macs.
        let width = Double(ChaseDistrict.width)
        let height = Double(ChaseDistrict.height)
        let halfWidth = scene.size.width / (2 * framing.zoom)
        let halfHeight = scene.size.height / (2 * framing.zoom * ChaseCity.tilt)
        let radius = hypot(halfWidth, halfHeight) + 900
        let columns = min(5, Int(radius / width + 0.5))
        let rows = min(5, Int(radius / height + 0.5))
        let count = (2 * columns + 1) * (2 * rows + 1)
        guard count != districtTiles.count else { return }
        while districtTiles.count > count { districtTiles.removeLast().removeFromParent() }
        var index = 0
        for x in -columns...columns {
            for y in -rows...rows {
                if index == districtTiles.count {
                    let tile = SKSpriteNode(texture: districtTiles[0].texture)
                    tile.zPosition = -1
                    ground.addChild(tile)
                    districtTiles.append(tile)
                }
                districtTiles[index].position = CGPoint(x: Double(x) * width, y: Double(y) * height)
                index += 1
            }
        }
    }

    private func vehicle(color: SKColor, police: Bool) -> Vehicle {
        let body = SKNode()
        body.zPosition = police ? 8 : 16
        ground.addChild(body)
        // The bumpers and wheels mark the edges that collisions use.
        box(body, "#181C26", -3, -4, ChaseFootprint.length, 30, -1).alpha = 0.55
        box(body, "#202635", 0, 0, ChaseFootprint.length, 27, 0)
        for axle in [-14.0, 14] {
            box(body, "#111523", axle, 0, 10, ChaseFootprint.width, 1)
        }
        let deck = SKNode()
        deck.zPosition = 2
        body.addChild(deck)
        box(deck, "#FFFFFF", 0, 0, 46, 29, 1)
        box(deck, "#FFFFFF", 0, 0, 44, 27, 2).color = color
        box(deck, "#192B42", -1, 0, 26, 21, 3)
        box(deck, "#81A6BB", 11, 0, 4, 19, 4)
        if police { box(deck, "#FFFFFF", -2, 0, 17, 23, 4) }
        for y in [-9.0, 9] {
            box(deck, "#FFFBA4", 21, y, 4, 6, 4)
            box(deck, "#FA492C", -21, y, 3, 6, 4)
        }
        if police {
            for y in [-6.0, 6] {
                let light = box(deck, y < 0 ? "#FF182F" : "#169BFF", 0, y, 9, 12, 5)
                light.run(.repeatForever(.sequence([.fadeAlpha(to: 0.3, duration: 0.18), .fadeIn(withDuration: 0.18)])))
            }
        }
        let indicator = SKShapeNode()
        indicator.lineWidth = 5
        indicator.zPosition = 24
        let mark = label("", size: 18)
        mark.zPosition = 25
        mark.zRotation = -ChaseCity.angle
        mark.yScale = 1 / ChaseCity.tilt
        if !police {
            ground.addChild(indicator)
            ground.addChild(mark)
        }
        return Vehicle(body: body, deck: deck, indicator: indicator, mark: mark)
    }

    func render(_ simulation: CashChaseSimulation, events: [ArcadeEvent], in scene: ArcadeScene) {
        frameDrivers(simulation, in: scene)
        let trails = simulation.elapsed - lastTrail > 0.075
        if trails { lastTrail = simulation.elapsed }
        for (node, point) in zip(cash, simulation.bills) {
            node.position = scene.point(point)
        }
        while cruisers.count < simulation.police.count {
            cruisers.append(vehicle(color: .partyHex("#17212B"), police: true))
        }
        for (car, cop) in zip(cruisers, simulation.police) {
            car.position(at: scene.point(cop.position), heading: cop.body.heading)
            if trails && cop.stun > 0 { smoke(at: cop.position) }
        }
        for (car, driver) in zip(cars, simulation.drivers) {
            car.body.isHidden = !driver.active
            car.mark.isHidden = !driver.active
            let ring = car.indicator
            ring.isHidden = !driver.active || (driver.shield <= 0 && driver.pursuit == 0)
            guard driver.active else { continue }
            let turn = abs(arcadeAngleDifference(from: car.body.zRotation, to: driver.body.heading))
            car.position(at: scene.point(driver.position), heading: driver.body.heading)
            car.mark.position = scene.point(driver.position + ArcadeVector(angle: .pi / 2 - ChaseCity.angle, length: 6))
            ring.position = car.body.position
            if !ring.isHidden {
                let protected = driver.shield > 0
                ring.strokeColor = .partyHex(protected ? "#67FBFF" : "#FF352D")
                let fraction = protected ? driver.shield / CashChaseSimulation.protectionTime
                    : driver.pursuit / CashChaseSimulation.captureTime
                let path = CGMutablePath()
                path.addArc(center: .zero, radius: 31, startAngle: 0, endAngle: fraction * 2 * .pi, clockwise: false)
                ring.path = path
            }
            guard driver.velocity.length > 1 else { continue }
            if trails && turn > 0.045 && driver.velocity.length > 120 {
                let axis = driver.velocity.normalized()
                let rear = driver.position - axis * 19
                for y in [-9.0, 9] {
                    let p = rear + axis.perpendicular * y
                    let skid = box(ground, "#2A3039", p.x, p.y, 23, 4, 5.5)
                    skid.zRotation = axis.angle
                    skid.run(.sequence([.fadeOut(withDuration: 1), .removeFromParent()]))
                }
                smoke(at: rear)
            }
        }
    }

    private func smoke(at position: ArcadeVector) {
        let puff = box(ground, "#E6ECF0", position.x, position.y, 12, 12, 8)
        puff.alpha = 0.65
        puff.run(.sequence([.group([.scale(to: 2, duration: 0.4), .fadeOut(withDuration: 0.4),
                                    .moveBy(x: -14, y: 15, duration: 0.4)]), .removeFromParent()]))
    }

    @discardableResult
    private func box(_ parent: SKNode, _ hex: String, _ x: Double, _ y: Double,
                     _ width: Double, _ height: Double, _ z: Double) -> SKSpriteNode {
        let node = SKSpriteNode(color: .partyHex(hex), size: CGSize(width: width, height: height))
        node.position = CGPoint(x: x, y: y)
        node.zPosition = z
        parent.addChild(node)
        return node
    }

    private func label(_ text: String, size: CGFloat) -> SKLabelNode {
        let node = SKLabelNode(fontNamed: "AvenirNext-Heavy")
        node.verticalAlignmentMode = .center
        node.fontSize = size
        node.text = text
        node.zPosition = 20
        return node
    }
}
