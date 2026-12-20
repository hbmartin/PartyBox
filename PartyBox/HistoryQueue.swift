import Foundation

/// Reserve a place synchronously on the main actor, then wait independently of the submitter.
/// A job includes publication of its receipts. No other job starts between a batch's writes.
@MainActor
final class HistoryQueue {
    @MainActor
    final class Ticket {
        let id: UUID
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var finished = false

        fileprivate init(id: UUID) { self.id = id }

        func wait() async {
            if finished { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        fileprivate func finish() {
            finished = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private struct Job {
        let ticket: Ticket
        let perform: @MainActor () async -> Void
    }

    private var jobs: [Job] = []
    private var running: Ticket?
    var latestID: UUID? { jobs.last?.ticket.id ?? running?.id }

    @discardableResult
    func submit(id: UUID = UUID(), _ perform: @escaping @MainActor () async -> Void) -> Ticket {
        let ticket = Ticket(id: id)
        let idle = running == nil && jobs.isEmpty
        jobs.append(Job(ticket: ticket, perform: perform))
        if idle {
            Task { await self.consume() }
        }
        return ticket
    }

    private func consume() async {
        while !jobs.isEmpty {
            let job = jobs.removeFirst()
            running = job.ticket
            await job.perform()
            running = nil
            job.ticket.finish()
        }
    }
}
