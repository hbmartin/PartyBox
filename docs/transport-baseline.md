# Loopback transport evidence

On macOS run the following from the repository root. Keep the full Xcode log private. Extract only the fields beginning at `reuse=` and ending at `stall=…` or `stopped=…`. System logs may include endpoints.

```sh
xcodebuild test -project PartyBox.xcodeproj -scheme PartyBox -testPlan PartyBox-Normal \
  -destination 'platform=macOS' -only-testing:PartyBoxTests/PartyBoxTests/loopbackStageProgressAcrossMatches
```

The December 19, 2026 debug run on the PR 18 base used seed 42, six loopback bots and one captain. Each match advanced the Pong scene for one second and then injected completion. Each row summarizes deltas for the three on-court bots. The other three bots were on the bench. Compare within a single welcomed connection only. A sample counts a read of the latest accepted input, which can be reused across ticks. Unchanged input need not be sent every tick.

| Host lifetime | Match | Decisions | Loop iterations | Attempts / completions / accepts | Samples | Send errors | First stall |
|---|---|---|---|---|---|---|---|
| Fresh A | 1 | 58 | 58 | 5–7 each | 59 | 0 | none |
| Fresh B | 1 | 57 | 56–57 | 5–7 each | 59 | 0 | none |
| Reused | 1 | 57 | 57 | 5–7 each | 58 | 0 | none |
| Reused | 2 | 58 | 57–58 | 5 each | 59 | 0 | none |

All three hosts stopped with no listening port or event consumer left. All twelve bench observations had zero game samples. No crash occurred in this short comparison. The full macOS host suite passed 86 tests in 17.736 seconds.

## Open investigations

Track the [earlier reports](https://github.com/hbmartin/PartyBox/pull/88) and later soak failures independently. Keep the failing iteration, seed, platform, first zero stage, error count, teardown status and any crash report when repeating the run.

| Signature | Status | Evidence still needed |
|---|---|---|
| Zero sends | Open | Reproduce a stalled active seat and identify the first missing stage. |
| Network.framework fatal error | Open | Symbolicated crash trace and the last successful lifecycle transition. An address-in-use message alone cannot establish a cause. |
| Captain timeout | Open | Correlate the welcome commit, event consumption and captain assignment. |
| Unfinished soak | Open | Capture the last complete stage and process exit or watchdog reason through the default run. |

Keep these separate from the [two policy-clock timeouts](session-baseline.md). Retain the real client experiments even when local input is selected.
