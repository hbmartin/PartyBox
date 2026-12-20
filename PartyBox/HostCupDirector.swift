import Foundation
import Observation
import PartyBoxCore
import PartyGameRuntime
import PartyNet
import PartySession

@MainActor
@Observable
final class HostCupDirector {
    var cupSetupSelection = 0
    var ledger = CupLedger(id: UUID(), games: [], participants: [])
    var cupEventIndex = 0
    var selectedCupGameIDs: [String] {
        get { ledger.selectedCupGameIDs }
        set { ledger.selectedCupGameIDs = newValue }
    }
    var cupPoints: [ControllerID: Int] {
        get { ledger.cupPoints }
        set { ledger.cupPoints = newValue }
    }
    var cupEventWins: [ControllerID: Int] {
        get { ledger.cupEventWins }
        set { ledger.cupEventWins = newValue }
    }
    var cupParticipants: [GameParticipant] {
        get { ledger.cupParticipants }
        set { ledger.cupParticipants = newValue }
    }
#if DEBUG
    @ObservationIgnored var nextIDForTesting: UUID?
#endif
    @ObservationIgnored var currentMatchIsCup = false

    func clearSelection() {
        selectedCupGameIDs = []
        cupSetupSelection = 0
    }

    @discardableResult
    func toggleGame(at index: Int, eligibleGames: [GameDescriptor]) -> Bool {
        guard eligibleGames.indices.contains(index) else { return false }
        let gameID = eligibleGames[index].id
        if let selectedIndex = selectedCupGameIDs.firstIndex(of: gameID) {
            selectedCupGameIDs.remove(at: selectedIndex)
        } else if selectedCupGameIDs.count < 3 {
            selectedCupGameIDs.append(gameID)
        } else {
            return false
        }
        return true
    }

    func begin(participants: [GameParticipant]) {
#if DEBUG
        let id = nextIDForTesting ?? UUID()
        nextIDForTesting = nil
#else
        let id = UUID()
#endif
        ledger = CupLedger(
            id: id, games: selectedCupGameIDs, participants: participants,
            points: Dictionary(uniqueKeysWithValues: participants.map { ($0.controllerID, 0) }),
            wins: Dictionary(uniqueKeysWithValues: participants.map { ($0.controllerID, 0) })
        )
        cupEventIndex = 0
    }

    func abortFirstEvent() {
        ledger = CupLedger(id: ledger.id, games: selectedCupGameIDs, participants: [])
    }

    func reconcileParticipants(_ current: [GameParticipant]) {
        ledger.reconcileParticipants(current)
    }

    func standings(livePlayers: [ControllerID: PlayerInfo]) -> [CupStandingRecord] {
        ledger.standings(livePlayers: livePlayers)
    }

    func reset() {
        ledger = CupLedger(id: UUID(), games: [], participants: [])
        cupSetupSelection = 0
        cupEventIndex = 0
        currentMatchIsCup = false
    }
}
