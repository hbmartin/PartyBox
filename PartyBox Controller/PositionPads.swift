import PartyBoxCore
import SwiftUI

/// What a drag surface looks like. Pads that set a place on the TV are drawn as
/// that place, so they can't be mistaken for pads that steer a direction.
enum AxisPadStyle: Equatable {
    /// A plain pad for steering a direction.
    case direction
    /// A paddle on a rail, for a place along one edge.
    case track
    /// A small map of the arena, for a place in two dimensions.
    case arena

    init(_ component: AxisSurfaceComponent) {
        if component.swipe == .heading {
            self = .direction
        } else {
            self = component.binding == .horizontal ? .track : .arena
        }
    }
}

/// The paddle is as wide as the knob, so it meets both ends of the rail exactly
/// when the axis reaches its limits.
struct PaddleTrack: View {
    let marker: CGPoint
    let accent: Color
    let symbol: String?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28).fill(.white.opacity(0.04))
            RoundedRectangle(cornerRadius: 16).fill(.white.opacity(0.1)).frame(height: 58)
            RoundedRectangle(cornerRadius: 16).strokeBorder(accent.opacity(0.55), lineWidth: 2).frame(height: 58)
            Rectangle().fill(.white.opacity(0.35)).frame(width: 3, height: 26)
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(accent)
                    .frame(width: AxisSurfaceGeometry.knobDiameter, height: 38)
                    .shadow(color: accent, radius: 14)
                if let symbol {
                    Image(systemName: symbol)
                        .font(.headline.weight(.black))
                        .foregroundStyle(.black.opacity(0.8))
                }
            }
            .position(marker)
        }
    }
}

/// The backdrop only: a framed grid with lines crossing at the player's place.
struct ArenaMap: View {
    let marker: CGPoint
    let size: CGSize
    let accent: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.06))
            Path { path in
                for column in 1..<4 {
                    let x = size.width * CGFloat(column) / 4
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                for row in 1..<3 {
                    let y = size.height * CGFloat(row) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.1), lineWidth: 1)
            Path { path in
                path.move(to: CGPoint(x: marker.x, y: 0))
                path.addLine(to: CGPoint(x: marker.x, y: size.height))
                path.move(to: CGPoint(x: 0, y: marker.y))
                path.addLine(to: CGPoint(x: size.width, y: marker.y))
            }
            .stroke(accent.opacity(0.45), lineWidth: 2)
            RoundedRectangle(cornerRadius: 10).strokeBorder(accent.opacity(0.55), lineWidth: 2)
        }
    }
}
