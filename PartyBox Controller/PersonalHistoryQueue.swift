import Foundation

/// Accept work synchronously from the client event loop. A waiter can be cancelled
/// without cancelling a write or changing the order of the following clear/load.
@MainActor
final class PersonalHistoryQueue {
    private var tail: (id: UUID, task: Task<Void, Never>)?

    @discardableResult
    func submit(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail?.task
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if self?.tail?.id == id { self?.tail = nil }
        }
        tail = (id, task)
        return task
    }

    func drain() async { await tail?.task.value }
}
