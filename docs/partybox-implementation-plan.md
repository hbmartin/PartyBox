# PartyBox · Option B implementation plan

**Decision** — Put the rules of an entire party in a headless Swift library called `PartySession` in `PartyKit`. Move one decision at a time behind the existing host and phone interfaces. Prove the design first by interrupting the final save of a three-event Cup.

**Planning baseline** — [PR 01 characterization and measurements](session-baseline.md) · [source at acc491d](https://github.com/hbmartin/PartyBox/tree/acc491d) · [player-facing contracts](https://github.com/hbmartin/PartyBox/blob/acc491d/docs/REFERENCE.md). PR numbers below are planning IDs. Each card describes one independently reviewable change, including tests.

**Review status** — The [coverage map](session-coverage.md) links the draft stack, ownership changes, measured checks and outstanding gates. PR 22 took the deferral path. Local bots are opt-in for Debug builds. Checkboxes below preserve the original acceptance criteria.

## Delivery sequence

| Milestone | PRs | What becomes possible | Decision before continuing |
|---|---|---|---|
| [1. Finish a Cup safely](#1-finish-a-cup-safely) | 01–07 | Reproduce the hardest interruption in a synchronous test and run the same policy on the host. | **Stop and evaluate here.** Ship this slice independently if useful. |
| [2. Admit a player coherently](#2-admit-a-player-coherently) | 08–11 | First observation of a join includes the captain and legal actions. Menu rules and wake expiry are deterministic. | Verify rapid joins, replacements and wake on real hardware. |
| [3. Play a whole party headlessly](#3-play-a-whole-party-headlessly) | 12–15 | Drive join → selection → play → results → next game from values. Render both devices from that same state. | Run the pilot from an empty lobby with the temporary inputs removed. |
| [4. Isolate slow peers and disks](#4-isolate-slow-peers-and-disks) | 16–18 | A blocked phone affects its own connection only. Phone storage can lag behind controls. | Prove progress while writes are deliberately held. |
| [5. Make local bots optional, then default](#5-make-local-bots-optional-then-default) | 19–22 | Production fill can run in process. Debug and load clients still exercise the network. | Enable only after input parity and independent transport evidence. |
| [6. Close the migration](#6-close-the-migration) | 23–24 | Remove obsolete paths and show which failures belong to which layer. | Verify release behavior, ownership and coverage against PR 01. |

**What can run in parallel.** Start with PR 01. After PR 02, develop 03 → 04 and 05 → 06 independently, then integrate in 07. Merge changes to `HostCoordinator.swift` sequentially to limit conflicts. The phone work in 17 → 18 can start after 01. Transport instrumentation in 19 can start after 01 and must land before 22. After 09, local seat allocation in 20 can proceed independently of host navigation. Milestones 1–4 can ship with loopback bots.

**PR size.** Each card owns one review decision. If a switch also needs broad mechanical moves, land the moves first with unchanged behavior. Keep the switch, removal of the previous writer and its regression tests together. Defer general cleanup to 24.

## Target architecture and migration rules

| Decision | Owner after migration | Boundary |
|---|---|---|
| Who occupies each seat, whether a welcome committed, grace, socket replacement and failure | PartyNet | Ordered membership facts and commands stamped when accepted. One allocator for all eight seats. |
| Captain, readiness, navigation, wake policy, active players, Cup, results and eligibility | PartySession | One synchronous transition consumes a value and returns coherent state plus ordered work requests. |
| Scenes, OS lifecycle, timers, sound, I/O and runtime callbacks | Host application | A main-actor event queue commits state, publishes one revision and submits work before suspension. Immediate callbacks enqueue behind the current transition. |
| Retained records and persistence status | Host history writer | One intake order for load, batch, clear and drain. Return operation IDs, canonical records and independent archive outcomes. Replay holds bounded references. |
| Sending a view or result | One host worker per welcomed connection | Choose work for that recipient and recheck eligibility at dispatch. PartyNet retires failed connections. |
| Touch, motion, haptics, screens and personal archive | PartyPad | Consume v5 messages in order. Serialize local history separately from the client event loop. |
| Continuous gameplay | Existing game runtime | Sample validated human input and local bot intent at the game step. Only discrete actions, changes and outcomes enter the session. |

**Constraints for all PRs**

- Preserve offline TV/Mac authority, eight seats, all eight games, iPhone controls, Bonjour, TCP control, UDP input and TCP fallback. Preserve v5 including separate roster and layout messages, both v1 JSON archives and personal history. A coherent internal revision cannot make two v5 messages atomic on the wire.
- Supply time, seeds and IDs as inputs. Use elapsed time for deadlines and wall time for records. Keep live clocks, randomness, tasks, stores, sockets, SwiftUI, SpriteKit and input buffers out of transitions. No per-frame trip through the session queue.
- For each change, name the old writer and the new writer. Compare decisions on identical fixtures, switch once, then remove the superseded mutations. Temporary adapters translate values in one direction. Never issue two saves, sends, starts or scores to compare implementations.
- Keep fixes for newly uncovered bugs separately reviewable. Preserve the first failing trace. A retry, longer timeout or removed network test cannot establish that a cause was fixed.

### Identity and interruption contract

Use the existing IDs where their lifetimes match. Distinguish a player slot, controller, admission, connection, host run, party, match, archive record and operation in the type system. A seat number alone never proves ownership. Each callback carries only the identities needed to validate it. A receipt reports the outcome of previously requested work. Its operation ID orders archive changes, its party and admission determine replay, and its run and match determine whether a screen can change.

**The pilot fixture** has two controllers and three distinct games. The same player wins every event. Freeze the first two results, then inject the third outcome twice. Expect three ordered match IDs, one Cup referring to all three, points of 24 and 18, and event wins of 3 and 0. Hold the writer **after the final match write** and separately **after the Cup write**, before publication. At the first hold a fresh reader sees three matches and no Cup. At the second it sees both archives complete. Run restart and quit at each hold. For replay cases, the returning phone missed the result and the archives are retained unless specified.

| Interruption or event | TV and history after work settles | Eligible result for the returning phone |
|---|---|---|
| Ordinary finish or repeated finish | One final batch and one results screen. While pending, a frozen result remains visible. | Each eligible result once per connection. A later connection may receive it again. |
| Drop and return within the 15-second grace period, same admission | No second score or save. | Up to eight eligible matches for that admission and listed Cups within the party window. |
| Explicit leave or expired grace, same controller readmitted | Prior points stay with the listed controller. | Prior Cup if listed. No earlier match through the new admission. |
| Different controller gets the same slot | Original participants remain unchanged. | Neither result by virtue of the slot. |
| Automatic recovery while saving | New run and lobby, same party and host instance. Accepted work finishes before recovery load. | Listed Cup only on the new admission. Keep the latest eight distinct Cups for the party. |
| Explicit stop followed by fresh start | New party and host instance. Reload completed history without reviving the old scene. | Neither previous replay window survives. |
| TV clear queued behind finish | Finish both writes, then clear each archive independently. A failed clear retains that archive and its warning. | Suppress queued live and replay sends for successfully cleared records. An in-flight send cannot be recalled. |
| Append fails to persist or returns a duplicate | A memory-only insert remains visible with its own warning. A duplicate uses the retained canonical record. | A new memory-only result remains eligible. A duplicate creates no new delivery. |
| App quits during a write | Stop intake and drain accepted work within the existing ten-second termination budget. Reply once. | No promise of delivery on quit. |
| Phone clears history then relaunches | Host archives remain unchanged. | The phone suppresses previously cleared IDs and accepts genuinely unseen ones. |

A successful TCP write does not establish that a phone stored the record. The writer orders two file replacements. A process kill between them can still leave only the match on disk. Cross-process resume, crash-atomic paired storage, a durable event log, a protocol revision and new game rules are outside this plan.

## 1. Finish a Cup safely

### PR 01 · Characterize the current contracts

**Depends on** none. **Scope** tests and baseline only. Start in `PartyBoxTests/PartyBoxTests.swift`, `PartyBox ControllerTests/PartyBox_ControllerTests.swift` and `PartyKit/Tests`. Reuse the existing save checkpoints and isolated archive directories.

- [x] Map every row in the interruption table to an existing test or a named gap. Record today's observable behavior separately from proposed improvements such as a renderable finishing phase. No intentionally failing tests on main.
- [x] Exercise both save checkpoints, automatic and explicit restart, normal quit, duplicate completion, partial clear and write failure with fixed expected record relationships. Preserve real-file and loopback coverage.
- [x] Capture pre-change v1 archive samples, current layout fixtures, test discovery counts, timings and first failures by stage. Record which policy tests open sockets or wait on wall time. No production changes.

[PR 01 results](session-baseline.md#verification-record) include failures in the unchanged PartyNet suite. These checkmarks track characterization coverage. The full normal verification gate remains open.

### PR 02 · Add the headless package and scenario runner

**Depends on** 01. **Scope** `PartyKit/Package.swift`, new `PartySession` and `PartySessionTests`, host product linkage in `PartyBox.xcodeproj` and package test discovery. Define the shared request and receipt contracts needed by 03–06, including operation order, archive, record, outcome and lifetime IDs.

- [ ] A SwiftPM test runs a scripted sequence twice with identical IDs, times and seeds and gets the same ordered states and work requests. A failed comparison identifies the first mismatched step.
- [ ] The dependency graph permits `PartyBoxCore` and PartyNet value types. No dependency on `PartyGames`, `PartyGameRuntime` or either app. Map runtime outcomes to values at the boundary. Keep existing game APIs building.
- [ ] Debug and release PartyKit tests discover the suite. The tvOS package test invocation explicitly includes it alongside `PartyGamesTests`. Both host platforms build. The phone has no new session product dependency.

### PR 03 · Freeze the finish and score once

**Depends on** 02. **Scope** pure completion policy. Model the scoring in `HostCupDirector` using value types. Compare in tests until the switch in 07. Feed a match-start snapshot, the current Cup ledger, eligible participant identities, time and outcome into the transition. Leave production I/O in place.

- [ ] Reserve a match record ID on start and a Cup ID on Cup start. The first valid outcome enters `finishing` with immutable records and one batch request. A second outcome, old match or old run produces no additional score, request or rotation.
- [ ] Free Play yields only a match. An intermediate Cup event updates standings and links one match. The final event links all three in order and passes the 24/18 fixture.
- [ ] Compare against current scoring for the 8/6/5/4/3/2/1/0 scale, tied ranks, forfeits, solo practice, event-win tiebreaks and co-champions. A later name or slot change cannot rewrite the frozen participants.

### PR 04 · Decide what a history receipt can change

**Depends on** 03. **Scope** pure receipt handling, retained IDs and replay eligibility in `PartySession`. Drive the full pilot with a fake writer. Separate archive changes, run-owned screen transitions and party-owned replay.

- [ ] Run all host rows of the interruption table with supplied events and no sockets, filesystem, sleeps, polling or app launch. Check the exact ordered requests and recipients as well as final state.
- [ ] A late receipt can update retained history or report a failed write. Only the owning run and match can change the screen. A successful clear invalidates older queued work for its archive. Repeated or superseded receipts cannot restore cleared data.
- [ ] The ninth eligible match evicts the oldest for its admission. The ninth distinct Cup evicts the oldest in the party. Duplicates use the existing record, including a different stored winner, without consuming capacity or generating another send.
- [ ] Replacing a connection permits a new eligible replay. Restarting a drained worker on the same connection does not. An outsider gets no personal result.

### PR 05 · Serialize storage behind HostRecords

**Depends on** 02. **Scope** `PartyBox/HostRecords.swift` and isolated writer tests. Introduce synchronous acceptance and one consumer for load, finish batch, clear and drain using the existing `JSONRecordStore`. Keep old callers working through a temporary adapter.

- [ ] Enqueue a final batch, then a clear, reload and drain while each write is held in turn. Observe the order match → Cup → clear → reload → drain. No operation can enter between file writes, even across actor suspension.
- [ ] Receipts identify the operation, relevant records, archive and outcome. A duplicate resolves to the canonical value. Publish the match receipt before the Cup receipt, without releasing the queue to the next operation. Memory-only inserts, independent failures and successful later writes affect only the appropriate warning. Failures are observable even when publication is suppressed.
- [ ] Read old archives, append and reopen with the existing reader. Verify ordering, retained indexes, corrupt-file handling, one-sided clear failures and each checkpoint's on-disk contents. Use temporary directories.
- [ ] Only one queue owns production stores. Legacy callbacks are a translation of ordered progress for existing callers and have a removal point in 07.

### PR 06 · Give the host a single event queue and explicit lifetimes

**Depends on** 05. **Scope** main-actor driver, startup, stop, stream termination and macOS termination in `HostCoordinator` and `PartyBoxApp`. Retain the existing conservative restart on a lost bounded stream.

- [ ] State is committed before work runs. A synchronous callback during dispatch is consumed only after the current event's full list of requests has been submitted. No task launch can reorder writer acceptance.
- [ ] Automatic recovery rotates the run, drops admissions, resets scene, timers, delivery workers and readiness, and preserves the party and host instance. Explicit restart rotates both. Stale start, load, failure cleanup and duplicate stream-end callbacks cannot replace a successor.
- [ ] Stop cancels disposable work while accepted storage drains independently. A quit during startup or either save checkpoint replies once after drain or at the ten-second limit. Test the deadline with a controlled clock and the success path with real files.
- [ ] Keep `stopDuringStartCannotInstallAStaleHostConsumer` and `applicationTerminationWaitsForFinalCupSave` passing. Confirm teardown leaves no old host consumer.

### PR 07 · Switch production completion to PartySession

**Depends on** 04, 06. **Scope** replace `finishMatch`, its publication callbacks and duplicate replay decisions. Until PR 12, the existing start path supplies a single immutable snapshot and reserved IDs. Until PR 09, the host adapter supplies membership observations. The old flow reads the completion output. Keep the existing delivery workers until 16.

- [ ] Submit the batch in the accepting turn. The match receipt can release its eligible result. Only the final Cup receipt can reveal the trophy. Show the frozen result while pending, block another start and keep the visible match awake until the results grace period begins. No observable playing phase lacks a playable scene. No second scoring or replay path remains.
- [ ] On normal completion, advance turn order and difficulty once for eligible players. Route Free Play to game over, intermediate events to standings and the final event to the canonical Cup. A stale completion cannot change the recovered lobby.
- [ ] Run the real-file and loopback counterparts of the pilot, including `cupSaveOverlappingRestartReplaysOnlyWithinTheSameHostSession`, `duplicateCupCompletionScoresTheMatchOnce`, `queuedResultsOnlySendHistoryRetainedAfterAClear` and `skippedHistoryPublicationStillReportsFailedWrites`.
- [ ] Remove the callback bridge from 05. Compare expected and observed screen, archives and delivery IDs for both save checkpoints on macOS and tvOS host tests.

**Milestone decision.** Proceed if one deterministic trace explains the outcome of every host pilot case, the adapter tests agree and a replay-rule change touches only policy and its tests. If two sources still decide eligibility or a rule still needs a real socket, fix that boundary before migrating navigation. The earlier coordinator can continue to own the rest of the game at this point.

## 2. Admit a player coherently

### PR 08 · Publish committed membership facts from PartyNet

**Depends on** 07 for rollout. **Scope** additive internal host API in `PartyNet/Sources/PartyNet/Host/PartyHost.swift`. Preserve the existing consumer API until 09 and keep the wire untouched.

- [ ] One ordered stream carries commits and accepted commands. A commit includes revision, affected identities, resulting roster and any displacement. Cover welcome, same-roster connection replacement, drop, reconnect, expiry, leave and mark change.
- [ ] A failed welcome leaves no new member. Restore any reserved bot, mark and capacity. Grace reconnect keeps the admission and changes the connection. Expiry and a new welcome change the admission.
- [ ] A command captures controller, slot, admission and connection at receipt. A delayed consumer never needs to look up the old owner by slot. Test two replacements before consumption.
- [ ] Exercise the finite buffer and subscription close. A gap or overflow is detectable and terminates consumption once. Retain existing PartyNet identity, loopback, protocol and queue-bound tests.

### PR 09 · Commit roster, captain and readiness together

**Depends on** 08. **Scope** switch the host to one stream. Replace membership writes in `HostFlow` and the join and drop handlers. Bind the lobby's roster, count and captain to a single published revision immediately.

- [ ] The first observable one-human lobby includes that human as captain with Select authorized. A test drives Select on that observation without an extra poll. No concurrent legacy stream consumer remains.
- [ ] Preserve welcome order. Promote the next connected human on drop, keep the promotion after reconnect and return control to a lone returning captain. Bots cannot hold the role. Only real human membership or captain changes invalidate readiness for this reason.
- [ ] A command from an expired admission or replaced connection cannot control a recycled seat. Expiry clears that identity's transient state and forfeits its active participant once. A grace-period drop alone causes no forfeit.
- [ ] On an unrecoverable stream gap, recover once via 06. Discard old-run events and require new admissions. Re-run captain transfer, recycled-player and overlapping-save tests using the committed stream. Remove the membership bridge from 07.

### PR 10 · Move lobby, menu and readiness rules into the session

**Depends on** 09. **Scope** move `HostFlow.apply`, authorization, selection, lobby changes and ready votes. Emit a validated start request to the current game adapter until 12. PartyNet still commits mark assignments.

- [ ] Table-test remote, keyboard, captain, other human, bot and disconnected sources across every menu. Reject unauthorized actions. Check controller directions at 149/150 ms and decisions at 749/750 ms using supplied timestamps.
- [ ] Ready requires half the connected humans rounded down plus one, or zero for no humans. Count a connected captain once. Captain or local Free Play can start directly. Cup start and advance require readiness. A valid non-captain Select toggles readiness and can trigger exactly one start.
- [ ] Effective game and Cup selection changes reset votes. Requesting a fourth Cup game keeps all three selections and votes. Preserve `captainAuthorizationCooldownsAndStrictMajorityReadiness` and `rejectedFourthCupEventKeepsReadyVotes`.
- [ ] Only connected lobby humans can request their mark. Only the captain can change lobby fill when allowed. Clamp to 0–7 bots and remaining capacity. A positive configured debug count overrides fill. History deletion requires local confirmation and uses 05.

### PR 11 · Separate wake policy from the tvOS timer

**Depends on** 10. **Scope** extract the wake decision from `HostCoordinator`. Keep the timer and OS idle setting in the app. Use accepted actions and committed changes from 10.

- [ ] Hidden means off. Visible play and pending completion stay awake. Entering results starts one 300-second grace period. Inactive preserves unexpired grace without extending it. Returning to play clears it.
- [ ] During active, unexpired grace an accepted menu action at a boundary renews the deadline. A mark or fill change renews only on an effective change. Duplicates, rejected input, expiry and inactivity cannot renew.
- [ ] Simulate an early wake, cancellation, renewal, stop and stale timer. Only the current deadline can expire. Verify the OS setting on a physical Apple TV through visibility, play and actual grace expiry before signing off the milestone.

## 3. Play a whole party headlessly

### PR 12 · Own match starts, turn order and Cup progression

**Depends on** 10. **Scope** replace the temporary start snapshot with a session-owned start decision. Move the remaining Cup ledger, selection and rotation rules out of `HostCupDirector` and the coordinator. Keep scene construction in the existing host adapter.

- [ ] Free Play honors each game's minimum and maximum, welcome and bench order, winner-stays rotation, four Pong edges and neutral starts. Exclude unavailable bots. Preserve surviving edge assignments after a departure.
- [ ] A Cup requires three distinct eligible games. A failed first start leaves no active Cup. A failed next start preserves the event index, points and linked records. Successful starts capture participants, admissions, IDs, seed and applicable modifier once.
- [ ] A returning controller keeps its points across admissions. A new entrant starts at the minimum existing points with zero wins. Missing players retain standings. A missing bot cannot play that event. Exit from Cup results returns to the Cup menu item.
- [ ] Run the pilot from an empty lobby through three start requests and simulated runtime outcomes. Remove the start bridge in 07. Keep `failedCupEventStartDoesNotAdvanceTheEventIndex` and `cupEventExcludesBotWithoutClientPlayerButKeepsItsStandings` green.

### PR 13 · Isolate the running game and its callbacks

**Depends on** 12. **Scope** one host adapter owns the live `PartyGameSession`, scene and game event batches. Translate requests and callbacks using a run and match identity. Provide a fake adapter for tests.

- [ ] Attach the correct scene exactly once before exposing playable controls. A superseded start, delayed game event or stale forfeit cannot affect a later match. If a start is cancelled before attachment, the prior screen remains usable and the Cup does not advance.
- [ ] Preserve the order of events within and across batches. Stop accepting gameplay for a completed match. Teardown detaches the old scene and clears its callbacks and pending cues. Verify with synchronous completion and completion during stop.
- [ ] Starting the next match resets held input. Existing seeded game simulations and all eight game launches pass. With eight active controllers, continuous frames never enter the session queue or trigger a per-frame UI publication.

### PR 14 · Move role, voting and reaction decisions

**Depends on** 13. **Scope** move game-command authorization and spectator policy into `PartySession`. Let adapters execute authorized actions, audio, haptics, device cues and expiry timers.

- [ ] A game action requires the correct participant, current game, schema and active role. Connected spectators and eliminated players have spectator actions only. A recycled slot receives no private event or inherited vote.
- [ ] Accept only supported reactions at most once per second per sender. Retain at most 12 bursts and expire each after 1.8 seconds. Old timer callbacks cannot remove new bursts.
- [ ] Test 250 ms vote throttling, duplicate suppression, expiry of a departed voter's contribution, seeded ties and modifier availability at the next start. A Cup never inherits a Free Play modifier.
- [ ] Keep mixed-match bot difficulty changes bounded to one step. Clear the display when leaving results. Verify that game events target the intended current recipients.

### PR 15 · Render TV and phone views from the same state

**Depends on** 11, 14. **Scope** complete the switch in `PartyBox/ContentView.swift`, host layout builders and debug scenario setup. Combine session facts with a captured, match-tagged value from the game where a layout needs game-specific information.

- [ ] No view or layout builder reaches into `host.players` or joins a fresh transport lookup with older session state. TV, captain controls, player roles and spectator screens agree for each captured revision.
- [ ] Retain the 38 game layout fixtures and host unavailable-screen fixture. Test private per-recipient fields, unknown screens, proper captain fallback for oversized payloads and the 65,536-byte boundary. Do not regenerate golden files to hide a mismatch.
- [ ] Debug `--scenario` and `--freeze-scenario` use explicit fixture states without networking, production writes or direct mutation of retired fields. Smoke-test lobby, playing, history, standings, final Cup and unavailable screens.
- [ ] Run a complete headless party from welcome through replay and stop. Compare its visible states and recipient decisions to a real app path on both host platforms. Preserve the separate v5 roster and layout messages.

## 4. Isolate slow peers and disks

### PR 16 · Extract the per-connection delivery worker

**Depends on** 15. **Scope** move scheduling and sending out of `HostCoordinator`. Consume immutable projections and eligible result references. Keep replay decisions in 04 and transport failure handling in PartyNet.

- [ ] Hold one connection's write. Another phone still gets controls and results, and the host processes input. At most one application write is active per connection. Late cleanup cannot remove the replacement worker.
- [ ] Preserve FIFO live results, then alternate pending roster and layout fairly, then send unexpired cues, then replay. Coalesce each kind of state to the latest. Hold at most eight pending cues and discard at 250 ms. A roster flood cannot starve layout.
- [ ] Immediately before sending, check recipient ownership, retention and entitlement. Cover drawn matches, listed Cup participants, partial clears, replacement and a drained worker restarting. No stale or duplicate queued result escapes.
- [ ] A terminal failure ends the worker. No application retry loop. A new welcome rebuilds pending state. Keep `stalledRosterAndResultWritesOnlyDelayTheirOwnController`, `repeatedRostersLeaveRoomForTheGameLayout` and `queuedCuesDropExpiredAndExcessEffectsInOrder` on real transport.

### PR 17 · Take personal history off the phone's event loop

**Depends on** 01. **Scope** phone-only ordered history intake in `PartyBox Controller/ControllerCoordinator.swift`. Serialize loads, inserts and clears with phone-specific remembered IDs. Keep accepted work independent of session resets.

- [ ] Hold a match or Cup write open, then deliver a layout and a session reset. Both take effect before releasing the write. The accepted result eventually appears exactly once. A stopped startup load cannot reinstall stale state.
- [ ] Out-of-order live and replayed results are newest-first and deduplicated by ID. A queued clear follows earlier inserts. After relaunch, cleared IDs stay hidden and previously unseen results remain eligible.
- [ ] Exercise successful, memory-only and failed operations independently for both archives. A successful match write cannot hide a Cup warning or vice versa. Keep `controllerKeepsClearedMatchesAndCupsOutOfHistoryAfterRelaunch` and the real archive tests.

### PR 18 · Separate PartyPad presentation and input lifetimes

**Depends on** 17. **Scope** leave the controller coordinator responsible for routing connection and lifecycle events. Give presentation, input and motion, and device effects explicit reset behavior. No changes to gesture design or protocol.

- [ ] A passive refresh preserves touch. A game or session change neutralizes departing controls and clears stale presentation. Late events from a previous connection cannot overwrite the current layout.
- [ ] Session reset preserves view-owned motion settings and retry backoff. Full stop releases them. Calibration and persisted identity survive relaunch. Losing motion clears only motion-owned input.
- [ ] Haptics and screen effects remain independently configurable. Run `passiveLayoutRefreshDoesNotNeutralizeTouchInput`, `sessionResetKeepsPresentedMotionSettingsOwnedByTheView` and the iOS fault-rig UI path with a configured live host. A skipped live test does not establish integration.

## 5. Make local bots optional, then default

### PR 19 · Preserve evidence about transport stalls

**Depends on** 01. **Scope** test-only counters and repeatable experiments around the existing loopback provider and PartyNet. Land this early to collect a comparison while the rest of the work proceeds.

- [ ] Report per active seat and welcomed connection whether a decision was produced, a send loop ran, a send was attempted and completed, a frame was accepted and the game sampled it. Distinguish a benched seat from a stalled seat. No player names or addresses in shared traces.
- [ ] Compare repeated host creation and teardown with repeated matches on one long-lived host using the same player count, seeds and observation window. Record the first stalled stage, related transport errors, teardown completion and any crash trace.
- [ ] Keep a separate status for each reported signature from [PR 88](https://github.com/hbmartin/PartyBox/pull/88) and the later soak logs. Zero sends, a Network.framework fatal error, captain timeout and an unfinished soak remain open until independently explained. An address-in-use log alone proves no cause.

### PR 20 · Admit a local participant through the existing allocator

**Depends on** 09. **Scope** add an internal local-seat source to PartyNet. Exercise it by injection only. Production still uses loopback bots.

- [ ] Local and remote participants share eight slots, mark allocation, naming, displacement and human priority. A failed human welcome restores the exact prior bot and mark. A successful replacement emits one coherent commit.
- [ ] A local bot has a stable participant identity and explicit local ownership. No fake client, network token, socket, connection worker or phone replay is created. Remote protocol behavior is unchanged.
- [ ] Verify fill, trim, stop and replacement with mixed rosters, including a full lobby. Assert no duplicate mark, seat, vote or captain and no stale local admission after teardown. Retain the original loopback admission tests.

### PR 21 · Sample local bot decisions alongside human frames

**Depends on** 14, 20. **Scope** a selectable in-process provider behind `HostBotDirector` and the game input boundary. Cover both `ArcadeInputSampler` and `PongScene`. Keep the default unchanged.

- [ ] Feed identical scripted ticks, participants, seeds, difficulties and input sequences through the reference and local paths. Compare sampled axes, button edges, ordered human turns, intro handling, first neutral frame and resulting seeded outcomes for all eight games.
- [ ] Pong samples the intended paddle axis directly. A held primary button creates one rising edge in Arcade. Releasing and pressing again creates another. Changing a seat owner or match discards held state and buffered input from the old owner.
- [ ] Exercise adaptive difficulty, bench rotation, unavailable bots, a human replacing a bot and a Cup spanning roster changes. No frame arrives via the session event queue. Retain `ArcadeTestSupport.playOut` as a deterministic reference.
- [ ] For live loopback comparisons, measure decision and sample progress and match completion under the same conditions. Exact wall-clock packet arrival and final scores may differ on a real network. Investigate mismatches in the controlled replay before enabling the provider.

### PR 22 · Switch production lobby fill to local bots

**Depends on** 16, 19, 21. **Scope** provider selection, explicit loopback test setup and documentation. This PR should be small enough to revert alone.

- [ ] A normal host with lobby fill starts no bot clients or bot sockets. One human plus seven local bots can play, finish and rotate. A later human gets priority at the next permitted roster change. Removing bots and restarting leave no input producer behind.
- [ ] Debug `--bot-count` retains the documented loopback path up to eight. Explicitly run `releaseBotsFillSafelyAndSendRealInputFrames` or its renamed equivalent with loopback injection. Retain the reconnect, delayed welcome and bot-retirement races.
- [ ] Compare the results of 19 before and after. Run eight actual clients at 60 Hz through stable UDP, forced fallback, restored UDP and seeded impairment. Verify TCP cut and host restart too. A local-only pass cannot clear a transport failure.
- [ ] Record mixed human/bot play on an Apple TV and Mac. If parity or transport evidence is insufficient, leave the local provider opt-in and ship the earlier milestones independently.

## 6. Close the migration

### PR 23 · Make verification failures attributable

**Depends on** 02, 19. **Scope** CI path filters, stage reporting and test discovery in `.github/workflows/party-net-tests.yml` and `scripts/verify.sh`. This can land before the default bot switch. Preserve existing normal, sanitizer, soak and stop-hook requirements.

- [ ] App-only, package, test and relevant verification-script edits trigger the appropriate checks. CI explicitly reports session test discovery. Hosted package checks and on-device or development-Mac integration results are labeled separately.
- [ ] Each stage identifies the command, revision, exit reason and artifact path. Retain the first failure across a rerun, report blocked or skipped stages and preserve a failing overall exit status. Rehearse a failing test and a timeout.
- [ ] Confirm the current watchdog tests still exercise exit, signal, deadline and cleanup behavior. Keep watchdog redesign and any move of the full local verification requirement to CI in separate decisions.
- [ ] Show that the forced-loss, live controller and loopback tests actually ran in the appropriate environment. A package-only run cannot count as full platform validation.

### PR 24 · Remove migration scaffolding and publish the coverage map

**Depends on** 16, 18, 23 and a recorded decision on 22. **Scope** delete remaining temporary adapters, stale test hooks and duplicated policy assertions. Update `docs/REFERENCE.md` and `docs/MANUAL_QA.md` with ownership, interruption cases, provider selection and reproduction steps.

- [ ] Audit each row of the ownership table. No retired callback chain, mutable mirror, secondary roster subscription or legacy rule path remains. Retain the debug loopback implementation and any public compatibility API with an actual consumer.
- [ ] For each removed policy test, point to its deterministic replacement and retain an integration test for every real adapter risk. Compare the PR 01 inventory, elapsed time, socket-dependent policy cases and first-failure stages. Explain regressions. No blanket deletion of the old host test suite.
- [ ] Demonstrate a change to a replay rule in a disposable review diff or walk through the exact files it would touch. The intentional change belongs in session policy and its tests. No change should be necessary in views, socket teardown, persistence format or the watchdog.
- [ ] Attach final verification results, hardware notes, unresolved failures and chosen bot default. Confirm a clean install and an upgrade using existing archives. If the switch was deferred, document the active provider and retain its tested fallback.

## Verification and rollback

Use the smallest checks that exercise a change during development. Preserve the existing full verification gate for applicable changes. These are proposed acceptance checks for future PRs.

| Evidence | Where to run | What it establishes |
|---|---|---|
| Session policy | `swift test --package-path PartyKit --filter PartySessionTests` after 02, plus the full PartyKit debug and release suites | Deterministic transitions, fixture equality, order of work, simulated time and identity boundaries. |
| Transport contract | `swift test --package-path PartyNet --no-parallel` on a suitable Mac, including identity, loopback, integration, policy-clock and UDP queue tests | Admission, grace, rollback, replacement, bounded delivery and real disconnect behavior. Hosted package CI runs only `ControlledTransportTests` from `NetworkIntegrationTests`. |
| Host and controller | `scripts/verify.sh normal` on a development Mac with the required SDKs and runtimes | Native host tests, tvOS package tests, controller tests with the fault rig, UI paths, package suites and release builds. Check that `testLiveConnectionThroughFaultRig` ran with `PARTYBOX_FAULT_HOST`. |
| Concurrency and endurance | `scripts/verify.sh asan`, `scripts/verify.sh tsan` and `scripts/verify.sh soak` | Run affected paths after lifecycle, delivery and provider changes. Use full defaults before release. Keep crash evidence, fault metrics and stalled-stage logs. |
| Hardware | [Manual QA runbook](https://github.com/hbmartin/PartyBox/blob/acc491d/docs/MANUAL_QA.md) with physical Apple TV and iPhones | Discovery, join, visibility, actual wake expiry, touch, motion, haptics, sound, human displacement, missed-result recovery and personal clear after relaunch. |

**Review packet for every PR.** Include the behavior moved, the owner removed, a failing-before or characterization case, the new assertion, applicable run results and the rollback action. For a cutover, show one exact event trace and its observable output. Record any skipped check with its reason. Keep branch names under `codex/` and use draft PRs during implementation.

**When a check fails.** Reproduce with the same seed, identities, checkpoint and platform. Compare to the baseline to distinguish a new regression from a reported existing failure. Block the affected switch on unexplained loss, misdelivery, duplicate scoring, broken termination or a new crash. Independent work can proceed. Fix unrelated issues in their own PRs.

**Rollback boundaries.** Work backwards through the affected dependencies. Revert consumers before removing an interface they use. Keep preparatory PRs that still work. At 07 the earlier coordinator can use the 05 writer adapter again. At 09 the old consumer can use the earlier event surface. At 16 restore the prior scheduler. At 17 restore inline phone writes. At 22 change only the provider default. Roll back between party sessions, preserve both v1 archives and verify they reopen in the prior build. The unchanged formats avoid a reverse data migration.

**First review.** Start with PR 01's interruption table and test inventory. At PR 07, review the held-save trace and real recovery evidence before committing to the remainder of the host migration.
