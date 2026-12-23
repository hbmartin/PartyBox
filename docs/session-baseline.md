# Party session characterization baseline

PR 01 of the [PartySession plan](partybox-implementation-plan.md) records behavior before any change of ownership. The reference is [main at 9a925f8](https://github.com/hbmartin/PartyBox/tree/9a925f8), which has the same source tree as the reviewed `acc491d`. No production behavior changes in this PR.

## What happens during a final save

The full host case starts two controllers and plays three distinct events. The captain wins all three. Both archive readers use fresh stores. The test pauses after the indicated write and before that record is published.

| Observation | Final match written | Cup written |
|---|---|---|
| Matches on disk / visible in host history | 3 / 2 | 3 / 3 |
| Cups on disk / visible in host history | 0 / 0 | 1 / 0 |
| Host phase | `playing` | `playing` |
| Current scene | Present | Absent |
| Cup received by the original peer | No | No |

The Cup write exposes a **temporary state to replace in PR 07**. The coordinator has released its scene and still reports `playing`. This test observes the model at a deliberately held checkpoint. It cannot establish what frame appeared on a physical display. When `finishing` lands, change only the expectations for phase and presentation, preserving the archive ordering and eligibility assertions.

On either restart path the three match IDs remain in event order, the one Cup links all three, and the standings show 24 and 18 points with 3 and 0 event wins. Recovery loads after the writes and returns to the lobby. The original controller can receive the Cup on a new admission only if the same party survived. An explicit restart preserves files and ends replay.

## Coverage of the interruption table

Host tests live in [PartyBoxTests](../PartyBoxTests/PartyBoxTests.swift). **Loopback** uses real PartyNet clients. **Poll** uses `waitUntil` and a real deadline even when the operation being tested has an explicit checkpoint. **Fixture** starts the debug scenario with no live host. The fixture `cup-final-match` starts on event three with an empty prior ledger, so its saved Cup links one match. The three-link assertions belong to the full host case above.

| Case | Tests and current observations | Dependencies |
|---|---|---|
| Ordinary and duplicate completion | `duplicateCupCompletionScoresTheMatchOnce` holds the first match write and issues a second finish. One match, one linked Cup and one event win. `cupReplayKeepsOnlyTheEightMostRecentDistinctCups` also supplies a conflicting champion for a duplicate Cup ID. The stored winner is shown, with no extra trophy or replay slot. | Fixture + poll for duplicate finish. Loopback + poll for duplicate ID. |
| Grace reconnect | `reconnectReplaysOnlyRecentMatchesFromTheSameAdmission` caps matches at eight. `missedCupResultReplayFollowsTheHostSessionLifecycle` covers same-admission match and Cup replay. [PartyNet clock tests](../PartyNet/Tests/PartyNetTests/PolicyClockTests.swift) check reconnect just before 15 seconds and expiry at the deadline. | Loopback + poll. PartyNet advances the grace clock manually. |
| Leave or expiry and new admission | `matchResultStaysWithOriginalAdmission` and `cupPointsAndFinalResultFollowTheControllerAcrossAdmissions` separate match entitlement from controller-owned Cup points and trophies. | Loopback + poll |
| Recycled slot or outsider | `recycledPlayerIDDoesNotAcquireThePreviousControllersMatchIdentity` covers the old seat. The outsider in `missedCupResultReplayFollowsTheHostSessionLifecycle` gets no results. | Loopback + poll |
| Automatic recovery | `cupSaveOverlappingRestartReplaysOnlyWithinTheSameHostSession` with both checkpoints and automatic recovery preserves the host instance. The returning participant gets the Cup only. | Loopback + poll + files |
| Explicit restart or stop | The same test with explicit restart rotates the host instance and produces no replay. `stoppedCoordinatorCannotBeRevivedBySuspendedMatchCompletion` and `stoppedCoordinatorCannotBeRevivedBySuspendedCupCompletion` guard the stopped screen. | Loopback + poll + files for restart. Fixture + poll for stop. |
| TV clear | `clearQueuedAtFinalMatchRunsAfterBothCupWrites` observes a linked Cup on disk before both archives clear. `queuedResultsOnlySendHistoryRetainedAfterAClear` crosses live and replay queues with no failure, failed match clear or failed Cup clear. Only retained IDs are sent. | Fixture + poll + files for ordering. Loopback + poll + files for delivery. |
| One write fails | `finalCupSurvivesOneFailedArchiveWrite` blocks each file in turn. The host shows the linked result and the correct warning. Only the other file persists. `skippedHistoryPublicationStillReportsFailedWrites` covers warnings after suppression. | Fixture or direct records + files, no polling |
| Quit | `applicationTerminationWaitsForFinalCupSave` waits at both checkpoints for the linked archives and a single reply. `applicationTerminationGateTimesOutHungShutdownAndRepliesOnce` exercises the deadline with a shortened timeout. | macOS, fixture + poll + files. Timeout test uses real time. |
| Phone clear and relaunch | [`controllerKeepsClearedMatchesAndCupsOutOfHistoryAfterRelaunch`](../PartyBox%20ControllerTests/PartyBox_ControllerTests.swift) suppresses previously cleared IDs and accepts an older, unseen pair. The two chronological replay tests also cover deduplication. | Temporary files and injected presentations. Relaunch starts discovery, without requiring a connected peer or polling. |

**Gaps to carry forward.** The tests above cover a failed write's visibility and retained IDs. They do not follow a memory-only trophy to a reconnecting phone. Add that receipt case in PR 04 and its adapter check in PR 07. The clear tests cover pending sends. They do not assert retraction once a send is in flight. PR 16 should mark that boundary explicitly. PR 17 should hold the phone writer open and demonstrate whether presentation and reset can progress. No existing test proves crash-atomic pairing of the files.

## Compatibility evidence

- [Archive v1 samples](../PartyKit/Tests/PartyBoxCoreTests/HistoryArchiveV1Tests.swift) contain fixed, synthetic `history-v1.json` and `cups-v1.json` content. The test reads them, checks controller identities, dates, ordering and standings, then writes independent files and compares parsed JSON. Key ordering and whitespace may differ.
- The 38 [game and spectator fixtures](../PartyKit/Tests/PartyGamesTests/Fixtures) and [host fallback](../PartyBoxTests/Fixtures/unavailable-screen.json) are the existing v5 layout baseline. `gameAndSpectatorScreensMatchCommittedJSON` and `oversizedNestedControllerLayoutFallsBackToASendableScreen` check them without regenerating them. The Git tree IDs at the reference commit are `7d5c78426c08311633af6db4d163852aef97eec1` and `d6ceeb8c231e2b9f6f17796671324c4ee2a28da3` for the two fixture directories, respectively.

## Counts and timings

Measured on 2026-12-19, Apple silicon, macOS 27.2.1, Xcode 27.3 (27C47), Swift 6.4.4. Each measurement comes from one local run. Durations are Swift Testing's suite totals excluding the build. A parameterized test counts once. Machine load and overlapping builds varied, so use these times only as a guide for reproducing the suite.

| Debug test bundle | Unmodified main | With PR 01 | First failing test |
|---|---:|---:|---|
| macOS `PartyBoxTests` | 74 in 9.489 s | 76 in 13.018 s | None |
| `PartyBoxCoreTests` | 37 in 1.001 s | 38 in 0.986 s | None |
| `PartyGamesTests` | 152 in 18.237 s | 152 in 21.732 s | None |

For comparison, `cupSaveOverlappingRestartReplaysOnlyWithinTheSameHostSession` ran four combinations in 1.058 s on main. `queuedResultsOnlySendHistoryRetainedAfterAClear` ran six combinations in 1.221 s. The two new one-sided write cases ran in 0.021 s combined. The queued-clear test took 0.052 s.

The standalone release run of `swift test --package-path PartyKit -c release` passed all 190 tests after the changes. The game tests took 13.921 s and the core tests took 1.858 s.

**Separate simulator checks.** The tvOS host bundle passed 72 tests in 12.462 s once the test process launched. Four host lifecycle and quit tests compile only on macOS. Both new host tests and all four restart combinations ran on each host platform. The iOS controller bundle passed 40 tests in 0.615 s, including both replay ordering tests and clear across relaunch. These runs selected the app test bundles only. UI automation and the live fault-rig smoke test were outside those runs.

### Where policy tests depend on infrastructure

The original host file had 65 `.connect(host:` call sites across 28 tests and 147 `try await waitUntil` sites across 39 tests. PR 01 adds zero connection sites and two waits in one test, both guarded by explicit state checks. The waits establish that the save is suspended and that the clear has actually entered the queue. The host polling helper checks every 20 ms with a default three-second limit. Counts are source sites, independent of how many times a loop or argument matrix runs.

The interruption table identifies the result tests to move to a headless suite. Outside those rows, use the following tests as examples when separating policy from adapter checks.

| Behavior | Current host tests | Dependency to isolate |
|---|---|---|
| Captain and voting | `captainAuthorizationCooldownsAndStrictMajorityReadiness`, `captainTransfersOnInterruptionAndPromotionSurvivesReconnect`, `loneCaptainRegainsControlAfterReconnect`, `rejectedFourthCupEventKeepsReadyVotes` | Loopback + poll even where timestamps are supplied |
| Display activity | `lobbyChangesRenewOnlyAnUnexpiredActiveDisplayGrace`, `controllerLobbyChangesRenewDisplayGraceOverLoopback` | Loopback + poll. `cancelledDisplayGraceTimerLeavesItsDeadlineIntact` polls without a phone. |
| Turn order and participant availability | `activeDepartureKeepsSurvivorEdgesAndNewMatchStartsNeutral`, `cupEventExcludesBotWithoutClientPlayerButKeepsItsStandings` | Loopback + poll |
| Scoring and ties | `cupForfeitsEarnZeroAndEligiblePlacementsAreCompacted`, `cupAwardsEqualPointsForSharedPlacements`, `drawnEventAndSplitWinsProduceTwoCupChampions` | Direct scoring, no sockets or sleeps |
| Delivery scheduling | `stalledRosterAndResultWritesOnlyDelayTheirOwnController`, `repeatedRostersLeaveRoomForTheGameLayout`, `queuedCuesDropExpiredAndExcessEffectsInOrder` | Keep real loopback + poll for transport progress even after policy moves |

## Verification record

Run `swift test --package-path PartyKit` for the SwiftPM baseline. For the host-only comparison, run `xcodebuild test -project PartyBox.xcodeproj -scheme PartyBox -testPlan PartyBox-Normal -destination 'platform=macOS' -only-testing:PartyBoxTests`. To reproduce the whole gate on a development Mac, use `scripts/verify.sh normal`. Keep the first stage failure and record separate retries. Leave `PARTYBOX_GOLDEN_OUTPUT_DIR` unset.

**First normal attempt** (`20261219T183940Z`). Simulator setup initially reported a CoreSimulator version mismatch. Xcode's setup completed, and both simulator selection and golden recording safety passed. The first assertion failure was in the unchanged PartyNet debug suite. The run was interrupted after two further tests exceeded their own limits and SwiftPM continued to hold the package build lock. Downstream stages did not run on that attempt.

| PartyNet test | First observation | Separate retry |
|---|---|---|
| [`stalledWelcomeDoesNotBlockAnotherControllerHandshake`](../PartyNet/Tests/PartyNetTests/LoopbackSessionTests.swift#L662) | The connected client was absent from `host.players` at the immediate assertion. The test failed after 0.054 s. | Passed alone in 0.106 s and on the normal retry in 0.087 s. |
| [`pingDeadlineTracksOldestUnansweredPing`](../PartyNet/Tests/PartyNetTests/TransportPolicyTests.swift#L15) | 60 s test limit exceeded | Same timeout on the normal retry. |
| [`reconnectDuringRenameIntervalClearsPendingAndAppliesNextRenameImmediately`](../PartyNet/Tests/PartyNetTests/PolicyClockTests.swift#L124) | 60 s test limit exceeded | Same timeout on the normal retry and with parallel execution disabled. |

**Normal retry** (`20261219T184756Z`). Simulator selection and golden recording safety passed. The first failing test was the ping deadline check. Both clock tests exceeded 60 seconds, and the PartyNet stage reached the existing 600-second deadline and exited with status 124. The full gate is red. PartyNet release, PartyKit, PartyFault, app tests and release builds were never reached by either full run. The measurements above come from separate invocations.

**Focused checks.** Run `swift test --package-path PartyNet --filter stalledWelcomeDoesNotBlockAnotherControllerHandshake` for the handshake case. A separate `--no-parallel` run filtering to the two timed-out tests stalled on the rename test until the diagnostic runner ended it after 140 seconds. The ping test never started in that serial run.

PartyNet, timeout values and verification scripts are unchanged. These observations do not establish a cause. Stage logs and result bundles stay in the ignored `.verification/` directory.
