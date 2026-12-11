import Foundation
import PartyNet

/// The Bonjour service PartyBox hosts advertise and controllers browse for. It must
/// match `NSBonjourServices` in both apps' Info.plist files.
public enum PartyBoxNetwork {
    public static let serviceType = "_partybox._tcp"
}

public extension PartyHostConfiguration {
    /// Advertises on `PartyBoxNetwork.serviceType` and colors players from `PlayerPalette`.
    static let partyBox = PartyHostConfiguration(
        bonjourServiceType: PartyBoxNetwork.serviceType,
        playerColorHex: { PlayerPalette.color(for: $0) }
    )
}

public extension PlayerMark {
    var systemImageName: String {
        switch self {
        case .circle: "circle.fill"
        case .square: "square.fill"
        case .triangle: "triangle.fill"
        case .diamond: "diamond.fill"
        case .star: "star.fill"
        case .hexagon: "hexagon.fill"
        case .plus: "plus"
        case .ring: "circle"
        }
    }

    var glyph: String {
        switch self {
        case .circle: "●"
        case .square: "■"
        case .triangle: "▲"
        case .diamond: "◆"
        case .star: "★"
        case .hexagon: "⬢"
        case .plus: "+"
        case .ring: "○"
        }
    }

    var title: String { rawValue.capitalized }
}

public struct RGBComponents: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

public enum ArcadePalette {
    public static let cyan = "#32E6FF"
    public static let magenta = "#FF4FD8"
    public static let lime = "#6DFF78"

    public static func rgb(_ value: String) -> RGBComponents? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, let number = UInt64(hex, radix: 16) else { return nil }
        return RGBComponents(
            red: Double((number >> 16) & 0xFF) / 255,
            green: Double((number >> 8) & 0xFF) / 255,
            blue: Double(number & 0xFF) / 255
        )
    }
}

public enum PlayerPalette {
    public static let colors = [
        ArcadePalette.cyan, ArcadePalette.magenta, "#FFE44D", ArcadePalette.lime,
        "#FF7A3D", "#9F7BFF", "#F5F7FF", "#55A7FF",
    ]

    public static func color(for id: PlayerID) -> String {
        colors[Int(id.rawValue) % colors.count]
    }
}
