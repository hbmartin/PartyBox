import PartyNet
import Testing
@testable import PartyBoxCore

@Suite("PartyBox identity and presentation")
struct PartyBoxIdentityTests {
    @Test func arcadePaletteParsesSharedHexColors() throws {
        let cyan = try #require(ArcadePalette.rgb(ArcadePalette.cyan))
        #expect(cyan.red == Double(0x32) / 255)
        #expect(cyan.green == Double(0xE6) / 255)
        #expect(cyan.blue == 1)
        #expect(PlayerPalette.colors[0] == ArcadePalette.cyan)
        #expect(PlayerPalette.colors[1] == ArcadePalette.magenta)
        #expect(PlayerPalette.colors[3] == ArcadePalette.lime)
        #expect(ArcadePalette.rgb("not-a-color") == nil)
        #expect(ArcadePalette.rgb("(#32E6FF)") == nil)
        #expect(ArcadePalette.rgb("##32E6FF") == nil)
    }

    /// The golden fixtures embed these values, so a change here must be deliberate.
    @Test func playerPaletteAndMarkGlyphsArePinned() {
        #expect(PlayerPalette.colors == [
            "#32E6FF", "#FF4FD8", "#FFE44D", "#6DFF78",
            "#FF7A3D", "#9F7BFF", "#F5F7FF", "#55A7FF",
        ])
        #expect(PlayerPalette.color(for: PlayerID(9)) == "#FF4FD8")
        #expect(PlayerMark.allCases.map(\.glyph) == ["●", "■", "▲", "◆", "★", "⬢", "+", "○"])
        #expect(PlayerMark.allCases.map(\.systemImageName) == [
            "circle.fill", "square.fill", "triangle.fill", "diamond.fill",
            "star.fill", "hexagon.fill", "plus", "circle",
        ])
        #expect(PlayerMark.allCases.map(\.title) == [
            "Circle", "Square", "Triangle", "Diamond", "Star", "Hexagon", "Plus", "Ring",
        ])
    }

    @Test func partyBoxHostConfigurationAdvertisesAndColorsPlayers() {
        let configuration = PartyHostConfiguration.partyBox
        #expect(configuration.bonjourServiceType == "_partybox._tcp")
        #expect(configuration.bonjourServiceType == PartyBoxNetwork.serviceType)
        for raw in UInt8(0)..<16 {
            #expect(configuration.playerColorHex(PlayerID(raw)) == PlayerPalette.color(for: PlayerID(raw)))
        }
    }
}
