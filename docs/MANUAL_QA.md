# PartyBox Manual QA

This runbook covers hands-on validation of PartyBox on a physical Apple TV with one or more physical
iPhones running PartyPad. It complements the automated suites in `scripts/verify.sh`; it focuses on
hardware, local-network discovery, permissions, lifecycle events, presentation on a television, and
multi-device behavior that simulators cannot reproduce faithfully.

## Goals

- Prove that a fresh Apple TV and iPhone can discover, join, play, disconnect, and recover on a real LAN.
- Exercise every game with real touch, motion, haptic, remote, audio, and television output.
- Verify the eight-controller limit, player identity, captain behavior, Party Cup progression, and history.
- Capture enough evidence to reproduce failures without recording player names or network addresses in
  shared bug reports.

## Test record

Copy this table into the test report before each session.

| Field | Value |
|---|---|
| Date and tester | |
| Git commit | |
| Configuration | Debug / Release |
| Xcode version | |
| Apple TV model, name, and tvOS | |
| Apple TV connection | Ethernet / Wi-Fi, band if known |
| iPhone models and iOS versions | |
| PartyBox build/version | |
| PartyPad build/version | |
| Router or access point | |
| Network notes | Main/guest SSID, VPN, mesh, VLAN, unusual settings |

Useful build-record commands:

```bash
git rev-parse --short HEAD
xcodebuild -version
xcrun devicectl list devices
```

## Required equipment

Minimum smoke-test setup:

- One Apple TV running tvOS 26 or later.
- One iPhone running iOS 27.0 or later.
- One Mac signed into the development team in Xcode, with the iOS 27.0 SDK or later installed.
- A LAN shared by the Mac, Apple TV, and iPhone, with client isolation disabled.

Recommended regression setup:

- Four iPhones for the classic Four-Way Pong arena.
- Eight iPhones for full-room coverage.
- A ninth iPhone for capacity rejection.
- Both Ethernet and Wi-Fi availability for the Apple TV.
- At least two iPhone models or screen sizes.

## Preconditions

1. Build both apps from the same commit. Do not mix an old TestFlight controller with a newer host.
2. Pair the Apple TV with Xcode and enable Developer Mode on the Apple TV.
3. Select the `PartyBox` scheme and the physical Apple TV destination, then build and run.
4. Install PartyPad from the `PartyBox Controller` scheme or TestFlight on each iPhone.
5. Confirm that all devices are on the same real LAN. PartyBox deliberately does not use AWDL as a
   fallback.
6. Unless a test says otherwise, start with Local Network access enabled for both apps, no VPN on the
   phones, and no debug `--scenario` argument.
7. Confirm that the TV lobby says `Ready for controllers` before starting controller tests.

For a release-candidate pass, use a Release host and the exact controller build intended for testers.
Use Debug builds for diagnostics, deterministic seeds, bots, or direct-address testing.
For macOS exception reporting, use a local Release build with a configured Sentry
DSN. An uncaught AppKit exception terminates the app and is reported on relaunch.

## Evidence and diagnostics

For every failure, record:

- Test ID and exact step.
- Expected and actual behavior.
- The host and controller build identifiers.
- Device and OS versions.
- Whether the Apple TV was on Ethernet or Wi-Fi.
- A screenshot or short recording when the problem is visual.
- Relevant Xcode or Console logs with timestamps.
- Whether the issue reproduces after a clean app relaunch.

The host transport logs under the OSLog subsystem `PartyNet`. With Xcode attached, use the debug
console. Otherwise, select the paired Apple TV in Console.app and filter for `PartyNet`.

From a Mac on the same LAN, verify Bonjour independently with:

```bash
dns-sd -B _partybox._tcp local.
```

For a paired device, `xcrun devicectl device capture screenshot` can save the Apple TV display as a PNG.
Use a filename containing the test ID and timestamp. Redact personal names, IP addresses, and device
identifiers before sharing evidence outside the test team.

## Fifteen-minute smoke pass

Stop and file a blocker if any step fails.

| ID | Action | Expected result |
|---|---|---|
| SMOKE-01 | Cold-launch PartyBox on the Apple TV. | The lobby appears with eight open slots and `Ready for controllers`. No layout is clipped at the television edges. |
| SMOKE-02 | Cold-launch PartyPad on one iPhone and allow Local Network access if asked. | The Apple TV host appears within four seconds as `READY TO JOIN`. |
| SMOKE-03 | Enter a player name and tap the host while the keyboard is open. | PartyPad reaches `YOU'RE IN` with that name. TV slot P1 shows the same name and `CAPTAIN`. |
| SMOKE-04 | Open the game menu from the captain phone. | The TV shows eight games, Party Cup, and History & Leaderboard. The phone changes to menu controls. |
| SMOKE-05 | Start Snake Pit and complete one round with default swipes, then repeat with Arrows. | Input is responsive, score/state agree on TV and phone, and the latency badge remains green under normal LAN conditions. |
| SMOKE-06 | Send the phone to the background for about five seconds, then return. | The TV briefly shows `RECONNECTING…`; the phone returns to the same player number, color, and layout. |
| SMOKE-07 | Finish the match and choose the game menu. | Results are correct, controls still work, and the game menu returns without restarting either app. |
| SMOKE-08 | Quit and relaunch PartyBox. | PartyPad returns to the host picker instead of silently joining the new host session. The relaunched host reappears. |

## Full regression

### Host installation and lobby

- [ ] **HOST-01 — First installation:** Install PartyBox from Xcode onto an Apple TV that does not have
  the current build. The build signs, installs, and launches without manual file transfer.
- [ ] **HOST-02 — Local Network allowed:** On first launch, allow Local Network access. The lobby reaches
  `Ready for controllers`, and `_partybox._tcp` is visible with `dns-sd`.
- [ ] **HOST-03 — Cold launch:** Force-quit and relaunch the app. The lobby appears without stale players,
  stale scores, or a stale connection warning.
- [ ] **HOST-04 — Host name:** Confirm the advertised row on PartyPad matches the TV badge. Renaming the
  Apple TV and relaunching PartyBox should produce a correspondingly updated host name.
- [ ] **HOST-05 — Remote focus:** Using only the Siri Remote, traverse every item in the game menu,
  Party Cup picker, history screen, results screen, and any settings shown on the host. Focus must remain
  visible and must not become trapped.
- [ ] **HOST-06 — Remote actions:** Verify direction, Select, and Menu/Back. A single physical action must
  not cause duplicate navigation or skip multiple items.
- [ ] **HOST-07 — Television safe area:** Inspect all screens at the television's normal picture mode.
  Text, focus rings, scores, lives, and controls must remain inside the visible area.
- [ ] **HOST-08 — Sleep and wake:** Put the Apple TV to sleep with the app active, wake it, and return to
  PartyBox. The app must either recover the session clearly or return to a usable lobby; it must not hang.
- [ ] **HOST-09 — Relaunch after update:** Install a newer build over the existing app. It launches, can
  host a session, and retains only data designed to persist.

### Discovery and permissions

- [ ] **DISC-01 — Normal discovery:** With both devices on the same LAN, the host appears on PartyPad
  within four seconds and is enabled as `READY TO JOIN`.
- [ ] **DISC-02 — Multiple hosts:** If a second PartyBox host is available, both appear as distinct rows,
  and selecting one never connects to the other.
- [ ] **DISC-03 — Host starts late:** Open PartyPad first, then launch PartyBox. The host appears without
  force-quitting PartyPad.
- [ ] **DISC-04 — Host stops:** While the picker is visible, quit PartyBox. Its row disappears or becomes
  unavailable promptly without leaving an indefinitely joinable stale entry.
- [ ] **DISC-05 — Controller permission denied:** On a clean install or reset test device, deny PartyPad's
  Local Network prompt. Confirm the actionable denial/no-host UI and `OPEN SETTINGS` path. Re-enable the
  permission, relaunch, and verify discovery recovers.
- [ ] **DISC-06 — Host permission denied:** Deny PartyBox's Local Network permission on a resettable test
  Apple TV. Confirm the host reports a useful startup failure rather than pretending to be ready. Restore
  permission and verify recovery after relaunch.
- [ ] **DISC-07 — Incompatible protocol:** Run intentionally mismatched debug builds. The controller row
  is orange, disabled, and labelled `INCOMPATIBLE VERSION`; it must not attempt a partial connection.
- [ ] **DISC-08 — Guest or isolated network:** On a controlled test network, enable client isolation or
  place one device on a guest SSID. Discovery should fail cleanly and recover when both return to the same
  non-isolated LAN.
- [ ] **DISC-09 — Ethernet/Wi-Fi bridge:** Put the Apple TV on Ethernet and the phone on Wi-Fi. Discovery,
  join, and play must work when both sides are on the same routed subnet.
- [ ] **DISC-10 — VPN:** Enable a phone VPN that captures LAN traffic, observe clean failure, then disable
  it. PartyPad should discover the host again without reinstalling either app.

### Joining, roster, and identity

- [ ] **JOIN-01 — First player:** The first phone receives P1, a unique color/mark, and the captain crown.
  The TV and every connected phone show the same roster.
- [ ] **JOIN-02 — Rename before rejoining:** In a two-phone lobby with no bots, tap **×** in the
  top-right corner of the captain’s screen. Verify that its seat shows `OPEN` and the other phone
  becomes captain. Edit the name in the picker and rejoin. The TV and both phones display the new name.
- [ ] **JOIN-03 — Blank name:** Clear the name in the picker and join. PartyPad and the TV show
  `Player`.
- [ ] **JOIN-04 — Sequential joins:** Start a fresh lobby with one phone connected and no bots.
  Join phones two through eight. Seat numbers follow join order, and colors/marks remain distinguishable.
- [ ] **JOIN-05 — Full-room rejection:** Attempt to join a ninth phone. It receives `CAN'T JOIN` and
  `This host already has 8 controllers.` Existing players remain unaffected.
- [ ] **JOIN-06 — Player loses connection:** Interrupt one phone’s network connection. Keep that phone
  offline until its seat shows `OPEN` after the 15-second grace period and another controller takes it.
- [ ] **JOIN-07 — Captain loses connection:** With another player connected in the lobby, interrupt the
  captain’s network connection. Keep that phone offline until the other player becomes captain and opens
  the game menu.
- [ ] **JOIN-08 — Persistent identity:** Force-quit and relaunch PartyPad, then reconnect within the host's
  grace period. It returns to the same seat and color.
- [ ] **JOIN-09 — Same-identity replacement:** Launch a second debug controller with the same explicit
  controller UUID. The newer connection replaces the old one, and the old phone sees the documented
  replacement message.
- [ ] **JOIN-10 — Saved name:** Save a name with **Save** or the keyboard’s **Done** key. Relaunch
  PartyPad and verify the saved name remains populated in the picker.

### Shared navigation and ready checks

- [ ] **NAV-01 — Captain opens menu:** Only the captain gets shared navigation authority. Opening the
  menu updates the TV and every phone to the matching layout.
- [ ] **NAV-02 — Phone navigation:** Navigate through every menu entry using PartyPad's direction,
  Select, and Back controls. The host moves once per press and preserves visible focus.
- [ ] **NAV-03 — Non-captain input:** A non-captain phone readies up where appropriate and cannot
  unexpectedly hijack shared menu navigation.
- [ ] **NAV-04 — Mixed input sources:** Alternate Siri Remote and captain-phone navigation. Focus and
  selection remain synchronized without double activation.
- [ ] **NAV-05 — Ready cancellation:** Toggle ready state, back out, and re-enter where the UI permits.
  In Free Play, no number of ready phones starts a match; the captain or the TV does.
- [ ] **NAV-06 — Rapid input:** Send quick direction and Select presses from the remote and phone. The UI
  remains deterministic and does not select an unintended game.
- [ ] **NAV-07 — Guest ready while the captain chooses:** With two phones, finish a Free Play match. Tap
  READY on the guest phone from the results screen, and again after the captain opens the game menu.
  Nothing starts, and the guest phone says the captain starts. Moving to another game clears the ready
  mark, and only the captain or the TV starts it. Repeat in Party Cup setup with three games picked:
  the guest’s READY starts the Cup only while the captain is on START PARTY CUP. If the guest was ready
  before the captain got there, their phone says the captain can start, and the captain’s SELECT starts it.
  Check that Free Play shows the count alone and Cup shows the required count separately.
  Cancel immediately after READY and confirm both screens update. Check that the count disappears
  on the Cup and History menu entries, incomplete lineups, saving results and the final Cup screen.
- [ ] **NAV-08 — Captain handoff:** With updated phones and host, disconnect the captain while the
  next guest taps READY or CANCEL READY. Neither tap starts Free Play. The newly promoted captain
  can still start with SELECT once the captain controls appear.

### Game coverage

Run every row first with touch controls. Repeat the applicable motion rows after enabling and calibrating
motion in PartyPad settings.

| ID | Game and setup | Checks |
|---|---|---|
| GAME-01 | Four-Way Pong, one player | A practice match starts; bottom paddle follows touch; rally count increments; result is `PRACTICE COMPLETE`. |
| GAME-02 | Four-Way Pong, two to four players | Join order maps to bottom, top, left, and right. Every paddle follows its own phone. Lives start at three, decrement correctly, and elimination/winner results agree everywhere. |
| GAME-03 | Four-Way Pong, five to eight players | Four players start on the edges with two lives; phones five to eight show `ON DECK #n` in queue order. A knocked-out edge is recolored and relabelled for the next bench player, whose phone switches to that paddle. The match ends only when the bench is empty and one paddle remains. |
| GAME-04 | Snake Pit | Default swipes and optional arrow taps both turn reliably, including an L-shaped stroke producing two turns. Trails persist; crashes, respawn ghosting, and three lives agree on TV and phones; speed visibly increases at 15, 30, and 45 seconds. |
| GAME-05 | Last Light | Drag, swipe, or motion movement is responsive and speed-capped (no teleporting). Rain, sweepers (from 15s), and seekers (from 30s) are telegraphed before they can hit. The final winner is correct. |
| GAME-06 | Bumper Brawl and Hot Fuse | Steer anywhere and DASH with a second finger. With Motion, any touch dashes. DASH fires on touch-down and follows the direction the phone held at that instant. Ring-outs, KO credit, bomb passing, tag-back immunity, and fuse booms are consistent on TV and phones. Solo shows drones. |
| GAME-07 | Paint Rush, Sky Hop, and Cash Chase | Paint coverage and the percentage bar agree. FLAP fires anywhere on touch-down and crashes eliminate. Cash Chase awards each bill once. Check pursuit, cash loss, protected respawn, and a shared score tie at 60 seconds. Pile cars into a corner near a bill. Check that cars clear the walls and only a driver within reach after separation earns cash. Police that crash into each other roll back without spinning round. |
| GAME-07a | Cash Chase camera | Drive solo, then spread eight cars across opposite corners. The city fills the screen and the camera keeps drivers below the scores, including after a capture. Hide the last visible bill under the score panels and check the guide appears. Resize the Mac window and verify that pointing right still drives right. |
| GAME-08 | Results and rematch | `NEXT MATCH` starts a clean rematch with the same roster. Scores, lives, and temporary effects do not leak from the prior round. |
| GAME-09 | Results and menu | `GAME MENU` returns all devices to the menu. No phone remains stuck in the previous control layout. |
| GAME-10 | No early exit | During a running match, verify the intentional lack of a quit action. Back/Menu input must not leave some devices in a different state. |

### Party Cup, history, and persistence

- [ ] **CUP-01 — Event selection:** The captain can select three distinct events. Duplicate selection is
  prevented or clearly rejected.
- [ ] **CUP-02 — Cup start:** The chosen events appear in the intended order, and all players receive the
  correct first-game controls after the ready check.
- [ ] **CUP-03 — Standings:** Finish each event and compare awarded placement points with the standings.
  Ties, if encountered, are shown consistently on every device.
- [ ] **CUP-04 — Progression:** Advancing from standings starts the next selected event, not a stale or
  already-completed event.
- [ ] **CUP-05 — Cup completion:** The final winner and trophy are correct. The room can return to the
  menu and start another Free Play or Cup session.
- [ ] **CUP-06 — History:** Open History & Leaderboard and verify the completed session appears with the
  correct winner and results.
- [ ] **CUP-07 — Relaunch persistence:** Relaunch the apps and confirm trophies/history intended to
  persist remain correct, while transient lobby and match state do not reappear as active.
- [ ] **CUP-08 — Controller history export:** From My History, prepare redacted diagnostics. Inspect the
  exported JSON and confirm it contains useful state/counters but no player names, controller IDs, IP
  addresses, or input payloads.

- [ ] **CUP-09 — Interrupted final save.** Run the held-save tests in the [coverage map](session-coverage.md).
  During the final event, check that controls stop and the visible result remains stable. Verify three
  distinct matches, one Cup linking them in order and one score per event. Compare same-party recovery
  with explicit stop and restart. Only same-party recovery permits replay of that Cup.
- [ ] **CUP-10 — Personal clear.** Clear both histories on one phone, relaunch and reconnect. The
  cleared results stay hidden on that phone. A previously unseen result appears once. Check a second
  phone and TV history independently.
- [ ] **CUP-11 — Install and upgrade.** Use disposable devices or a dedicated QA account. Launch a
  clean build, join and confirm empty history. On a previous build, complete a three-event Cup and record
  the event order, standings, personal trophies, calibration and controller mark. Install the new build
  over it without deleting app data. Reopen both histories, play a fourth match and relaunch. Check that
  old records and the new match coexist and that the identity and calibration survived.

### Controller input, motion, haptics, and presentation

- [ ] **CTRL-01 — Portrait layout:** Check default and maximum accessibility text on a compact phone.
  Check the corner menu and two-finger DASH. Only the menu intercepts play touches. Open settings,
  match history and Disconnect. Check the classic layout with VoiceOver and Switch Control.
- [ ] **CTRL-02 — Touch edges:** Drag from the center to every edge and corner of each analog/track
  control. Values reach their intended extremes smoothly. With the default touch style, Pong and Last
  Light hold their place after release. Pong shows a paddle on a track and Last Light a small arena map;
  the paddle and marker reach the edges and match the TV with Touch, Swipe and Motion.
- [ ] **CTRL-03 — Multi-touch and interruption:** Add an extra finger, receive a notification, or brush
  the screen edge during play. Release the steering finger first, then the second finger. Steering
  stops immediately. Check that opening the menu, locking and returning leave no stuck input.
- [ ] **CTRL-04 — Steering source and calibration:** Choose Motion, hold the phone in the instructed
  neutral pose, and calibrate. Neutral stays stable and full-range input is achievable without extreme
  movement. Switch back to Touch, tilt while making a heading swipe, then tap to stop. Tilt should
  leave the touch heading at its selected value until Motion is selected again.
- [ ] **CTRL-05 — Motion recalibration:** Rotate posture, recalibrate, and verify the new neutral takes
  effect immediately without changing player identity or connection state.
- [ ] **CTRL-06 — Effects enabled:** Confirm light hit, heavy life-loss, elimination error, and win
  success haptics on supported hardware with Control ticks both on and off. Brief result-color washes match the event.
- [ ] **CTRL-07 — Effects disabled:** Disable Haptics and screen cues in settings. Control ticks is disabled and all effects stop,
  while gameplay input and state updates continue.
- [ ] **CTRL-08 — Latency badge:** Confirm the badge is readable, reports plausible round-trip time, and
  changes from green to orange at 50 ms or above under controlled impairment.
- [ ] **CTRL-09 — Accessibility settings:** Check larger text, Bold Text, Increase Contrast, Reduce
  Motion, and VoiceOver on at least one iPhone. Critical actions must remain discoverable and usable.
- [ ] **CTRL-10 — Thumb stick:** With the default touch style, play Bumper Brawl, Paint Rush, Hot Fuse,
  and Cash Chase. Touching anywhere does not steer until the thumb travels, and letting go stops steering
  (Bumper Brawl still glides on the ice). Reversing after a long drag responds at once. Start near each
  edge of the screen and check that every direction still reaches full speed.
- [ ] **CTRL-11 — Eyes-free play:** Watch the TV and steer from the top and bottom of the phone.
  Swipe with two fingers independently in Snake Pit. Tap near each corner to FLAP. Confirm that
  bench, spectator and ballot controls still use the familiar layout.
- [ ] **CTRL-12 — Control ticks on iPhone:** Feel a soft landing, distinct turns and a firmer DASH.
  Reverse the stick through neutral for one center tap. Release silently. Reach full travel, back
  off, and repeat. Cross each map midline, reverse, and try both paddle ends. Check rapid FLAPs,
  arrow taps and swipe turns. Trackpad steering skips stick center and rim ticks. Tilt stays silent.
  Switch Control ticks off, confirm game haptics remain, then relaunch to check persistence.

### Reconnection and lifecycle

- [ ] **LIFE-01 — Short Airplane Mode:** Enable Airplane Mode for about five seconds, then restore Wi-Fi.
  The TV shows `RECONNECTING…` and `Waiting 15 seconds for <name>…`; the phone returns to the same seat,
  color, and active layout.
- [ ] **LIFE-02 — Long Airplane Mode:** Keep Airplane Mode enabled for about 25 seconds. The host releases
  the seat after 15 seconds. If a match is active, the player forfeits. The phone eventually reaches
  `CONNECTION LOST` and offers `BACK TO HOST PICKER`.
- [ ] **LIFE-03 — Lock and unlock phone:** Lock a connected iPhone for five seconds, then unlock. It
  reconnects within the grace window and no input remains stuck.
- [ ] **LIFE-04 — Background and foreground:** Background PartyPad briefly and return. It restores the
  current control layout instead of returning to an unrelated screen.
- [ ] **LIFE-05 — Force-quit controller:** Force-quit PartyPad during the lobby and during a match. The host
  shows reconnect grace, then releases/forfeits the player if the app does not return.
- [ ] **LIFE-06 — Host force-quit:** Force-quit PartyBox with controllers connected. Every phone leaves the
  active layout and reaches a clear lost-host or picker state.
- [ ] **LIFE-07 — Host relaunch:** Relaunch PartyBox after LIFE-06. Its new session appears in the picker;
  phones do not silently attach to it because the host instance ID changed.
- [ ] **LIFE-08 — Wi-Fi roam:** If the test network has multiple access points, walk a phone between them
  during play. A brief roam should recover without identity loss.
- [ ] **LIFE-09 — Network change:** Move a phone to another SSID or cellular, then back to the LAN. Failure
  and recovery are clear; the app does not remain forever in `CONNECTING`.
- [ ] **LIFE-10 — Repeated cycles:** Repeat short disconnect/reconnect ten times. No duplicate roster
  entries, leaked seats, increasing latency, or eventual crash occurs.

- [ ] **SESSION-01 — Rapid replacement.** Join two phones nearly simultaneously. Confirm one captain on
  first display. Drop the captain and reconnect during grace. Check that the promoted captain keeps
  authority. Replace a controller while its layout is queued. The new occupant receives only its own
  controls and eligible results.
- [ ] **SESSION-02 — Display deadline.** Keep an active match visible past five minutes. Finish and
  measure the 300-second grace from results. An accepted action while active renews unexpired grace.
  Check hiding, resuming and an expired deadline. A stale timer from the previous game must leave a new
  match awake. Record the device's system sleep settings and actual sleep behavior.

### Capacity, concurrency, and endurance

- [ ] **LOAD-01 — Four controllers:** Keep four phones connected for 15 minutes while playing multiple
  games. All inputs remain responsive and no controller changes seats.
- [ ] **LOAD-02 — Eight controllers:** Join the full room and play at least Snake Pit, Paint Rush,
  Sky Hop, Cash Chase, and an eight-player Pong bench match. Monitor latency badges and the host log.
- [ ] **LOAD-03 — Simultaneous join:** Have several phones tap the host row at nearly the same time. Each
  receives one unique seat; no duplicate slot or captain appears.
- [ ] **LOAD-04 — Simultaneous input:** With all controllers connected, continuously manipulate controls
  for at least two minutes. The host stays responsive and every player's state continues changing.
- [ ] **LOAD-05 — Join/leave churn:** Repeatedly disconnect and replace players while the room is idle.
  Open seats are reused correctly, and existing players retain identity.
- [ ] **LOAD-06 — One-hour session:** Run mixed Free Play and Party Cup for at least one hour. Record any
  crash, hang, memory warning, audio loss, frame-rate drop, or latency trend.
- [ ] **LOAD-07 — Overnight idle:** Leave the lobby running overnight where practical. In the morning,
  discovery and a fresh join still work without relaunching the host.

- [ ] **LOAD-08 — Provider comparison.** On both a Mac and physical Apple TV run Debug with
  `--seed 42`, then repeat with `--seed 42 --local-bots`. Join one captain, fill seven bots, play Pong
  through a bench change and finish. Start a Cup, join a second human between events and check that
  exactly one bot loses its seat. Verify the captain and unique marks, finish the Cup, trim to zero and
  restart. Record the active and benched seats, changes in difficulty and any stalled controls.
- [ ] **LOAD-09 — Independent transport check.** Launch with `--bot-count 8` for eight real loopback
  clients. Repeat the [short comparison](transport-baseline.md) and run `scripts/verify.sh soak` on a
  development Mac. Record the first failing stage and any crash report even after a successful retry.
  A successful in-process match supplies no evidence about UDP or TCP fallback.

### Network degradation

Perform these only on a controlled test network or through the repository's fault tools. Do not
degrade a shared production network. `partybox-fault` impairs controller UDP input as well as the
control channel. `partyfault` in front of the real host impairs only the TCP control channel. See
the README's "Which fault tool?" section.

- [ ] **NET-01 — Elevated latency:** Add delay until the phone badge crosses 50 ms. It turns orange, but
  gameplay remains coherent and the control connection stays alive within timeout limits.
- [ ] **NET-02 — UDP loss:** Drop or interrupt UDP acknowledgements for more than one second while keeping
  TCP alive. Input continues through the approximately 30 Hz TCP fallback instead of disconnecting.
- [ ] **NET-03 — UDP recovery:** Restore UDP. Confirm that input remains current and no old buffered input
  replays out of order.
- [ ] **NET-04 — Brief total outage:** Interrupt both channels for less than 15 seconds. The controller
  reconnects to its held seat.
- [ ] **NET-05 — Extended total outage:** Interrupt both channels beyond the grace and retry windows. Both
  sides end in the documented released-seat/lost-connection state.
- [ ] **NET-06 — Congested Wi-Fi:** Generate ordinary LAN traffic while playing with several phones.
  Record p50/p95 observed latency, visible stutter, and whether Ethernet on the host improves the result.

### Audio, video, and television presentation

- [ ] **AV-01 — 4K output:** Inspect the lobby, menus, every game, standings, and results at the Apple TV's
  normal 4K output. Geometry and text remain sharp and correctly proportioned.
- [ ] **AV-02 — 1080p output:** Repeat representative screens at 1080p. Nothing clips or becomes too small
  to read from normal seating distance.
- [ ] **AV-03 — Light/dark television conditions:** Check readability in both a bright room and a dark
  room. Player colors, focus, hazards, and secondary text retain sufficient contrast.
- [ ] **AV-04 — Audio route:** Verify arcade sounds through the actual HDMI receiver/television. Sound is
  synchronized, does not clip, and resumes after Apple TV sleep/wake or an HDMI route change.
- [ ] **AV-05 — Effects disabled:** Launch a Debug host with `--disable-effects`. Gameplay continues with
  no arcade audio and no audio-related errors.
- [ ] **AV-06 — Animation reduction:** Check normal animations and a Debug launch with
  `--disable-animations`. Both paths remain navigable and end in the same state.

## Optional debug fixtures

Debug-only launch arguments speed up focused UI checks but do not replace the real network pass.

Host examples:

```text
--host-name "QA PartyBox"
--bot-count 4
--seed 12345
--disable-animations
--disable-effects
```

Static host fixtures disable networking and include `empty-lobby`, `menu`, `four-way-match`, and
`game-over` through `--scenario <name>`. Controller fixtures include `empty-picker`,
`populated-picker`, `connecting`, `menu`, `paddle-bottom`, `paddle-top`, `paddle-left`, `paddle-right`,
`spectator`, `game-over`, `reconnecting`, `full-rejection`, `version-rejection`,
`local-network-denial`, and `connection-loss`.

Use `--bot-count 4 --host-name "QA PartyBox" --seed 12345` for a quick deterministic host exercise.
Remove every debug argument before release-candidate testing.

## Pass criteria

A release candidate passes manual QA when:

- Every smoke test passes on a physical Apple TV and physical iPhone.
- Every applicable full-regression test passes, or has a documented product-approved exception.
- All eight games complete with correct results using real controller input.
- A short disconnect restores the same identity, while a long disconnect releases the seat cleanly.
- Local Network denial and restoration are understandable on both host and controller.
- Four-controller testing has no seat corruption or input crossover.
- Eight-controller testing has no crash, hang, or permanent connection loss on the target party network.
- No open critical or high-severity issue blocks installation, discovery, joining, input, results, or
  recovery.

## Defect template

```markdown
### [TEST-ID] Short title

- Commit/build:
- Apple TV model and tvOS:
- iPhone model and iOS:
- Apple TV connection: Ethernet / Wi-Fi
- Network:
- Reproduction rate:

Steps:
1.
2.
3.

Expected:

Actual:

Evidence:
- Screenshot/recording:
- Host log timestamp:
- Controller diagnostics:

Recovery/workaround:
```

## Related documentation

- [`../QUICKSTART.md`](../QUICKSTART.md) — installation, signing, distribution, and play setup.
- [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) — network troubleshooting.
- [`../README.md`](../README.md) — architecture and project layout.
- [`../PartyFault/README.md`](../PartyFault/README.md) — the generic `partyfault` proxy. The README's
  "Which fault tool?" section compares it with the PartyBox-aware `partybox-fault` rig.
- `scripts/verify.sh [normal|asan|tsan|soak|all]` — automated verification profiles.
