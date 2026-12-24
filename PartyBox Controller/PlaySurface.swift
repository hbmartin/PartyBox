import CoreGraphics
import PartyBoxCore

/// Accept only layouts whose entire set of interactive components can be represented.
enum PlayMode: Equatable {
    case stick(AxisSurfaceComponent, ActionButtonComponent?)
    case place(AxisSurfaceComponent)
    case tap(ActionButtonComponent)
    case swipe(DirectionPadComponent)
    case arrows(DirectionPadComponent)

    init?(_ screen: ControllerScreen, arrows: Bool) {
        var axis: AxisSurfaceComponent?
        var press: ActionButtonComponent?
        var pad: DirectionPadComponent?
        for component in screen.components {
            switch component {
            case .text, .status: continue
            case .axisSurface(let value) where axis == nil: axis = value
            case .actionButton(let value) where press == nil:
                guard case .game = value.route else { return nil }
                press = value
            case .directionPad(let value) where pad == nil: pad = value
            default: return nil
            }
        }
        switch (axis, press, pad) {
        case (let axis?, _, nil) where axis.swipe == .heading: self = .stick(axis, press)
        case (let axis?, nil, nil): self = .place(axis)
        case (nil, let button?, nil): self = .tap(button)
        case (nil, nil, let pad?): self = arrows ? .arrows(pad) : .swipe(pad)
        default: return nil
        }
    }
}

/// Shared by the visible buttons and the full-screen swipe recognizer.
enum TurnTarget: String, CaseIterable {
    case up, down, left, right

    static let size: CGFloat = 44

    func center(in bounds: CGRect) -> CGPoint {
        switch self {
        case .up: CGPoint(x: bounds.midX, y: bounds.midY - 80)
        case .down: CGPoint(x: bounds.midX, y: bounds.midY + 80)
        case .left: CGPoint(x: bounds.midX - 90, y: bounds.midY)
        case .right: CGPoint(x: bounds.midX + 90, y: bounds.midY)
        }
    }

    static func hit(_ point: CGPoint, in bounds: CGRect) -> Self? {
        allCases.first { target in
            let center = target.center(in: bounds)
            return abs(point.x - center.x) <= size / 2 && abs(point.y - center.y) <= size / 2
        }
    }
}

struct PlaySurfaceInterpreter {
    enum Output: Equatable {
        case axes(Float, Float)
        case press(String)
        case turn(String, String)
    }

    let mode: PlayMode
    let trackpad: Bool
    let motion: Bool
    private(set) var stick = ThumbStickTracker()
    private(set) var edges: [ControlEdge] = []
    private var detector = ControlEdges()
    private var steeringFinger: Int?
    private var dashedDuringStroke = false
    private var edgeContacts: [Int: CGPoint] = [:]
    private var possibleDash: (finger: Int, origin: CGPoint)?
    private var directions: [Int: SwipeGestureInterpreter.DirectionTracker] = [:]
    private var heading = SwipeGestureInterpreter.HeadingTracker()
    private var lastLocation: CGPoint?

    init(mode: PlayMode, trackpad: Bool, motion: Bool) {
        self.mode = mode
        self.trackpad = trackpad
        self.motion = motion
    }

    mutating func handle(
        _ finger: Int, _ phase: GameplayTouchSurface.Phase, at point: CGPoint,
        bounds: CGRect, safeArea: CGRect? = nil, pad: CGRect, current: (x: Float, y: Float)
    ) -> Output? {
        edges = []
        switch mode {
        case .arrows: return nil
        case .swipe(let pad):
            switch phase {
            case .began:
                edges = [.press]
                var tracker = SwipeGestureInterpreter.DirectionTracker()
                _ = tracker.update(to: point)
                directions[finger] = tracker
            case .moved:
                if let direction = directions[finger]?.update(to: point) {
                    edges = [.direction]
                    return .turn(pad.id, direction)
                }
            case .ended, .cancelled:
                guard let tracker = directions.removeValue(forKey: finger),
                      phase == .ended, tracker.lastDirection == nil, let start = tracker.anchor,
                      let target = TurnTarget.hit(start, in: bounds),
                      TurnTarget.hit(point, in: bounds) == target,
                      hypot(point.x - start.x, point.y - start.y) < SwipeGestureInterpreter.turnThreshold
                else { return nil }
                edges = [.direction]
                return .turn(pad.id, target.rawValue)
            }
            return nil
        case .tap(let button):
            return phase == .began ? press(button) : nil
        case .stick(let axis, let button):
            if motion { return phase == .began ? press(button) : nil }
            return steer(axis, button: button, finger: finger, phase: phase, point: point, bounds: bounds,
                         area: safeArea ?? bounds, current: current)
        case .place(let axis):
            guard !motion else { return nil }
            return updateAxis(axis, finger: finger, phase: phase, point: point, area: pad, current: current)
        }
    }

    private mutating func press(_ button: ActionButtonComponent?) -> Output? {
        guard case .game(let id) = button?.route else { return nil }
        if case .stick = mode { edges = [.firmPress] } else { edges = [.press] }
        return .press(id)
    }

    private mutating func steer(
        _ axis: AxisSurfaceComponent, button: ActionButtonComponent?,
        finger: Int, phase: GameplayTouchSurface.Phase,
        point: CGPoint, bounds: CGRect, area: CGRect, current: (x: Float, y: Float)
    ) -> Output? {
        // An idle bezel contact could be a steering thumb or a grip. Keep each
        // landing independent until a deliberate drag identifies the owner.
        var landing: CGPoint?
        if phase == .began {
            let atBezel = !bounds.insetBy(dx: 10, dy: 10).contains(point)
            // Only an interior drag may displace a short outward push.
            if let owner = steeringFinger, edgeContacts[owner] == nil || atBezel {
                dashedDuringStroke = button != nil
                return press(button)
            }
            if atBezel {
                if edgeContacts.isEmpty { dashedDuringStroke = false }
                edgeContacts[finger] = point
                return nil
            }
            // A short outward drag can reach full speed without proving this
            // is the player's thumb. Let an interior touch take precedence.
            if button == nil || possibleDash != nil {
                steeringFinger = nil
                stick.end()
            }
            // A further tap disambiguates a stationary interior thumb from the grip.
            if let thumb = possibleDash {
                possibleDash = nil
                edgeContacts.removeAll()
                _ = updateAxis(axis, finger: thumb.finger, phase: .began, point: thumb.origin,
                               area: area, current: current, physicalBounds: bounds)
                dashedDuringStroke = true
                return press(button)
            }
            if !edgeContacts.isEmpty, button != nil {
                possibleDash = (finger, point)
                return trackpad || steeringFinger != nil ? nil : .axes(0, 0)
            }
            edgeContacts.removeAll()
        } else if let tap = possibleDash, tap.finger == finger {
            let moved = hypot(point.x - tap.origin.x, point.y - tap.origin.y) >= 6
            if phase == .moved, !moved { return nil }
            possibleDash = nil
            if phase == .ended, !moved {
                dashedDuringStroke = true
                return press(button)
            }
            guard phase == .moved else { return nil }
            if let owner = steeringFinger {
                guard edgeContacts[owner] != nil else { return nil }
                steeringFinger = nil
                stick.end()
            }
            landing = tap.origin
            edgeContacts.removeAll()
        } else if let origin = edgeContacts[finger] {
            guard phase == .moved else {
                edgeContacts[finger] = nil
                if trackpad, phase == .ended, edgeContacts.isEmpty, possibleDash == nil,
                   !dashedDuringStroke, hypot(point.x - origin.x, point.y - origin.y) < SwipeGestureInterpreter.headingThreshold {
                    return .axes(0, 0)
                }
                guard steeringFinger == finger else { return nil }
                return updateAxis(axis, finger: finger, phase: phase, point: point,
                                  area: area, current: current, physicalBounds: bounds)
            }
            let distance = hypot(point.x - origin.x, point.y - origin.y)
            let margin = ThumbStickTracker.physicalMargin
            func atEdge(_ p: CGPoint) -> Bool {
                min(p.x - bounds.minX, bounds.maxX - p.x, p.y - bounds.minY, bounds.maxY - p.y) <= margin
            }
            let reachedEdge = !trackpad && atEdge(point) && !atEdge(origin)
            if distance >= ThumbStickTracker.minimumTravel {
                edgeContacts.removeAll()
            } else if steeringFinger == nil {
                guard reachedEdge else { return nil }
                // Discard other pending grips just as we do for a longer drag.
                edgeContacts = [finger: origin]
            }
            if steeringFinger == nil { landing = origin }
        }

        if let landing {
            _ = updateAxis(axis, finger: finger, phase: .began, point: landing,
                           area: area, current: current, physicalBounds: bounds)
        }
        return updateAxis(axis, finger: finger, phase: phase, point: point,
                          area: area, current: current, physicalBounds: bounds)
    }

    private mutating func updateAxis(
        _ axis: AxisSurfaceComponent, finger: Int, phase: GameplayTouchSurface.Phase,
        point: CGPoint, area: CGRect, current: (x: Float, y: Float), physicalBounds: CGRect? = nil
    ) -> Output? {
        let behavior = AxisTouchBehavior(swipe: axis.swipe, swipeControlsEnabled: trackpad)
        if phase == .began, steeringFinger == nil {
            steeringFinger = finger
            dashedDuringStroke = false
            detector = ControlEdges()
            edges = [.press]
            if behavior == .relative { _ = detector.place(x: current.x, y: current.y) }
        }
        guard steeringFinger == finger else { return nil }
        if phase == .ended || phase == .cancelled {
            steeringFinger = nil
            lastLocation = nil
            stick.end()
            let tapped = heading.end()
            if behavior == .thumbStick || (behavior == .heading && (phase == .cancelled || (tapped && !dashedDuringStroke))) {
                return .axes(0, 0)
            }
            return nil
        }
        let twoD = axis.binding == .twoDimensional
        switch behavior {
        case .thumbStick:
            let aim = stick.update(to: point, screen: area, physicalBounds: physicalBounds)
            edges += detector.steer(x: aim.x, y: aim.y, trackpad: false)
            return .axes(aim.x, twoD ? aim.y : 0)
        case .heading:
            guard let aim = heading.update(to: point) else { return nil }
            edges += detector.steer(x: aim.x, y: aim.y, trackpad: true)
            return twoD ? .axes(aim.x, aim.y) : .axes(aim.x >= 0 ? 1 : -1, 0)
        case .absolute:
            let x = AxisSurfaceGeometry.normalizedCoordinate(location: point.x - area.minX, extent: area.width)
            let y = AxisSurfaceGeometry.normalizedCoordinate(location: point.y - area.minY, extent: area.height)
            edges += detector.place(x: x, y: twoD ? -y : 0)
            return .axes(x, twoD ? -y : 0)
        case .relative:
            defer { lastLocation = point }
            guard let previous = lastLocation else { return nil }
            let x = SwipeGestureInterpreter.relativeAxis(current: current.x, delta: point.x - previous.x, extent: area.width)
            let y = SwipeGestureInterpreter.relativeAxis(current: current.y, delta: previous.y - point.y, extent: area.height)
            edges += detector.place(x: x, y: twoD ? y : 0)
            return .axes(x, twoD ? y : 0)
        }
    }
}
