# Loopback transport evidence

On macOS run the following from the repository root. Keep the full Xcode log private. Extract only the fields beginning at `reuse=` and ending at `stall=…` or `stopped=…`. System logs may include endpoints.

```sh
xcodebuild test -project PartyBox.xcodeproj -scheme PartyBox -testPlan PartyBox-Normal \
  -destination 'platform=macOS' '-only-testing:PartyBoxTests/PartyBoxTests/loopbackStageProgressAcrossMatches(reuseHost:)'
```

The December 19, 2026 debug run on the PR 18 base used seed 42, six loopback bots and one captain. Each match advanced the Pong scene for one second and then injected completion. Each row summarizes deltas for the three on-court bots. The other three bots were on the bench. Compare within a single welcomed connection only. A sample counts a read of the latest accepted input, which can be reused across ticks. Unchanged input need not be sent every tick.

| Host lifetime | Match | Decisions | Loop iterations | Attempts / completions / accepts | Samples | Send errors | First stall |
|---|---|---|---|---|---|---|---|
| Fresh A | 1 | 58 | 58 | 5–7 each | 59 | 0 | none |
| Fresh B | 1 | 57 | 56–57 | 5–7 each | 59 | 0 | none |
| Reused | 1 | 57 | 57 | 5–7 each | 58 | 0 | none |
| Reused | 2 | 58 | 57–58 | 5 each | 59 | 0 | none |

All three hosts stopped with no listening port or event consumer left. All twelve bench observations had zero game samples. No crash occurred in this short comparison. The full macOS host suite passed 86 tests in 17.736 seconds.

## Stalled writes during verification

A macOS AddressSanitizer run at `f58824f` on December 19, 2026 caught zero progress in the second fresh host. The same seed and one-second measurement window produced 56 decisions for each active seat. All three had zero subsequent loop iterations, attempts, completions, accepts, samples and send errors in that window. Two bench seats attempted one write each with no completion. The host stopped. The reused host progressed. Five unchanged repetitions passed. Address-in-use messages in the log do not establish why this happened.

The controlled test `stalledDatagramDoesNotPreventTCPFallback` holds the first UDP write open. Previously the client never scheduled the next input tick, so it could not observe the one-second acknowledgment deadline. With a separate UDP writer the test observes two ordered TCP frames carrying changed input, one UDP attempt and cancellation on disconnect. The test establishes this failure mode independently. The original socket stall has no confirmed trigger. The real loopback test keeps its one-second window.

The test `stalledDatagramsAllowBoundedRecoveryWithoutWaitingForCancellation` simulates sends that ignore cancellation. After a send has been outstanding for one second, the client cancels it and probes on a fresh UDP socket. UDP is healthy only after a send both returns and is acknowledged, in either order. The client allows at most two unresolved sends across reconnects. If both hang, input continues over TCP until one returns and frees a slot. Late completions cannot clear the current writer. The cadence tests wait for reserved sends to complete and for the proxy to observe all sent datagrams before advancing the next tick.

Three more controlled tests cover what a stalled send affects beyond its own session or socket.

| Test | Condition | Result |
|---|---|---|
| `newSessionUsesTCPAtOnceWhileEarlierSendsHoldBothUDPSlots` | Two sends from an earlier session still hold both slots after a reconnect. | The new session sends over TCP from its first tick and restores UDP once a slot frees and its probe is acknowledged. |
| `acknowledgedDatagramWhoseSendNeverReturnsSettlesIntoTCP` | The host acknowledges every datagram, but no send returns. | The client enters fallback after one second and stays there. The acknowledgments alone do not restore UDP. |
| `rotatedClientSocketsDoNotExhaustTheHostUDPHandlers` | One client opens more sockets than the host's handler limit within the idle timeout. | The host keeps the two newest flows for each session token, so other controllers can still open one. |

## Open investigations

Track the [earlier reports](https://github.com/hbmartin/PartyBox/pull/88) and later soak failures independently. Keep the failing iteration, seed, platform, first zero stage, error count, teardown status and any crash report when repeating the run.

| Signature | Status | Evidence still needed |
|---|---|---|
| Zero sends | Open | The input loop stopped advancing. Correlate a pending socket operation with the first missing tick on a real host. |
| Network.framework fatal error | Open | Symbolicated crash trace and the last successful lifecycle transition. An address-in-use message alone cannot establish a cause. |
| Captain timeout | Open | Correlate the welcome commit, event consumption and captain assignment. |
| Unfinished soak | Open | Capture the last complete stage and process exit or watchdog reason through the default run. |

Keep these separate from the [two policy-clock timeouts](session-baseline.md). Retain the real client experiments even when local input is selected.

## PR 22 decision

**Keep loopback as the default.** Release continues to use real bot clients. Debug `--local-bots` opts in to the in-process provider for lobby fill. Any `--bot-count` argument takes precedence and uses loopback. The on-device comparison is outstanding.

The same macOS test after the provider work produced 57–58 decisions, 57–58 iterations, 5–7 completed sends, 5–8 accepts and 57–59 samples per active seat. All twelve observations progressed with zero send errors. The counters are read on separate actors, so a frame in flight at a window boundary can affect the delta. All 88 host tests passed, including the explicit loopback fixture and a separate seven-local-bot Cup. Both PartyKit configurations passed all 212 tests.

**Stable transport failed independently.** The first seed-42 fault rig run requested eight clients at 60 Hz for 300 seconds with no loss injected. Each client issued 18,000 updates. The host applied 14,424–14,436 frames per seat. Controller 2 entered TCP fallback unexpectedly (exit 1). Median ping was 1.99 ms, p95 was 24.36 ms and maximum was 1,299.97 ms. This establishes neither a cause nor a connection to the earlier zero-send report. Retain the failure across retries. The [coverage map](session-coverage.md) tracks the full verification attempts.

A fresh rig with seed 42 ran the remaining scenarios separately. Each phase used eight clients at 60 Hz. The three fault phases ran for 30 seconds each. The stable retry ran for the original 300 seconds after a reset.

| Phase | TCP sends per controller | Frames applied per controller | Result |
|---|---|---|---|
| 100% UDP loss | 766–768 | 766–768 | Expected fallback |
| UDP restored | 0 | 1,492–1,496 | UDP restored |
| 15% loss, 12 ms delay, 7 ms jitter, reorder window 2 | 0 | 629–649 | Passed the impairment checks |
| Stable retry | 0 | 15,568–15,580 | Passed, maximum ping 102.38 ms |

`TCPCutReconnectsToSameHostInstance` and `upstreamRestartReturnsExistingControllerToPicker` each ran and passed. A separate six-test fault proxy selection also passed, including `completeUDPLossFallsBackThenRecoversFromProbes` on a continuous connection and repeated eight-controller waves. The load client makes a new wave for each phase. These measurements cover the transport portion of `scripts/verify.sh soak` only. The earlier fallback failure and the four open signatures still need independent explanations.
