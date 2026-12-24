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
    private var edgeContact: (finger: Int, origin: CGPoint)?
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
            case .ended, .cancelled: directions[finger] = nil
            }
            return nil
        case .tap(let button):
            return phase == .began ? press(button) : nil
        case .stick(let axis, let button):
            if motion { return phase == .began ? press(button) : nil }
            if phase == .began, steeringFinger != nil {
                dashedDuringStroke = button != nil
                return press(button)
            }
            return steer(axis, finger: finger, phase: phase, point: point, bounds: bounds,
                         area: safeArea ?? bounds, current: current)
        case .place(let axis):
            guard !motion else { return nil }
            return steer(axis, finger: finger, phase: phase, point: point, bounds: bounds, area: pad, current: current)
        }
    }

    private mutating func press(_ button: ActionButtonComponent?) -> Output? {
        guard case .game(let id) = button?.route else { return nil }
        if case .stick = mode { edges = [.firmPress] } else { edges = [.press] }
        return .press(id)
    }

    private mutating func steer(
        _ axis: AxisSurfaceComponent, finger: Int, phase: GameplayTouchSurface.Phase,
        point: CGPoint, bounds: CGRect, area: CGRect, current: (x: Float, y: Float)
    ) -> Output? {
        // A resting grip at the bezel must not turn the next steering touch into DASH.
        if phase == .began, steeringFinger == nil {
            if edgeContact == nil, !bounds.insetBy(dx: 10, dy: 10).contains(point) {
                edgeContact = (finger, point)
                return nil
            }
            edgeContact = nil
        } else if let contact = edgeContact, contact.finger == finger {
            if phase == .moved, hypot(point.x - contact.origin.x, point.y - contact.origin.y) < 4 {
                return nil
            }
            edgeContact = nil
            guard phase != .cancelled else { return nil }
            // Replay the original landing so an edge drag retains its entire travel.
            let landing = updateAxis(axis, finger: finger, phase: .began, point: contact.origin,
                                     area: area, current: current)
            let result = updateAxis(axis, finger: finger, phase: phase, point: point, area: area, current: current)
            return result ?? landing
        }
        return updateAxis(axis, finger: finger, phase: phase, point: point, area: area, current: current)
    }

    private mutating func updateAxis(
        _ axis: AxisSurfaceComponent, finger: Int, phase: GameplayTouchSurface.Phase,
        point: CGPoint, area: CGRect, current: (x: Float, y: Float)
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
            let aim = stick.update(to: point, screen: area)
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
