import CoreGraphics
import PartyBoxCore

/// Accept only layouts whose entire set of interactive components can be represented.
enum PlayMode: Equatable {
    case stick(AxisSurfaceComponent, ActionButtonComponent?)
    case place(AxisSurfaceComponent)
    case tap(ActionButtonComponent)
    case swipe(DirectionPadComponent)
    case arrows(DirectionPadComponent)

    /// Commit chevron taps in landing order so the last turn wins. For
    /// sticks, resolve the later DASH tap before releasing its steering thumb.
    func releasesBefore(_ first: Int, _ second: Int) -> Bool {
        if case .swipe = self { return first < second }
        return first > second
    }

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
        case steerAndPress(Float, Float, String)
        case turn(String, String)
    }

    let mode: PlayMode
    let trackpad: Bool
    let motion: Bool
    private(set) var stick = ThumbStickTracker()
    private(set) var edges: [ControlEdge] = []
    private var detector = ControlEdges()
    // Allow a tap to roll slightly before treating it as a flick or takeover.
    private static let dragThreshold: CGFloat = 12
    private static let tapDuration = 0.25
    private var steeringFinger: Int?
    private var dashedDuringStroke = false
    private struct EdgeContact {
        let origin: CGPoint
        let landed: Double
        let beganBesideThumb: Bool
        var canTap: Bool
        var canStop: Bool
        var travel: CGFloat = 0
    }

    private struct InteriorContact {
        let finger: Int
        let origin: CGPoint
        let landed: Double
        var pressed: Bool
        var precededPush = false

        func hasPendingDash(at timestamp: Double) -> Bool {
            !pressed && timestamp - landed <= PlaySurfaceInterpreter.tapDuration
        }
    }

    private var edgeContacts: [Int: EdgeContact] = [:]
    private var interior: InteriorContact?
    private var directions: [Int: (tracker: SwipeGestureInterpreter.DirectionTracker, landed: Double)] = [:]
    private var heading = SwipeGestureInterpreter.HeadingTracker()
    private var lastLocation: CGPoint?

    init(mode: PlayMode, trackpad: Bool, motion: Bool) {
        self.mode = mode
        self.trackpad = trackpad
        self.motion = motion
    }

    mutating func handle(
        _ finger: Int, _ phase: GameplayTouchSurface.Phase, at point: CGPoint,
        bounds: CGRect, safeArea: CGRect? = nil, pad: CGRect, current: (x: Float, y: Float),
        timestamp: Double = 0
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
                directions[finger] = (tracker, timestamp)
            case .moved, .ended:
                guard var contact = directions[finger], let start = contact.tracker.anchor else { return nil }
                // A chevron is a tap target only until the finger starts a flick.
                let target = contact.tracker.lastDirection == nil ? TurnTarget.hit(start, in: bounds) : nil
                if phase == .ended, target == nil {
                    directions[finger] = nil
                    return nil
                }
                var threshold = SwipeGestureInterpreter.turnThreshold
                if let target {
                    let exited = TurnTarget.hit(point, in: bounds) != target
                    // Only a quick flick gets the shorter threshold across a target edge.
                    let quick = timestamp - contact.landed <= Self.tapDuration
                    threshold = exited && quick ? 9 : Self.dragThreshold
                }
                let turn = contact.tracker.update(to: point, threshold: threshold)
                directions[finger] = phase == .ended ? nil : contact
                if let turn {
                    edges = [.direction]
                    return .turn(pad.id, turn)
                }
                // Below the flick threshold, keep the original tap target even
                // when a roll carries the finger just beyond its boundary.
                if phase == .ended, let target {
                    edges = [.direction]
                    return .turn(pad.id, target.rawValue)
                }
            case .cancelled:
                directions[finger] = nil
            }
            return nil
        case .tap(let button):
            return phase == .began ? press(button) : nil
        case .stick(let axis, let button):
            if motion { return phase == .began ? press(button) : nil }
            return steer(axis, button: button, finger: finger, phase: phase, point: point, bounds: bounds,
                         area: safeArea ?? bounds, current: current, timestamp: timestamp)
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
        point: CGPoint, bounds: CGRect, area: CGRect, current: (x: Float, y: Float), timestamp: Double
    ) -> Output? {
        // While a short outward push is steering, keep other landings eligible
        // for a deliberate drag. A normal stroke owns the stick until release.
        if phase == .began {
            if let owner = steeringFinger, edgeContacts[owner] == nil {
                return dash(button)
            }
            let atBezel = !bounds.insetBy(dx: 10, dy: 10).contains(point)
            if let thumb = interior, !atBezel {
                if thumb.precededPush, steeringFinger != nil {
                    interior?.pressed = true
                    return dash(button)
                }
                let replacingTilt = steeringFinger != nil
                startStroke(axis, finger: thumb.finger, origin: thumb.origin, area: area, bounds: bounds, current: current)
                return dash(button, after: replacingTilt ? .axes(0, 0) : nil)
            }
            if atBezel {
                // A landing beside a waiting thumb may become a tap, grip or drag.
                let besideThumb = steeringFinger == nil && interior != nil
                edgeContacts[finger] = EdgeContact(origin: point, landed: timestamp, beganBesideThumb: besideThumb,
                                                  canTap: besideThumb && button != nil,
                                                  canStop: trackpad && !besideThumb && steeringFinger == nil)
                return steeringFinger == nil ? nil : dash(button)
            }
            if !edgeContacts.isEmpty, button == nil, steeringFinger == nil {
                edgeContacts.removeAll()
            }
            if !edgeContacts.isEmpty {
                interior = InteriorContact(finger: finger, origin: point, landed: timestamp, pressed: steeringFinger != nil)
                if button == nil { return .axes(0, 0) }
                if steeringFinger != nil { return dash(button) }
                return trackpad ? nil : .axes(0, 0)
            }
        } else if let thumb = interior, thumb.finger == finger {
            let threshold: CGFloat = steeringFinger == nil ? 6 : Self.dragThreshold
            let distance = hypot(point.x - thumb.origin.x, point.y - thumb.origin.y)
            let moved = button == nil ? distance >= 1 : distance >= threshold
            if phase == .moved, !moved { return nil }
            interior = nil
            if phase == .cancelled || (phase == .ended && !thumb.pressed) {
                for id in edgeContacts.keys {
                    edgeContacts[id]?.canTap = false
                }
            }
            if button == nil, phase != .moved, let owner = steeringFinger, let location = stick.thumb {
                return updateAxis(axis, finger: owner, phase: .moved, point: location,
                                  area: area, current: current, physicalBounds: bounds)
            }
            if phase == .ended, !moved, !thumb.pressed {
                if !trackpad && !thumb.hasPendingDash(at: timestamp) { return nil }
                // A resting bezel contact alone doesn't turn a Swipe stop into DASH.
                return trackpad ? .axes(0, 0) : dash(button)
            }
            guard phase == .moved else { return nil }
            startStroke(axis, finger: finger, origin: thumb.origin, area: area, bounds: bounds, current: current)
        } else if let contact = edgeContacts[finger] {
            let origin = contact.origin
            let distance = hypot(point.x - origin.x, point.y - origin.y)
            let travel = max(contact.travel, distance)
            if phase != .moved {
                edgeContacts[finger] = nil
                let tapped = phase == .ended && timestamp - contact.landed <= Self.tapDuration
                if tapped, contact.canTap, steeringFinger != finger, travel < Self.dragThreshold {
                    interior?.pressed = true
                    return dash(button)
                }
                if button == nil, steeringFinger == finger, let thumb = interior {
                    startStroke(axis, finger: thumb.finger, origin: thumb.origin,
                                area: area, bounds: bounds, current: current)
                    return nil
                }
                if tapped, contact.canStop, interior == nil, steeringFinger == nil,
                   travel < SwipeGestureInterpreter.headingThreshold {
                    return .axes(0, 0)
                }
            } else if steeringFinger == finger {
                if button == nil, interior != nil {
                    _ = stick.update(to: point, screen: area, physicalBounds: bounds)
                    return nil
                }
                if distance >= Self.dragThreshold {
                    let pendingDash = interior?.hasPendingDash(at: timestamp) == true
                    edgeContacts = edgeContacts.filter { $0.key != finger && $0.value.canTap }
                    interior = nil
                    if pendingDash {
                        let aim = updateAxis(axis, finger: finger, phase: phase, point: point,
                                             area: area, current: current, physicalBounds: bounds)
                        return dash(button, after: aim)
                    }
                }
            } else {
                edgeContacts[finger]?.travel = travel
                if let owner = steeringFinger, edgeContacts[owner] == nil { return nil }
                if button == nil, interior != nil { return nil }
                let competing = steeringFinger != nil || interior != nil
                let threshold = competing ? Self.dragThreshold : ThumbStickTracker.minimumTravel
                let short = !trackpad && distance < threshold
                if short {
                    // A competing thumb raises the minimum outward travel, but
                    // it must remain reachable within the ten-point bezel.
                    let minimum = competing ? 6 : ThumbStickTracker.minimumPhysicalTravel
                    guard steeringFinger == nil,
                          Self.reachesEdge(from: origin, to: point, in: bounds, minimum: minimum)
                    else { return nil }
                    edgeContacts[finger]?.canTap = false
                    interior?.precededPush = true
                } else if trackpad {
                    // Only a newer grip gets extra settling room.
                    let takeover = contact.beganBesideThumb
                        ? SwipeGestureInterpreter.turnThreshold : SwipeGestureInterpreter.headingThreshold
                    guard distance >= takeover else { return nil }
                }
                let pendingDash = !short && interior?.hasPendingDash(at: timestamp) == true && button != nil
                startStroke(axis, finger: finger, origin: origin, area: area, bounds: bounds,
                            current: current, provisional: short)
                let aim = updateAxis(axis, finger: finger, phase: .moved, point: point,
                                     area: area, current: current, physicalBounds: bounds)
                return pendingDash ? dash(button, after: aim) : aim
            }
        }
        return updateAxis(axis, finger: finger, phase: phase, point: point,
                          area: area, current: current, physicalBounds: bounds)
    }

    private static func reachesEdge(
        from start: CGPoint, to end: CGPoint, in bounds: CGRect, minimum: CGFloat
    ) -> Bool {
        let margin = ThumbStickTracker.physicalMargin
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance >= minimum else { return false }
        // A slide along the edge can reach the glass with almost no outward travel.
        let outward = minimum == ThumbStickTracker.minimumPhysicalTravel ? distance / 2 : minimum
        return (end.x <= bounds.minX + margin && -dx >= outward)
            || (end.x >= bounds.maxX - margin && dx >= outward)
            || (end.y <= bounds.minY + margin && -dy >= outward)
            || (end.y >= bounds.maxY - margin && dy >= outward)
    }

    private mutating func startStroke(
        _ axis: AxisSurfaceComponent, finger: Int, origin: CGPoint, area: CGRect, bounds: CGRect,
        current: (x: Float, y: Float), provisional: Bool = false
    ) {
        if !provisional {
            // Preserve unresolved bezel taps when their thumb starts dragging.
            edgeContacts = edgeContacts.filter { $0.key != finger && $0.value.canTap }
            interior = nil
        }
        steeringFinger = nil
        stick.end()
        _ = updateAxis(axis, finger: finger, phase: .began, point: origin,
                       area: area, current: current, physicalBounds: bounds)
    }

    private mutating func dash(_ button: ActionButtonComponent?, after aim: Output? = nil) -> Output? {
        guard case .press(let id) = press(button) else { return aim }
        dashedDuringStroke = true
        for id in edgeContacts.keys { edgeContacts[id]?.canStop = false }
        if case .axes(let x, let y) = aim { return .steerAndPress(x, y, id) }
        return .press(id)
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
            // Other contacts can finish a quick tap or resume steering.
            if phase == .cancelled {
                for id in edgeContacts.keys { edgeContacts[id]?.canTap = false }
            }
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
