import PartyNet
import SpriteKit

@MainActor
final class CashChaseRenderer: ArcadeRenderer {
    private struct Vehicle {
        let body: SKNode
        let indicator: SKShapeNode
        let mark: SKLabelNode
    }

    private let ground = SKNode()
    private var cars: [Vehicle] = []
    private var cruisers: [Vehicle] = []
    private var cash: [SKNode] = []
    private var lastTrail = 0.0

    func build(in scene: ArcadeScene, simulation: CashChaseSimulation) {
        let camera = SKNode()
        camera.position = scene.point(ArcadeArena.center)
        camera.yScale = ChaseCity.tilt
        ground.zRotation = ChaseCity.angle
        camera.addChild(ground)
        scene.gameLayer.addChild(camera)
        buildStreets()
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

    /// The streets, low roofs and shadows stay below every vehicle so even
    /// a car tight against the back wall remains visible on the shared TV.
    private func buildStreets() {
        box(ground, "#203348", 0, -9, 1216, 796, -2)
        box(ground, "#E6E9ED", 0, 0, 1210, 790, -1)
        box(ground, "#505660", 0, 0, 1200, 780, 0)
        for x in ChaseCity.columns {
            for y in ChaseCity.rows {
                if x < 540 {
                    for offset in [65.0, 100, 135, 170, 205] {
                        box(ground, "#F8F8ED", x + offset, y, 20, 3, 1)
                    }
                    for stripe in stride(from: -35.0, through: 35, by: 10) {
                        for edge in [49.0, 221] {
                            box(ground, "#FFFFFF", x + edge, y + stripe, 14, 6, 1)
                        }
                    }
                }
                if y < 330 {
                    for offset in [68.0, 110, 152] {
                        box(ground, "#F8F8ED", x, y + offset, 3, 22, 1)
                    }
                }
            }
        }

        for (i, p) in ChaseCity.buildings.enumerated() {
            let trim = ["#FF664C", "#3887F5", "#12C6AB", "#FFAC32"][i % 4]
            let roof = ["#ECE5D8", "#AFD0F2", "#ACEDAA", "#FFE3AE"][i % 4]
            box(ground, "#DBE0E8", p.x, p.y, 178, 128, 1)
            box(ground, "#949EAE", p.x - 9, p.y - 8, 148, 98, 2)
            box(ground, "#39485C", p.x, p.y, 144, 94, 3)
            for offset in stride(from: -60.0, through: 60, by: 20) {
                box(ground, "#91DAE5", p.x + offset, p.y - 39, 14, 13, 4)
            }
            box(ground, trim, p.x, p.y + 15, 144, 94, 4)
            box(ground, roof, p.x, p.y + 15, 134, 84, 5)
            for offset in [-48.0, -27] {
                box(ground, "#ADB8BE", p.x + offset, p.y + 34, 17, 15, 5.1)
                box(ground, "#798991", p.x + offset, p.y + 34, 10, 8, 5.2)
            }
            for stripe in -4...4 {
                box(ground, stripe.isMultiple(of: 2) ? trim : "#FFFFFF",
                    p.x + Double(stripe * 9), p.y - 36, 9, 11, 5)
            }
        }
        for park in ChaseCity.parks {
            box(ground, "#D9E2DF", park.x, park.y, 178, 128, 1)
            box(ground, "#9BD34E", park.x, park.y, 160, 110, 2)
            box(ground, "#E3D7AF", park.x, park.y, 160, 14, 3)
            for offset in [-55.0, 0, 55] {
                let y = park.y + (offset == 0 ? -31 : 31)
                box(ground, "#639B42", park.x + offset - 9, y - 6, 31, 19, 3)
                box(ground, "#26743F", park.x + offset, y, 25, 25, 4).zRotation = 0.6
                box(ground, "#51AB45", park.x + offset, y + 6, 18, 18, 5).zRotation = 0.6
            }
        }
        let pump = ChaseCity.station
        box(ground, "#777F89", pump.x, pump.y, 176, 124, 1)
        for offset in [-50.0, 0, 50] {
            box(ground, "#FFFFFF", pump.x + offset, pump.y, 15, 24, 2)
            box(ground, "#FF5038", pump.x + offset, pump.y, 10, 14, 3)
        }
        box(ground, "#16B6FA", pump.x, pump.y + 31, 140, 46, 4)
        box(ground, "#F6EDCC", pump.x, pump.y + 33, 134, 36, 5)
    }

    private func vehicle(color: SKColor, police: Bool) -> Vehicle {
        let body = SKNode()
        body.zPosition = police ? 9 : 12
        ground.addChild(body)
        box(body, "#222834", -3, -4, 47, 30, 0)
        box(body, "#FFFFFF", 0, 0, 46, 29, 1)
        box(body, "#FFFFFF", 0, 0, 43, 26, 2).color = color
        box(body, "#192B42", 0, 0, 27, 23, 3)
        if police { box(body, "#FFFFFF", -2, 0, 17, 23, 4) }
        for y in [-9.0, 9] {
            box(body, "#FFFBA4", 21, y, 4, 6, 4)
            box(body, "#FA492C", -21, y, 3, 6, 4)
        }
        if police {
            for y in [-6.0, 6] {
                let light = box(body, y < 0 ? "#FF182F" : "#169BFF", 0, y, 9, 12, 5)
                light.run(.repeatForever(.sequence([.fadeAlpha(to: 0.3, duration: 0.18), .fadeIn(withDuration: 0.18)])))
            }
        }
        let indicator = SKShapeNode()
        indicator.lineWidth = 5
        indicator.zPosition = 18
        let mark = label("", size: 18)
        mark.zRotation = -ChaseCity.angle
        mark.yScale = 1 / ChaseCity.tilt
        if !police {
            ground.addChild(indicator)
            ground.addChild(mark)
        }
        return Vehicle(body: body, indicator: indicator, mark: mark)
    }

    func render(_ simulation: CashChaseSimulation, events: [ArcadeEvent], in scene: ArcadeScene) {
        let trails = simulation.elapsed - lastTrail > 0.075
        if trails { lastTrail = simulation.elapsed }
        for (node, point) in zip(cash, simulation.bills) {
            node.position = scene.point(point)
        }
        while cruisers.count < simulation.police.count {
            cruisers.append(vehicle(color: .partyHex("#17212B"), police: true))
        }
        for (car, cop) in zip(cruisers, simulation.police) {
            car.body.position = scene.point(cop.position)
            if cop.velocity.length > 1 { car.body.zRotation = cop.velocity.angle }
            if trails && cop.stun > 0 { smoke(at: cop.position) }
        }
        for (car, driver) in zip(cars, simulation.drivers) {
            car.body.isHidden = !driver.active
            car.mark.isHidden = !driver.active
            let ring = car.indicator
            ring.isHidden = !driver.active || (driver.shield <= 0 && driver.pursuit == 0)
            guard driver.active else { continue }
            car.body.position = scene.point(driver.position)
            car.mark.position = car.body.position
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
            let turn = abs(arcadeAngleDifference(from: car.body.zRotation, to: driver.velocity.angle))
            car.body.zRotation = driver.velocity.angle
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
