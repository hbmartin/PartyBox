import Foundation

/// The application owns the timer. A wakeup only has authority over the deadline
/// it was scheduled for, even when an old timer completes during a later match.
public struct DisplayWakePolicy: Sendable {
    public enum Visibility: Equatable, Sendable { case hidden, inactive, active }
    public enum Decision: Equatable, Sendable {
        case off
        case match
        case grace(until: ContinuousClock.Instant)
    }

    private static let grace: Duration = .seconds(300)
    public var visibility: Visibility = .hidden
    public private(set) var deadline: ContinuousClock.Instant?

    public init() {}

    public mutating func transition(from previous: HostPhase, to next: HostPhase, at now: ContinuousClock.Instant) {
        switch next {
        case .playing:
            deadline = nil
        case .gameOver, .cupStandings, .cupComplete:
            if previous.holdsMatch { deadline = now.advanced(by: Self.grace) }
        default:
            break
        }
    }

    public func decision(for phase: HostPhase, at now: ContinuousClock.Instant) -> Decision {
        guard visibility != .hidden else { return .off }
        if phase.holdsMatch { return .match }
        guard let deadline, now < deadline else { return .off }
        return .grace(until: deadline)
    }

    public mutating func acceptedActivity(in phase: HostPhase, at now: ContinuousClock.Instant) {
        guard visibility == .active, case .grace(let until) = decision(for: phase, at: now) else { return }
        let next = now.advanced(by: Self.grace)
        if next > until { deadline = next }
    }

    public mutating func expire(_ scheduled: ContinuousClock.Instant, at now: ContinuousClock.Instant) {
        if deadline == scheduled, now >= scheduled { deadline = nil }
    }

    public mutating func stop() { deadline = nil }
}
