import Foundation
import PartySession
import Testing
@testable import PartyBox

@MainActor
struct HostEventQueueTests {
    @Test func immediateCallbacksFollowTheWholeSubmittingTurn() {
        let queue = HostEventQueue()
        var trace: [String] = []
        queue.send {
            trace.append("commit")
            queue.send {
                trace.append("receipt")
                queue.send { trace.append("nested receipt") }
            }
            trace.append("submit")
            queue.send { trace.append("second receipt") }
        }
        #expect(trace == ["commit", "submit", "receipt", "second receipt", "nested receipt"])
    }

    @Test func recoveryAndRestartHaveDifferentOwnership() {
        var lifetime = HostLifetime()
        let original = lifetime.begin(recovering: false)
        let party = lifetime.scope.party
        let closing = lifetime.end(preservingParty: true)
        #expect(!lifetime.running && closing != original)
        let recovered = lifetime.begin(recovering: true)
        #expect(recovered != closing && recovered != original)
        #expect(lifetime.scope.party == party)
        lifetime.end(preservingParty: false)
        #expect(!lifetime.running && lifetime.scope.party != party)
        _ = lifetime.begin(recovering: false)
        #expect(lifetime.running && lifetime.scope.party != party)
    }

#if os(macOS)
    @Test(.timeLimit(.minutes(1))) func controlledTerminationDeadlineRepliesOnce() async {
        let gate = ApplicationTerminationGate()
        let (ticks, clock) = AsyncStream<Void>.makeStream()
        let (work, finish) = AsyncStream<Void>.makeStream()
        let (responses, replies) = AsyncStream<Void>.makeStream()
        var replyCount = 0
        let result = gate.begin(
            timeout: .seconds(10),
            sleep: { delay in
                #expect(delay == .seconds(10))
                for await _ in ticks { break }
            },
            shutdown: { for await _ in work { break } },
            reply: {
                replyCount += 1
                replies.yield()
            }
        )
        #expect(result == .started)
        clock.yield()
        for await _ in responses { break }
        finish.finish()
        clock.finish()
        replies.finish()
        #expect(replyCount == 1)
        #expect(gate.begin(timeout: .seconds(10), shutdown: {}, reply: {}) == .alreadyFinished)
    }
#endif
}
