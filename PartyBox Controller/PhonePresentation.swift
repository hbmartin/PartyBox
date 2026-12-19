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

    /// The same layout can be sent repeatedly as roster and state work coalesce.
    mutating func install(_ next: ControllerLayout) -> Bool {
        guard layout != next else { return false }
        let changesControls = layout.isGame || next.isGame
        layout = next
        return changesControls
    }
}
