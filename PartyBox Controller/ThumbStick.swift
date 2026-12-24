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
    /// Keep a usable stroke when starting near or beyond a safe-area boundary.
    static let minimumTravel: CGFloat = 10
    /// Touch coordinates can stop just short of the window's outer boundary.
    static let physicalMargin: CGFloat = 0.5
    /// Reject tiny rolls at the glass edge, even where less travel is available.
    static let minimumPhysicalTravel: CGFloat = 3.5

    private(set) var center: CGPoint?
    private(set) var thumb: CGPoint?

    /// The first location of a touch becomes the center. Past full strength the
    /// center trails the thumb, so reversing never has to cross the extra travel.
    /// `screen` is the space the thumb can travel in, in the same coordinates as
    /// `location`; `nil` means unlimited. It only shortens the travel, so the
    /// stick always points the way the thumb went.
    mutating func update(to location: CGPoint, screen: CGRect?, physicalBounds: CGRect? = nil) -> (x: Float, y: Float) {
        thumb = location
        guard let start = center else {
            center = location
            return (0, 0)
        }
        let dx = location.x - start.x
        let dy = location.y - start.y
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance > 0 else { return (0, 0) }
        if distance > Self.radius {
            let scale = Self.radius / distance
            center = CGPoint(x: location.x - dx * scale, y: location.y - dy * scale)
        }
        let reach = Self.reach(from: start, dx: dx / distance, dy: dy / distance, within: screen, physicalBounds: physicalBounds)
        let fullTravel = max(reach, distance)
        return (Float(dx / fullTravel), Float((start.y - location.y) / fullTravel))
    }

    mutating func end() {
        center = nil
        thumb = nil
    }

    /// Travel to full strength along a unit direction.
    private static func reach(from start: CGPoint, dx: CGFloat, dy: CGFloat,
                              within screen: CGRect?, physicalBounds: CGRect?) -> CGFloat {
        guard let screen else { return radius }
        func travel(room: CGFloat, slope: CGFloat) -> CGFloat {
            guard slope != 0 else { return radius }
            return max(minimumTravel, room - edgeMargin) / abs(slope)
        }
        let horizontal = travel(room: dx < 0 ? start.x - screen.minX : screen.maxX - start.x, slope: dx)
        let vertical = travel(room: dy < 0 ? start.y - screen.minY : screen.maxY - start.y, slope: dy)
        let comfortable = min(radius, horizontal, vertical)
        // Only the physical edge can shorten the minimum stroke. Safe-area
        // insets still allow travel beyond the guide without a sensitivity jump.
        guard let physicalBounds else { return comfortable }
        func limit(_ room: CGFloat, _ slope: CGFloat) -> CGFloat {
            guard room > 0, slope != 0 else { return radius }
            return max(minimumPhysicalTravel, room - physicalMargin) / abs(slope)
        }
        return min(comfortable,
                   limit(dx < 0 ? start.x - physicalBounds.minX : physicalBounds.maxX - start.x, dx),
                   limit(dy < 0 ? start.y - physicalBounds.minY : physicalBounds.maxY - start.y, dy))
    }
}
