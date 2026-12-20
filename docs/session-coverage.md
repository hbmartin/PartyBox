# PartySession review and coverage map

Review the [implementation plan](partybox-implementation-plan.md) alongside the [characterization baseline](session-baseline.md). The numbered changes form one draft stack. Each PR compares against its immediate parent. Review and merge from the bottom, retargeting the next PR to the merged base as needed. Keep later drafts out of a rollout until their checks pass.

| Review slice | Entry | Last change | Main question |
|---|---|---|---|
| Completion | [01](https://github.com/hbmartin/PartyBox/pull/94) | [07](https://github.com/hbmartin/PartyBox/pull/100) | Can an interrupted final save score twice or publish into the next party? |
| Admission | [08](https://github.com/hbmartin/PartyBox/pull/101) | [11](https://github.com/hbmartin/PartyBox/pull/104) | Does the first published roster already identify the correct captain? |
| Full match | [12](https://github.com/hbmartin/PartyBox/pull/105) | [15](https://github.com/hbmartin/PartyBox/pull/108) | Do match, role and screen refer to the same owner and revision? |
| Delivery and phone | [16](https://github.com/hbmartin/PartyBox/pull/109) | [18](https://github.com/hbmartin/PartyBox/pull/111) | Can another peer or a slow disk block controls? |
| Bots | [19](https://github.com/hbmartin/PartyBox/pull/112) | [22](https://github.com/hbmartin/PartyBox/pull/115) | Do local inputs match the reference and is the transport independently healthy? |
| Verification | [23](https://github.com/hbmartin/PartyBox/pull/116) | 24, this document | Can reviewers reproduce each failure and identify checks that never ran? |

**Release decision.** Retain loopback as the default. Debug `--local-bots` selects in-process lobby fill. Explicit `--bot-count` still creates clients. Hardware and network evidence remain incomplete. The [transport record](transport-baseline.md) preserves both successful and failed attempts.

## Ownership audit

| Decision | Current owner and boundary | Policy and adapter evidence |
|---|---|---|
| Admission and replacement | [PartyHost](../PartyNet/Sources/PartyNet/Host/PartyHost.swift) reserves slots, commits welcome or rolls back, and publishes [ordered updates](../PartyNet/Sources/PartyNet/Host/HostUpdate.swift). [HostCoordinator](../PartyBox/HostCoordinator.swift) subscribes once per run. The public legacy event stream still serves PartyNet callers and tests. | [Identity tests](../PartyNet/Tests/PartyNetTests/IdentityAssignmentTests.swift) cover failed welcomes, same-roster replacement, mark transfers and mixed full capacity. [SessionRosterTests](../PartyKit/Tests/PartySessionTests/SessionRosterTests.swift) reject gaps and stale commands. |
| Party state | [PartySession](../PartyKit/Sources/PartySession) owns roster, captain, readiness, navigation, wake deadline, turn order, scoring, replay, participation and projections. The app reads these values. The former HostFlow and HostCupDirector paths are gone. | [Session tests](../PartyKit/Tests/PartySessionTests) drive an empty lobby through a three-event Cup, an interrupted batch and separate free play. The host still exercises real joins, reconnects, bench changes and private layouts. |
| App lifetime and runtime callbacks | [HostEventQueue](../PartyBox/HostEventQueue.swift) serializes main-actor turns. Recovery keeps the party and changes the run. [HostGameAdapter](../PartyBox/HostGameAdapter.swift) buffers synchronous callbacks until activation and detaches the scene at finish. | [Event order](../PartyBoxTests/HostEventQueueTests.swift) and [game adapter](../PartyBoxTests/HostGameAdapterTests.swift) tests cover nested callbacks, stale completions and stop during construction. |
| Host records | [HostRecords](../PartyBox/HostRecords.swift) uses one [HistoryQueue](../PartyBox/HistoryQueue.swift) for loading, a match plus optional Cup, clearing and draining. Single-record fixture helpers are Debug-only. Each archive has an independent warning. | [HistoryQueueTests](../PartyBoxTests/HistoryQueueTests.swift) hold a job and check canonical duplicates. [Host integration](../PartyBoxTests/PartyBoxTests.swift) also checks one-sided failures, clear ordering and termination during a save. |
| Per-connection work | [ControllerDelivery](../PartyBox/ControllerDelivery.swift) prioritizes live results, alternates roster and layout, expires cues and drains replay. The host verifies the worker and owner and resolves retained records at dispatch. | [Worker tests](../PartyBoxTests/ControllerDeliveryTests.swift) force a send failure. Real blocked writes, replacement connections, expired cues and partial clears remain in the host suite. |
| PartyPad | [ControllerCoordinator](../PartyBox%20Controller/ControllerCoordinator.swift) routes ordered events. [PersonalHistoryQueue](../PartyBox%20Controller/PersonalHistoryQueue.swift) serializes local disk operations. PhoneInput, PhonePresentation and PhoneEffects reset independently. | [Controller tests](../PartyBox%20ControllerTests/PartyBox_ControllerTests.swift) hold both archives while applying a layout and reset, check relaunch after clear, and preserve passive touch and motion settings. The live fault-rig UI case exercises the actual client. |
| Game input | [HostBotDirector](../PartyBox/HostBotDirector.swift) manages providers. [LocalBotInputs](../PartyKit/Sources/PartyGameRuntime/GameRuntime.swift) belongs to one match. ArcadeInputSampler and PongScene consume decisions directly alongside validated frames. Frame traffic bypasses session turns. | [LocalInputTests](../PartyKit/Tests/PartyGamesTests/LocalInputTests.swift) compare every game through completion. Only cue delivery UUIDs are normalized. The host tests retain real loopback clients and exercise a seven-local-bot Cup with human replacement. |

### Final event trace

With two players and three captain wins, the first valid completion freezes the outcome and enters `finishing`. The scene detaches immediately. A second completion produces no work. The writer accepts the last match and Cup as a single job. The match receipt precedes the Cup receipt. The final Cup contains three distinct match IDs in event order, scores 24 and 18, and event wins 3 and 0.

| Interruption | Required observation |
|---|---|
| Grace reconnect | A new connection under the existing admission can claim recent matches. |
| Expiry and rejoin | The new admission loses earlier match eligibility. The controller in the Cup standings retains its Cup eligibility. A recycled slot alone conveys neither. |
| Recovery during either write | The accepted job finishes before the recovery load. An old run cannot publish into the current screen. A same-party Cup can still become eligible. |
| Explicit stop and restart | The new party can read retained history without inheriting the old replay window. |
| Clear behind a final write | Both receipts precede the clear. Queued sends consult what remains in each archive. An unsuccessful clear preserves that archive. |

### Reviewing a replay-rule change

For a hypothetical reduction of the match window from eight to four, change the per-admission eviction in [ResultSession.receive](../PartyKit/Sources/PartySession/ResultSession.swift) and the exact match IDs expected by `replayLimitsAndCanonicalDuplicate` in [ResultSessionTests](../PartyKit/Tests/PartySessionTests/ResultSessionTests.swift). Keep the Cup limit and same-connection deduplication assertions. Adjust the count asserted by the host reconnect test only if the product rule changes. Run `swift test --package-path PartyKit --filter PartySessionTests` and `reconnectReplaysOnlyRecentMatchesFromTheSameAdmission`. Views, archive format, socket teardown and watchdog are unaffected. Both limits remain eight.

## What moved out of the app suite

The three direct scoring tests from PR 01 now run under their original names in [CupLedgerTests](../PartyKit/Tests/PartySessionTests/CupLedgerTests.swift). They cover compacted forfeits and practice, shared placements, and split wins with two personal co-champion records. [MatchProgressTests](../PartyKit/Tests/PartySessionTests/MatchProgressTests.swift) isolates the event-win tiebreaker and full-room points scale. The real three-event Cup and stopped-save cases remain in the app target.

No socket-backed regression was removed. From PR 01 to the final host file, connection call sites increased from 65 in 28 tests to 69 in 31 tests. Polling sites increased from 149 in 40 tests to 156 in 43 tests. The additions verify integration, including the first welcome, repeated loopback matches and mixed local seats. Policy changes can now run in 23 session tests without a listener, wall-clock sleep or scene. Reproduce the counts by grouping `.connect(host:` and `try await waitUntil` by enclosing test in `PartyBoxTests/PartyBoxTests.swift`. Parameterized cases count once.

## Verification record

Measured on December 19, 2026 on the development Mac. Timings below are Swift Testing suite times, excluding compilation. Counts treat a parameterized test as one test. The [baseline](session-baseline.md) lists toolchain versions and the original failure order.

| Bundle | PR 01 | Focused run after migration |
|---|---|---|
| macOS host | 76 in 13.018 s | 85 in 15.245 s. The repeated fresh and reused loopback experiment adds four one-second observation windows. |
| PartySession | No target | 23 in 0.016 s, including the three scoring cases. |
| PartyBoxCore | 38 in 0.986 s | 38 in 0.612 s, including the unchanged v1 archive fixture. |
| PartyGames | 152 in 21.732 s | 154 in 13.621 s, including all eight seeded replays. |
| tvOS host | 72 in 12.462 s | 80 in 14.092 s after the clean installation and upgrade checks. |
| iOS controller | 40 in 0.615 s | 42 in 0.431 s at `f1eb5a2`. The configured live fault-rig UI test ran and passed in 47.108 s. |

The complete PartyKit runs passed all 215 tests in Debug and Release. After strengthening the rank and fourth-selection assertions, all 23 session tests passed again in both configurations. The independent PartyFault suite passed all 14 tests. Unsigned Release builds passed for macOS, tvOS and iOS. The separate PartyNet, PartyKit and PartyFault Release builds passed. These are individual checks, with different machine loads and overlapping builds. Treat the time differences as observations only.

### Run order and failures

- PR 01 hit the PartyNet debug stage twice. Ping and rename clock tests exceeded 60 seconds and the watchdog reached 600 seconds. One handshake assertion also failed on the first attempt.
- On PR 15, 79 tvOS host tests passed. The package runner stalled before reporting cases and was interrupted. On PR 22, the independent package run passed 154 game and 20 session tests. In two separate 83-test host runs, `cupEventExcludesBotWithoutClientPlayerButKeepsItsStandings` saw no captain after connecting and `rejectedFourthCupEventKeepsReadyVotes` timed out waiting for four people. The captain case passed on the second run. Both failures occurred before the scoring or selection assertions.
- On PR 23, `scripts/verify.sh normal` exited 1 at `partynet-tests`. Two cancellation checks (`disconnectCancelsAHandshakeWaitingForWelcome` and `cancellationAfterWelcomeSendsLeave`) failed their three-second waits. The omitted-first-datagram case of `delayedForwardsStayBounded` timed out at 60 seconds. The earlier ping and rename cases passed. All five cases passed on a focused serial run. The complete serial PartyNet suite passed 116 tests in 30.642 s. Later concurrent runs are recorded below.
- The report rehearsal retained exit 17, watchdog deadline 124, skipped live evidence and a successful retry in separate artifacts. All 17 original watchdog cases passed. The local hosted-build equivalent and discovery command passed. The PR 23 hosted static checks passed. The hosted Mac jobs were queued at the first review.
- At `f1eb5a2` all 80 final tvOS host cases passed on a new Apple TV simulator. A clean build launched successfully. The upgrade check installed PR 01, seeded the [synthetic v1 files](../PartyKit/Tests/PartyBoxCoreTests/HistoryArchiveV1Tests.swift), launched that build, installed the new one in place and launched it. Both files compared byte for byte. The separate archive tests verify the decoded ordering, points and event wins. This exercise covers simulated host installation only.
- The normal retry at `f1eb5a2` preserved the original failed report. Both 116-test PartyNet configurations passed, including the forced-loss evidence check. The discovery stage found 23 PartySession cases. Both PartyKit runs and PartyFault passed. The Mac ran 85 host tests successfully, including `releaseBotsFillSafelyAndSendRealInputFrames`. Of 21 Mac UI tests, 20 passed. `testDiagnosticsExportFailureShowsLocalizedReason` found the button but timed out waiting for it to become hittable with app state 3 (background). The [existing activation notes](../ACTIVATION_FAILURE.md) describe a similar symptom. The exact cause remains open. The normal profile stopped at `macos-normal` with exit 65. The later loopback evidence check, simulated platforms and builds were blocked in that invocation. The unchanged diagnostics case passed on its own in 11.281 s. That invocation remained red.

### Follow-up verification on December 19

The first hosted Xcode 26.3 failure was in the navigation fixture introduced in [#103](https://github.com/hbmartin/PartyBox/pull/103). Several descendants failed on the same expression. Giving the closure an explicit result type and constructing the player separately preserved the fixture. All 203 PartyKit cases at that layer passed locally. A [hosted run on the restacked projection PR](https://github.com/hbmartin/PartyBox/actions/runs/50538124751) also passed the compiler check.

| First failure | Change and retest |
|---|---|
| ASan missed the coalesced acknowledgment, then the rename reconnect test exceeded 60 seconds. | [#112](https://github.com/hbmartin/PartyBox/pull/112) advances the stalled write deadline only after observing the second UDP frame. Both rename tests wait for the worker's scheduled sleep. The ping test advances a captured instant. All four focused cases passed under ASan. |
| TSan exposed a missing admission ID immediately after the client received its welcome. | [#109](https://github.com/hbmartin/PartyBox/pull/109) waits for the coordinator's roster or the new client's menu before checking identity. The full host bundle passed all 85 tests, including both match delivery variants and the Cup result across admissions. A filter that selected zero tests was discarded. |
| The watchdog fixture read a child startup message before the expected parent message. The earlier Mac diagnostics test had lost foreground activation. | [#116](https://github.com/hbmartin/PartyBox/pull/116) waits for the helper's process group and signal setup over a private pipe. The diagnostics test checks activation before clicking. All 17 watchdog tests and all 21 Mac UI cases passed. Production watchdog behavior, timeouts and application code are unchanged. |

The normal retry at `7c65a0d` passed all 26 stages, including forced loss, loopback input, the live controller through the fault rig, all 21 Mac UI tests, 20 tvOS UI tests, 37 iOS UI tests, and six Release builds. The only change between that run and `c24cb07` was the host admission test correction. The original failures are retained in separate local reports.

The first iOS sanitizer attempts encountered an app launch failure, a simulator boot failure and an unavailable destination. Both controller test plans passed sequentially on a new iPhone simulator using runtime build `24A5408d`. The standalone command allowed 180 seconds for Xcode destination discovery. No test deadline changed.

| Sanitizer | PartyNet | PartyKit | macOS host and UI | iOS controller and UI |
|---|---|---|---|---|
| Address | 116 | 215 | 85 + 1 | 42 + 1 |
| Thread | 116 | 215 | 85 + 1 | 42 + 1 |

Both `scripts/verify.sh asan` and `scripts/verify.sh tsan` subsequently exited 0 at `c24cb07` with the standard destinations and timeouts. The profiles ran one at a time. Each ran 460 tests across four stages. The Mac and simulated iOS test bundles linked the expected sanitizer libraries. Neither profile reported a sanitizer finding.

### Capacity and reconnect follow-ups

A local repeat of the hosted serial package command hit a 60-second limit in `arrivingHumanPreemptsABotWhenTheControllerCapacityIsFull`. Swift reported a send continuation that never resumed. The test had stopped the host to finish the membership stream before its clients could send their leave messages. [#101](https://github.com/hbmartin/PartyBox/pull/101) uses a command from the captain to delimit the commits while everyone is still connected. [#113](https://github.com/hbmartin/PartyBox/pull/113) applies the same ordering to mixed seats. Both capacity tests passed ten consecutive runs at #101. The local hosted commands then passed 50 PartyNet tests, all 215 PartyKit tests, 14 PartyFault tests, discovery of 23 session tests and the unsigned Mac test build.

Two passing Mac runs also logged a Swift continuation warning during captain reconnection. [#102](https://github.com/hbmartin/PartyBox/pull/102) now checks receipt of a fresh input frame from the returning client and verifies the new captain still holds the role before cleanup. The warning occurred near UDP cancellation. The underlying cause remains unconfirmed. Keep abrupt disconnect during the first write on the [transport investigation list](transport-baseline.md).

Only test fixtures changed after the successful full sanitizer profiles. The PartyNet sources and tests at `cc90aa8` passed all 116 cases in Debug, Release, ASan and TSan. Both Mac sanitizer plans passed again with 85 host tests and one UI test each. Neither the serial package rerun nor the final package and host reruns logged the continuation warning. The unchanged PartyKit and controller results above come from the full profiles. Check each draft's current GitHub head for hosted CI, as restacking starts new workflows.

A later full rerun at `f58824f` passed TSan. ASan passed both packages, then failed the Mac loopback progress assertion before the iOS stage. The [transport record](transport-baseline.md#stalled-writes-during-verification) describes the measurements and the controlled stalled-write test.

### Reproduction and remaining gates

To isolate the Mac failure, run the original UI case without changing the scheme, launch arguments or test timeout.

```sh
xcodebuild test -project PartyBox.xcodeproj -scheme PartyBox -testPlan PartyBox-Normal \
  -destination 'platform=macOS' \
  -only-testing:PartyBoxUITests/PartyBoxUITests/testDiagnosticsExportFailureShowsLocalizedReason
```

Run `scripts/verify.sh normal` on a development Mac. The artifact directory contains `stages.tsv`, raw logs, result bundles for stages that ran, and `first-failure.tsv` on failure. Reuse `PARTYBOX_ARTIFACT_DIR` for a related rerun to retain the first attempt and write the next report under `retry.*`. The normal profile checks for actual successful forced-loss, real loopback and live controller cases. A missing pass line fails that evidence check. Hosted package and host compilation jobs provide separate evidence.

The full soak profile remains outstanding. The eight-client runs in the [transport record](transport-baseline.md) cover the load scenarios separately. Keep the shipping default unchanged pending physical Apple TV and iPhone play, discovery, actual sleep and wake, motion, haptics, and an upgrade with personal histories. Use [manual QA](MANUAL_QA.md) and preserve the first failure when repeating any check.
