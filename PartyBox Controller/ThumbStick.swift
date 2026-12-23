import CoreGraphics
import PartyBoxCore

/// How a finger on a drag surface becomes a stick value. The phone's touch style
/// picks the column; whether the game reads the stick as a place or as a
/// direction (`AxisSwipeStyle`) picks the row.
enum AxisTouchBehavior: Equatable {
    /// The finger's place on the pad is the value, and it stays after release.
    case absolute
    /// A stick centered where the thumb lands that returns to neutral on release.
    case thumbStick
    case relative
    case heading

    init(swipe: AxisSwipeStyle?, swipeControlsEnabled: Bool) {
        if swipe == .heading {
            self = swipeControlsEnabled ? .heading : .thumbStick
        } else {
            self = swipeControlsEnabled ? .relative : .absolute
        }
    }
}

/// Pure math for the floating thumb stick, kept out of the views so it can be
/// unit-tested. Locations are SwiftUI points, so y grows downward; the stick
/// value uses PartyBox's y-up convention.
struct ThumbStickTracker: Equatable {
    /// Thumb travel from the center to full strength, equal in every direction
    /// unless the edge of the screen is closer.
    static let radius: CGFloat = 60
    /// Full strength arrives this far from the edge, where a thumb can still press.
    static let edgeMargin: CGFloat = 8
    /// Keeps a touch that lands almost on an edge from being twitchy.
    static let minimumReach: CGFloat = 12

    private(set) var center: CGPoint?
    private(set) var thumb: CGPoint?

    /// The first location of a touch becomes the center. Past full strength the
    /// center trails the thumb, so reversing never has to cross the extra travel.
    /// `screen` is the space the thumb can travel in, in the same coordinates as
    /// `location`; `nil` means unlimited.
    mutating func update(to location: CGPoint, screen: CGRect?) -> (x: Float, y: Float) {
        let limits = screen?.insetBy(dx: Self.edgeMargin, dy: Self.edgeMargin)
        let location = limits.map { limits in
            CGPoint(
                x: min(max(location.x, limits.minX), limits.maxX),
                y: min(max(location.y, limits.minY), limits.maxY)
            )
        } ?? location
        thumb = location
        guard let start = center else {
            center = location
            return (0, 0)
        }
        let dx = location.x - start.x
        let dy = location.y - start.y
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance > 0 else { return (0, 0) }
        let reach = Self.reach(from: start, dx: dx / distance, dy: dy / distance, within: limits)
        if distance > reach {
            let scale = reach / distance
            center = CGPoint(x: location.x - dx * scale, y: location.y - dy * scale)
        }
        // Dividing both by one length keeps the angle true beside an edge.
        let fullTravel = max(reach, distance)
        return (Float(dx / fullTravel), Float((start.y - location.y) / fullTravel))
    }

    mutating func end() {
        center = nil
        thumb = nil
    }

    /// Travel to full strength along a unit direction.
    private static func reach(from start: CGPoint, dx: CGFloat, dy: CGFloat, within limits: CGRect?) -> CGFloat {
        guard let limits else { return radius }
        var reach = radius
        if dx != 0 { reach = min(reach, ((dx < 0 ? limits.minX : limits.maxX) - start.x) / dx) }
        if dy != 0 { reach = min(reach, ((dy < 0 ? limits.minY : limits.maxY) - start.y) / dy) }
        return max(reach, minimumReach)
    }
}
