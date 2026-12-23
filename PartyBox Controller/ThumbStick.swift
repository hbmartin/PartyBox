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
    /// Thumb travel from the center to full strength, equal in every direction.
    static let radius: CGFloat = 60

    private(set) var center: CGPoint?

    /// The first location of a touch becomes the center. Past full strength the
    /// center trails the thumb, so reversing never has to cross the extra travel.
    mutating func update(to location: CGPoint) -> (x: Float, y: Float) {
        guard let start = center else {
            center = location
            return (0, 0)
        }
        var dx = location.x - start.x
        var dy = start.y - location.y
        let distance = (dx * dx + dy * dy).squareRoot()
        if distance > Self.radius {
            let scale = Self.radius / distance
            dx *= scale
            dy *= scale
            center = CGPoint(x: location.x - dx, y: location.y + dy)
        }
        return (Float(dx / Self.radius), Float(dy / Self.radius))
    }

    mutating func end() { center = nil }
}
