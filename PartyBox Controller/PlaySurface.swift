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
        bounds: CGRect, pad: CGRect, current: (x: Float, y: Float)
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
            if motion || (phase == .began && steeringFinger != nil) {
                return phase == .began ? press(button) : nil
            }
            return steer(axis, finger: finger, phase: phase, point: point, area: bounds, current: current)
        case .place(let axis):
            guard !motion else { return nil }
            return steer(axis, finger: finger, phase: phase, point: point, area: pad, current: current)
        }
    }

    private mutating func press(_ button: ActionButtonComponent?) -> Output? {
        guard case .game(let id) = button?.route else { return nil }
        if case .stick = mode { edges = [.firmPress] } else { edges = [.press] }
        return .press(id)
    }

    private mutating func steer(
        _ axis: AxisSurfaceComponent, finger: Int, phase: GameplayTouchSurface.Phase,
        point: CGPoint, area: CGRect, current: (x: Float, y: Float)
    ) -> Output? {
        if phase == .began, steeringFinger == nil {
            steeringFinger = finger
            detector = ControlEdges()
            edges = [.press]
            if trackpad, case .place = mode { _ = detector.place(x: current.x, y: current.y) }
        }
        guard steeringFinger == finger else { return nil }
        let behavior = AxisTouchBehavior(swipe: axis.swipe, swipeControlsEnabled: trackpad)
        if phase == .ended || phase == .cancelled {
            steeringFinger = nil
            lastLocation = nil
            stick.end()
            let tapped = heading.end()
            if behavior == .thumbStick || (behavior == .heading && (tapped || phase == .cancelled)) {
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
