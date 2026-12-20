import Foundation
import PartyBoxCore
import PartyNet
import PartySession

@MainActor
protocol DeliveryEndpoint: AnyObject {
    func owns(_ worker: ControllerDelivery) -> Bool
    func resolve(_ reference: ResultReference, for recipient: ResultRecipient) -> HostPresentation?
    func layout(for playerID: PlayerID) -> ControllerLayout
    func send(_ presentation: HostPresentation, through worker: ControllerDelivery) async -> Bool
    func retire(_ worker: ControllerDelivery)
}

/// A single writer for one welcomed connection. The owner can replace a worker
/// without waiting for its last send to return. Results remain references until
/// dispatch so an intervening clear can suppress either archive independently.
@MainActor
final class ControllerDelivery {
    let id = UUID()
    let playerID: PlayerID
    let recipient: ResultRecipient
    let generation: UUID
    var connectionID: UUID { recipient.connection }
    private(set) var task: Task<Void, Never>?
    private let now: @MainActor () -> ContinuousClock.Instant
    var roster: [PlayerInfo]?
    var needsLayout = false
    private var lastStateWasRoster = false
    private var live: [ResultReference] = []
    private var replay: [ResultReference] = []
    private var cues: [(HostPresentation, ContinuousClock.Instant)] = []
    var hasReplay: Bool { !replay.isEmpty }

    init(playerID: PlayerID, recipient: ResultRecipient, generation: UUID,
         now: @escaping @MainActor () -> ContinuousClock.Instant) {
        self.playerID = playerID
        self.recipient = recipient
        self.generation = generation
        self.now = now
    }

    func start(_ endpoint: any DeliveryEndpoint) {
        guard task == nil else { return }
        task = Task { @MainActor [weak self, weak endpoint] in
            guard let self else { return }
            defer { endpoint?.retire(self) }
            while !Task.isCancelled, let endpoint, endpoint.owns(self),
                  let presentation = next(endpoint) {
                guard await endpoint.send(presentation, through: self) else { return }
            }
        }
    }

    func cancel() { task?.cancel() }

    func enqueue(_ references: [ResultReference], live current: ResultReference?) {
        for reference in references {
            if reference == current { live.append(reference) }
            else { replay.append(reference) }
        }
    }

    func enqueueCue(_ presentation: HostPresentation) {
        if cues.count == 8 { cues.removeFirst() }
        cues.append((presentation, now().advanced(by: .milliseconds(250))))
    }

    func clearCues() { cues.removeAll() }

    private func next(_ endpoint: any DeliveryEndpoint) -> HostPresentation? {
        while !live.isEmpty {
            if let result = endpoint.resolve(live.removeFirst(), for: recipient) { return result }
        }
        if let roster, !needsLayout || !lastStateWasRoster {
            self.roster = nil
            lastStateWasRoster = true
            return .roster(roster)
        }
        if needsLayout {
            needsLayout = false
            lastStateWasRoster = false
            return .layout(endpoint.layout(for: playerID))
        }
        let instant = now()
        while !cues.isEmpty {
            let (cue, expires) = cues.removeFirst()
            if instant < expires { return cue }
        }
        while !replay.isEmpty {
            if let result = endpoint.resolve(replay.removeFirst(), for: recipient) { return result }
        }
        return nil
    }
}
