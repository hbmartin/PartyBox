import Foundation

/// What a `PartyHost` publishes about itself and its players.
///
/// The default advertises nothing on Bonjour and gives every player the neutral
/// color `#FFFFFF`. An app supplies its own service type and palette.
public struct PartyHostConfiguration: Sendable {
    public static let neutralPlayerColorHex = "#FFFFFF"

    /// The Bonjour service type to advertise, such as `_example._tcp`. When it is
    /// `nil`, the host listens without advertising, and clients reach it by address.
    public var bonjourServiceType: String?

    /// The color, as `#RRGGBB`, that the host assigns to each player.
    public var playerColorHex: @Sendable (PlayerID) -> String

    public init(
        bonjourServiceType: String? = nil,
        playerColorHex: @escaping @Sendable (PlayerID) -> String = { _ in
            PartyHostConfiguration.neutralPlayerColorHex
        }
    ) {
        self.bonjourServiceType = bonjourServiceType
        self.playerColorHex = playerColorHex
    }
}
