import PartyBoxCore
import PartyNet
import PartySession

extension PartyNavigation {
    func authorizesGameAction(
        gameID: String,
        currentGameID: String?,
        schemaVersion: UInt16,
        participant: GameParticipant?,
        eliminatedControllers: Set<ControllerID>
    ) -> Bool {
        phase == .playing && gameID == currentGameID
            && schemaVersion == ControllerScreen.schemaVersion
            && participant.map { !eliminatedControllers.contains($0.controllerID) } == true
    }

    func authorizesSpectatorAction(
        isConnected: Bool,
        participant: GameParticipant?,
        eliminatedControllers: Set<ControllerID>
    ) -> Bool {
        guard phase == .playing, isConnected else { return false }
        guard let participant else { return true }
        return eliminatedControllers.contains(participant.controllerID)
    }
}
