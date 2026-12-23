import Foundation

public struct RequestedInputs: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let orientation = RequestedInputs(rawValue: 1 << 0)
}

public enum ScreenTextStyle: String, Codable, Sendable {
    case title, headline, body, caption
}

public enum ScreenTint: String, Codable, Sendable {
    case accent, secondary, success, warning, plain
}

public struct TextComponent: Codable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let style: ScreenTextStyle
    public let tint: ScreenTint

    public init(id: String, text: String, style: ScreenTextStyle, tint: ScreenTint = .plain) {
        self.id = id
        self.text = text
        self.style = style
        self.tint = tint
    }
}

public struct StatusComponent: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let value: String

    public init(id: String, label: String, value: String) {
        self.id = id
        self.label = label
        self.value = value
    }
}

public enum AxisBinding: String, Codable, Sendable {
    case horizontal, twoDimensional
}

/// How a drag surface behaves when the phone's swipe (trackpad) touch style is on.
/// It also tells the default touch style what the axis means: `.heading` steers a
/// direction with a thumb stick that recenters on release, and anything else sets
/// a place on the pad that stays put.
public enum AxisSwipeStyle: String, Codable, Sendable {
    /// Finger movement nudges the stick like a trackpad cursor, so lifting and
    /// re-placing a finger never jumps the stick.
    case relative
    /// The direction of recent finger travel becomes a full-strength stick
    /// direction. A tap without movement releases the stick to neutral.
    case heading
}

public struct AxisSurfaceComponent: Codable, Equatable, Sendable {
    public let id: String
    public let binding: AxisBinding
    public let instruction: String
    /// Touch hint. `nil` means `.relative`; omitted from the wire when nil.
    public let swipe: AxisSwipeStyle?

    public init(id: String, binding: AxisBinding, instruction: String, swipe: AxisSwipeStyle? = nil) {
        self.id = id
        self.binding = binding
        self.instruction = instruction
        self.swipe = swipe
    }
}

public enum ActionRoute: Codable, Equatable, Sendable {
    case game(String)
    case spectatorVote
    case spectatorReaction
}

public struct ActionButtonComponent: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let route: ActionRoute

    public init(id: String, label: String, route: ActionRoute) {
        self.id = id
        self.label = label
        self.route = route
    }
}

public struct DirectionPadComponent: Codable, Equatable, Sendable {
    public let id: String
    public let instruction: String
    public let upLabel: String
    public let downLabel: String
    public let leftLabel: String
    public let rightLabel: String

    public init(
        id: String,
        instruction: String,
        upLabel: String = "UP",
        downLabel: String = "DOWN",
        leftLabel: String = "LEFT",
        rightLabel: String = "RIGHT"
    ) {
        self.id = id
        self.instruction = instruction
        self.upLabel = upLabel
        self.downLabel = downLabel
        self.leftLabel = leftLabel
        self.rightLabel = rightLabel
    }
}

public struct ChoiceItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String?
    public let tally: Int?

    public init(id: String, title: String, detail: String? = nil, tally: Int? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.tally = tally
    }
}

public struct ChoiceGroupComponent: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let choices: [ChoiceItem]
    public let selection: String?
    public let route: ActionRoute

    public init(id: String, title: String, choices: [ChoiceItem], selection: String?, route: ActionRoute) {
        self.id = id
        self.title = title
        self.choices = choices
        self.selection = selection
        self.route = route
    }
}

public struct EmojiPaletteComponent: Codable, Equatable, Sendable {
    public let id: String
    public let emojis: [String]
    public let cooldownMilliseconds: Int

    public init(id: String, emojis: [String], cooldownMilliseconds: Int = 1_000) {
        self.id = id
        self.emojis = emojis
        self.cooldownMilliseconds = cooldownMilliseconds
    }
}

public enum ScreenComponent: Codable, Equatable, Sendable {
    case text(TextComponent)
    case status(StatusComponent)
    case axisSurface(AxisSurfaceComponent)
    case actionButton(ActionButtonComponent)
    case directionPad(DirectionPadComponent)
    case choiceGroup(ChoiceGroupComponent)
    case emojiPalette(EmojiPaletteComponent)
}

public struct ControllerScreen: Codable, Equatable, Sendable {
    public static let schemaVersion: UInt16 = 2

    public let accessibilityID: String
    public let accentColorHex: String
    public let requestedInputs: RequestedInputs
    public let components: [ScreenComponent]

    public init(
        accessibilityID: String,
        accentColorHex: String,
        requestedInputs: RequestedInputs = [],
        components: [ScreenComponent]
    ) {
        self.accessibilityID = accessibilityID
        self.accentColorHex = accentColorHex
        self.requestedInputs = requestedInputs
        self.components = components
    }

    public var isValid: Bool {
        guard accessibilityID.count <= 80,
              accentColorHex.count == 7,
              accentColorHex.hasPrefix("#"),
              accentColorHex.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
              components.count <= 32 else { return false }
        var ids = Set<String>()
        for component in components {
            let id: String = switch component {
            case .text(let value): value.id
            case .status(let value): value.id
            case .axisSurface(let value): value.id
            case .actionButton(let value): value.id
            case .directionPad(let value): value.id
            case .choiceGroup(let value): value.id
            case .emojiPalette(let value): value.id
            }
            guard !id.isEmpty, id.count <= 80, ids.insert(id).inserted else { return false }
        }
        return true
    }
}

public enum ControllerActionValue: Codable, Equatable, Sendable {
    case trigger
    case choice(String)
}

public struct ControllerSteering: Codable, Equatable, Sendable {
    public let axisX: Float
    public let axisY: Float

    public init(axisX: Float, axisY: Float) {
        self.axisX = axisX
        self.axisY = axisY
    }
}

public struct ControllerAction: Codable, Equatable, Sendable {
    public let id: String
    public let value: ControllerActionValue
    public let steering: ControllerSteering?

    public init(id: String, value: ControllerActionValue, steering: ControllerSteering? = nil) {
        self.id = id
        self.value = value
        self.steering = steering
    }
}
