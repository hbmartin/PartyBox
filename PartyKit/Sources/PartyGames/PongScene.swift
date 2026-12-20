import PartyBoxCore
import PartyGameRuntime
import PartyNet
import SpriteKit

final class PongScene: SKScene {
    private let arenaCenter = CGPoint(x: 960, y: 540)
    private let arenaSize = CGSize(width: 1_000, height: 1_000)
    private let inputStore: InputStore
    private let localInputs: LocalBotInputs?
    private let playerInfo: [PlayerID: PlayerInfo]
    private let onEvents: ([PongEvent]) -> Void
    private var simulation: PongSimulation
    private var previousUpdateTime: TimeInterval?

    private let ballNode = SKShapeNode(circleOfRadius: PongSimulation.ballRadius)
    private let countdownLabel = SKLabelNode(fontNamed: "AvenirNext-Heavy")
    private var paddleNodes: [PaddleEdge: SKShapeNode] = [:]
    private var nameLabels: [PaddleEdge: SKLabelNode] = [:]
    private var lifeLabels: [PaddleEdge: SKLabelNode] = [:]
    private let onDeckLabel = SKLabelNode(fontNamed: "AvenirNext-Heavy")
    private let trailNode = SKNode()

    init(
        assignments: [SeatAssignment],
        bench: [PlayerID] = [],
        players: [PlayerInfo],
        inputs: InputStore,
        localInputs: LocalBotInputs? = nil,
        seed: UInt64 = UInt64.random(in: 1...UInt64.max),
        rules: PongRules = PongRules(),
        onEvents: @escaping ([PongEvent]) -> Void
    ) {
        simulation = PongSimulation(assignments: assignments, bench: bench, seed: seed, rules: rules)
        inputStore = inputs
        self.localInputs = localInputs
        playerInfo = Dictionary(uniqueKeysWithValues: players.map { ($0.id, $0) })
        self.onEvents = onEvents
        super.init(size: CGSize(width: 1_920, height: 1_080))
        scaleMode = .aspectFit
        backgroundColor = SKColor(red: 0.02, green: 0.025, blue: 0.08, alpha: 1)
        buildScene(assignments: assignments)
        syncNodes()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func update(_ currentTime: TimeInterval) {
        inputStore.forEachFrame { playerID, frame in
            guard localInputs?.owns(playerID) != true else { return }
#if DEBUG
            if simulation.edge(for: playerID) != nil { inputStore.recordSampleForTesting(playerID) }
#endif
            simulation.setPaddle(
                for: playerID,
                normalizedPosition: Self.paddlePosition(from: frame)
            )
        }

        if let localInputs {
            for (playerID, decision) in localInputs.values where simulation.edge(for: playerID) != nil {
#if DEBUG
                inputStore.recordSampleForTesting(playerID)
#endif
                simulation.setPaddle(for: playerID, normalizedPosition: Double(decision.axisX))
            }
        }

        let delta = previousUpdateTime.map { currentTime - $0 } ?? (1.0 / 60.0)
        previousUpdateTime = currentTime
        let events = simulation.step(deltaTime: delta)
        syncNodes()
        if !events.isEmpty {
            animate(events)
            onEvents(events)
        }
    }

    func forfeit(_ playerID: PlayerID, onAccepted: () -> Void) {
        let events = simulation.forfeit(playerID)
        guard !events.isEmpty else { return }
        onAccepted()
        syncNodes()
        animate(events)
        onEvents(events)
    }

    func edge(for playerID: PlayerID) -> PaddleEdge? {
        simulation.edge(for: playerID)
    }

    func botTarget(for playerID: PlayerID) -> Double? {
        simulation.botTarget(for: playerID)
    }

    func paddlePosition(for playerID: PlayerID) -> Double? {
        simulation.paddlePosition(for: playerID)
    }

    /// One-based place in the on-deck queue, or nil when seated or out.
    func benchPosition(for playerID: PlayerID) -> Int? {
        simulation.bench.firstIndex(of: playerID).map { $0 + 1 }
    }

    static func paddlePosition(from frame: InputFrame) -> Double {
        return Double(frame.axisX)
    }

    func setBallForTesting(position: PongPoint, velocity: PongPoint) {
        simulation.setBallForTesting(position: position, velocity: velocity)
        syncNodes()
    }

    var paddleMarkCountForTesting: Int {
        paddleNodes.values.reduce(0) { total, paddle in
            total + paddle.children.count { $0.name?.hasPrefix("paddle-mark-") == true }
        }
    }

    var hasActiveTrailForTesting: Bool {
        trailNode.action(forKey: "ball-mark-trail") != nil || !trailNode.children.isEmpty
    }

    func animateForTesting(_ events: [PongEvent]) { animate(events) }

    var onDeckTextForTesting: String? { onDeckLabel.text }

    func nameLabelTextForTesting(_ edge: PaddleEdge) -> String? { nameLabels[edge]?.text }

    func forceMissForTesting(_ edge: PaddleEdge) {
        guard let player = simulation.players[edge] else { return }
        simulation.setPaddle(for: player.playerID, normalizedPosition: -1)
        let position: PongPoint
        let velocity: PongPoint
        switch edge {
        case .bottom: (position, velocity) = (PongPoint(x: 300, y: -480), PongPoint(x: 0, y: -100))
        case .top: (position, velocity) = (PongPoint(x: 300, y: 480), PongPoint(x: 0, y: 100))
        case .left: (position, velocity) = (PongPoint(x: -480, y: 300), PongPoint(x: -100, y: 0))
        case .right: (position, velocity) = (PongPoint(x: 480, y: 300), PongPoint(x: 100, y: 0))
        }
        simulation.setBallForTesting(position: position, velocity: velocity)
        let events = simulation.step(deltaTime: 0.05)
        syncNodes()
        if !events.isEmpty {
            animate(events)
            onEvents(events)
        }
    }

    private func buildScene(assignments: [SeatAssignment]) {
        let grid = SKNode()
        for offset in stride(from: -400, through: 400, by: 100) {
            let vertical = SKShapeNode(rectOf: CGSize(width: 1, height: 1_000))
            vertical.position = CGPoint(x: arenaCenter.x + CGFloat(offset), y: arenaCenter.y)
            vertical.strokeColor = .clear
            vertical.fillColor = SKColor(red: 0.10, green: 0.22, blue: 0.40, alpha: 0.20)
            grid.addChild(vertical)
            let horizontal = SKShapeNode(rectOf: CGSize(width: 1_000, height: 1))
            horizontal.position = CGPoint(x: arenaCenter.x, y: arenaCenter.y + CGFloat(offset))
            horizontal.strokeColor = .clear
            horizontal.fillColor = SKColor(red: 0.10, green: 0.22, blue: 0.40, alpha: 0.20)
            grid.addChild(horizontal)
        }
        addChild(grid)

        let border = SKShapeNode(rectOf: arenaSize, cornerRadius: 16)
        border.position = arenaCenter
        border.strokeColor = SKColor(red: 0.18, green: 0.90, blue: 1, alpha: 0.55)
        border.lineWidth = 5
        border.glowWidth = 12
        border.fillColor = .clear
        addChild(border)

        for assignment in assignments {
            let horizontal = assignment.edge == .bottom || assignment.edge == .top
            let size = horizontal
                ? CGSize(width: simulation.rules.paddleLength, height: PongSimulation.paddleThickness)
                : CGSize(width: PongSimulation.paddleThickness, height: simulation.rules.paddleLength)
            let paddle = SKShapeNode(rectOf: size, cornerRadius: 12)
            paddle.strokeColor = .white.withAlphaComponent(0.8)
            paddle.lineWidth = 2
            paddle.glowWidth = 18
            addChild(paddle)
            paddleNodes[assignment.edge] = paddle

            let label = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
            label.fontSize = 25
            label.horizontalAlignmentMode = .center
            label.verticalAlignmentMode = .center
            label.position = labelPosition(for: assignment.edge)
            if !horizontal { label.zRotation = assignment.edge == .left ? .pi / 2 : -.pi / 2 }
            addChild(label)
            nameLabels[assignment.edge] = label

            let lives = SKLabelNode(fontNamed: "AvenirNext-Heavy")
            lives.fontSize = 23
            lives.horizontalAlignmentMode = .center
            lives.verticalAlignmentMode = .center
            lives.position = lifePosition(for: assignment.edge)
            if !horizontal { lives.zRotation = assignment.edge == .left ? .pi / 2 : -.pi / 2 }
            addChild(lives)
            lifeLabels[assignment.edge] = lives

            style(assignment.edge, for: assignment.playerID)
        }

        onDeckLabel.fontSize = 26
        onDeckLabel.fontColor = SKColor(red: 0.72, green: 0.78, blue: 0.96, alpha: 0.9)
        onDeckLabel.horizontalAlignmentMode = .right
        onDeckLabel.position = CGPoint(x: 1_878, y: 1_025)
        addChild(onDeckLabel)
        updateOnDeck()

        trailNode.zPosition = 4
        addChild(trailNode)

        ballNode.fillColor = .white
        ballNode.strokeColor = SKColor(red: 0.35, green: 0.95, blue: 1, alpha: 1)
        ballNode.lineWidth = 3
        ballNode.glowWidth = 24
        addChild(ballNode)

        countdownLabel.fontSize = 86
        countdownLabel.fontColor = .white
        countdownLabel.horizontalAlignmentMode = .center
        countdownLabel.verticalAlignmentMode = .center
        countdownLabel.position = arenaCenter
        addChild(countdownLabel)

        let title = SKLabelNode(fontNamed: "AvenirNext-Heavy")
        title.text = "PARTYBOX  /  PONG"
        title.fontSize = 28
        title.fontColor = SKColor(red: 0.72, green: 0.78, blue: 0.96, alpha: 0.8)
        title.horizontalAlignmentMode = .left
        title.position = CGPoint(x: 42, y: 1_025)
        addChild(title)
    }

    /// Colors and labels one edge for the player currently holding it.
    private func style(_ edge: PaddleEdge, for playerID: PlayerID) {
        let info = playerInfo[playerID]
        let color = SKColor.partyHex(info?.colorHex ?? "#FFFFFF")
        if let paddle = paddleNodes[edge] {
            paddle.fillColor = color
            paddle.children.filter { $0.name?.hasPrefix("paddle-mark-") == true }.forEach { $0.removeFromParent() }
            if let info {
                let mark = SKLabelNode(fontNamed: "AvenirNext-Heavy")
                mark.name = "paddle-mark-\(info.mark.rawValue)"
                mark.text = info.mark.glyph
                mark.fontSize = 21
                mark.fontColor = .black.withAlphaComponent(0.82)
                mark.horizontalAlignmentMode = .center
                mark.verticalAlignmentMode = .center
                mark.position = CGPoint(x: 0, y: -1)
                mark.zPosition = 2
                paddle.addChild(mark)
            }
        }
        nameLabels[edge]?.fontColor = color
        nameLabels[edge]?.text = "P\(info?.number ?? Int(playerID.rawValue) + 1)  \(info?.displayName ?? "Player")"
        lifeLabels[edge]?.fontColor = color
        lifeLabels[edge]?.removeAllActions()
        lifeLabels[edge]?.alpha = 1
    }

    private func updateOnDeck() {
        let queue = simulation.bench.compactMap { playerInfo[$0].map { "P\($0.number)" } }
        onDeckLabel.text = queue.isEmpty ? nil : "ON DECK  " + queue.joined(separator: "  ")
    }

    private func syncNodes() {
        ballNode.position = CGPoint(
            x: arenaCenter.x + simulation.ballPosition.x,
            y: arenaCenter.y + simulation.ballPosition.y
        )
        ballNode.isHidden = simulation.ballVelocity == .zero
        countdownLabel.text = simulation.countdown.map(String.init)

        for edge in PaddleEdge.allCases {
            guard let player = simulation.players[edge] else { continue }
            let travel = PongSimulation.arenaHalfExtent - (simulation.rules.paddleLength / 2)
            let offset = player.paddlePosition * travel
            paddleNodes[edge]?.position = paddlePosition(for: edge, tangent: offset)
            paddleNodes[edge]?.isHidden = !player.isActive
            lifeLabels[edge]?.text = String(repeating: "◆", count: player.lives)
            lifeLabels[edge]?.alpha = player.isActive ? 1 : 0.28
        }
    }

    private func animate(_ events: [PongEvent]) {
        for event in events {
            switch event {
            case let .paddleHit(playerID):
                guard let edge = simulation.edge(for: playerID) else { continue }
                paddleNodes[edge]?.run(.sequence([
                    .scale(to: 1.18, duration: 0.045),
                    .scale(to: 1, duration: 0.10),
                ]))
                ballNode.run(.sequence([
                    .fadeAlpha(to: 0.35, duration: 0.025),
                    .fadeAlpha(to: 1, duration: 0.07),
                ]))
                startTrail(for: playerID)
            case let .lostLife(playerID, _):
                clearTrail()
                guard let edge = simulation.edge(for: playerID) else { continue }
                lifeLabels[edge]?.run(.sequence([
                    .scale(to: 1.45, duration: 0.08),
                    .scale(to: 1, duration: 0.18),
                ]))
            case let .eliminated(playerID), let .forfeited(playerID):
                clearTrail()
                updateOnDeck()
                guard let edge = simulation.edge(for: playerID) else { continue }
                lifeLabels[edge]?.run(.fadeAlpha(to: 0.2, duration: 0.25))
            case let .rotatedIn(playerID, edge):
                style(edge, for: playerID)
                updateOnDeck()
                for node in [paddleNodes[edge], nameLabels[edge]].compactMap({ $0 }) {
                    node.run(.sequence([
                        .scale(to: 1.25, duration: 0.12),
                        .scale(to: 1, duration: 0.2),
                    ]))
                }
            case .gameOver:
                clearTrail()
            }
        }
    }

    private func startTrail(for playerID: PlayerID) {
        clearTrail()
        guard let info = playerInfo[playerID] else { return }
        let emit = SKAction.run { [weak self] in self?.addTrailAfterimage(for: info) }
        let wait = SKAction.wait(forDuration: 0.4 / 12.0)
        trailNode.run(.repeat(.sequence([emit, wait]), count: 12), withKey: "ball-mark-trail")
    }

    private func addTrailAfterimage(for player: PlayerInfo) {
        let container = SKNode()
        container.position = ballNode.position
        container.zPosition = 4

        let edge = SKLabelNode(fontNamed: "AvenirNext-Heavy")
        edge.text = player.mark.glyph
        edge.fontSize = 24
        edge.fontColor = .black.withAlphaComponent(0.92)
        edge.horizontalAlignmentMode = .center
        edge.verticalAlignmentMode = .center
        container.addChild(edge)

        let mark = SKLabelNode(fontNamed: "AvenirNext-Heavy")
        mark.text = player.mark.glyph
        mark.fontSize = 19
        mark.fontColor = .partyHex(player.colorHex)
        mark.horizontalAlignmentMode = .center
        mark.verticalAlignmentMode = .center
        mark.zPosition = 1
        container.addChild(mark)
        trailNode.addChild(container)
        container.run(.sequence([
            .group([
                .fadeOut(withDuration: 0.4),
                .scale(to: 0.45, duration: 0.4),
            ]),
            .removeFromParent(),
        ]))
    }

    private func clearTrail() {
        trailNode.removeAction(forKey: "ball-mark-trail")
        trailNode.removeAllChildren()
    }

    private func paddlePosition(for edge: PaddleEdge, tangent: Double) -> CGPoint {
        switch edge {
        case .bottom: CGPoint(x: arenaCenter.x + tangent, y: arenaCenter.y - 500)
        case .top: CGPoint(x: arenaCenter.x + tangent, y: arenaCenter.y + 500)
        case .left: CGPoint(x: arenaCenter.x - 500, y: arenaCenter.y + tangent)
        case .right: CGPoint(x: arenaCenter.x + 500, y: arenaCenter.y + tangent)
        }
    }

    private func labelPosition(for edge: PaddleEdge) -> CGPoint {
        switch edge {
        case .bottom: CGPoint(x: arenaCenter.x, y: 18)
        case .top: CGPoint(x: arenaCenter.x, y: 1_062)
        case .left: CGPoint(x: 430, y: arenaCenter.y)
        case .right: CGPoint(x: 1_490, y: arenaCenter.y)
        }
    }

    private func lifePosition(for edge: PaddleEdge) -> CGPoint {
        switch edge {
        case .bottom: CGPoint(x: arenaCenter.x + 410, y: 18)
        case .top: CGPoint(x: arenaCenter.x - 410, y: 1_062)
        case .left: CGPoint(x: 430, y: arenaCenter.y - 410)
        case .right: CGPoint(x: 1_490, y: arenaCenter.y + 410)
        }
    }
}

extension SKColor {
    static func partyHex(_ value: String) -> SKColor {
        guard let rgb = ArcadePalette.rgb(value) else { return .white }
        return SKColor(
            red: CGFloat(rgb.red),
            green: CGFloat(rgb.green),
            blue: CGFloat(rgb.blue),
            alpha: 1
        )
    }
}
