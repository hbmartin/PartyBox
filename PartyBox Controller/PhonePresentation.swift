import PartyBoxCore
import PartyNet

struct PhonePresentation {
    var roster: [PlayerInfo] = []
    var layout: PartyBoxCore.ControllerLayout = .lobby(.waiting) {
        didSet {
            if case .game(let envelope) = layout {
                controllerScreen = envelope.validatedControllerScreen
            } else {
                controllerScreen = nil
            }
        }
    }
    private(set) var controllerScreen: ControllerScreen?

    /// Report a new control lifetime, ignoring passive updates such as spectator tallies.
    mutating func install(_ next: ControllerLayout) -> Bool {
        guard layout != next else { return false }
        let previous = layout
        let previousScreen = controllerScreen
        layout = next
        guard case .game(let old) = previous, case .game(let new) = next,
              old.gameID == new.gameID, let previousScreen, let controllerScreen else {
            return previous.isGame || next.isGame
        }
        return previousScreen.accessibilityID != controllerScreen.accessibilityID
            || previousScreen.requestedInputs != controllerScreen.requestedInputs
            || previousScreen.components.compactMap(Control.init) != controllerScreen.components.compactMap(Control.init)
    }

    private enum Control: Equatable, Sendable {
        case axis(String, AxisBinding, AxisSwipeStyle)
        case directionPad(String)
        case action(String, ActionRoute)
        case choices(String, ActionRoute)
        case reactions(String)

        init?(_ component: ScreenComponent) {
            switch component {
            case .axisSurface(let axis): self = .axis(axis.id, axis.binding, axis.swipe ?? .relative)
            case .directionPad(let pad): self = .directionPad(pad.id)
            case .actionButton(let button): self = .action(button.id, button.route)
            case .choiceGroup(let group): self = .choices(group.id, group.route)
            case .emojiPalette(let palette): self = .reactions(palette.id)
            case .text, .status: return nil
            }
        }
    }
}
