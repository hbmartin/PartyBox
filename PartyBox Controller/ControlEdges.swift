import Foundation

enum ControlEdge: Equatable {
    case press, firmPress, center, direction, fullTilt

    var isPress: Bool { self == .press || self == .firmPress }
}

struct ControlTickLimiter {
    private static let interval = Duration.milliseconds(30)
    private var last: ContinuousClock.Instant?

    mutating func accepts(_ edge: ControlEdge, at now: ContinuousClock.Instant) -> Bool {
        if !edge.isPress, let last, now - last < Self.interval { return false }
        last = now
        return true
    }
}

struct ControlEdges {
    private enum Threshold {
        static let center: Float = 0.15
        static let armCenter: Float = 0.3
        static let full: Float = 1
        static let armRim: Float = 0.85
        static let armEnd: Float = 0.9
        static let travel: Float = 0.12
        static let sector = Float.pi / 4
        static let margin = Float.pi / 36
    }

    private var centerArmed = false
    private var rimArmed = true
    private var sectorCenter: Float?
    private var horizontal = PlaceAxis()
    private var vertical = PlaceAxis()

    mutating func steer(x: Float, y: Float, trackpad: Bool) -> [ControlEdge] {
        let strength = hypot(x, y)
        if !trackpad {
            if strength < Threshold.armRim { rimArmed = true }
            if strength < Threshold.center {
                sectorCenter = nil
                guard centerArmed else { return [] }
                centerArmed = false
                return [.center]
            }
            if strength > Threshold.armCenter { centerArmed = true }
        }

        var edges: [ControlEdge] = []
        if !trackpad, rimArmed, strength >= Threshold.full - Float.ulpOfOne {
            rimArmed = false
            edges.append(.fullTilt)
        }
        let angle = atan2(y, x)
        if let sectorCenter {
            let delta = angle - sectorCenter
            let distance = abs(atan2(sin(delta), cos(delta)))
            guard distance > Threshold.sector / 2 + Threshold.margin else { return edges }
            edges.append(.direction)
        }
        sectorCenter = (angle / Threshold.sector).rounded() * Threshold.sector
        return edges
    }

    mutating func place(x: Float, y: Float) -> [ControlEdge] {
        let a = horizontal.update(x)
        let b = vertical.update(y)
        return [ControlEdge.center, .fullTilt, .direction].filter { a.contains($0) || b.contains($0) }
    }

    private struct PlaceAxis {
        var positive: Bool?
        var endArmed = true
        var extreme: Float?
        var increasing: Bool?

        mutating func update(_ value: Float) -> [ControlEdge] {
            var edges: [ControlEdge] = []
            if value != 0 {
                if let positive, positive != (value > 0) { edges.append(.center) }
                positive = value > 0
            }
            if abs(value) < Threshold.armEnd { endArmed = true }
            if endArmed, abs(value) >= Threshold.full {
                endArmed = false
                edges.append(.fullTilt)
            }

            // Measure from the last turning point so small frame deltas accumulate.
            guard let previous = extreme else {
                extreme = value
                return edges
            }
            let rising = value > previous
            if increasing == rising {
                extreme = value
            } else if abs(value - previous) >= Threshold.travel {
                if increasing != nil { edges.append(.direction) }
                increasing = rising
                extreme = value
            }
            return edges
        }
    }
}
