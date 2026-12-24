# PartyBox Reference

[Setup guide](../QUICKSTART.md) · [Network troubleshooting](TROUBLESHOOTING.md)

### Protocol and timing constants

From `PartyNet/Sources/PartyNet/Protocol/PartyNetConstants.swift`:

| Constant | Value | Meaning |
|---|---|---|
| `protocolVersion` | `5` | Advertised as `v` in the TXT record |
| `maximumControllers` | `8` | Hard cap on connected phones |
| `reconnectGrace` | 15 s | How long the host holds a seat after a drop |
| `clientReconnectWindow` | 30 s | How long the phone keeps retrying |
| `helloTimeout` | 5 s | Handshake deadline |
| `udpReadyTimeout` | 1 s | No UDP ack in this window → TCP fallback |
| `udpIdleTimeout` | 5 s | UDP flow considered dead |
| `tcpFallbackInterval` | 33 ms | Input rate once fallen back to TCP (~30 Hz) |
| `pingInterval` / `pingTimeout` | 2 s / 6 s | Liveness probe on the control channel |

PartyNet has no Bonjour service type of its own. The apps pass `PartyBoxNetwork.serviceType`
(`_partybox._tcp`, in `PartyKit/Sources/PartyBoxCore/PartyBoxIdentity.swift`) to the host and
the controller. It must match `NSBonjourServices` in both apps' Info.plist files.

Active paddle seats: **4** (arena edges, in order: bottom, top, left, right).
Lives per player: **3**. Normal input rate: **~60 Hz** (16 ms).

### Session ownership

PartyNet commits a welcome before the host can use the seat. One `PartyHost.updates()` subscription carries roster revisions and commands to `HostCoordinator`. Each command identifies the admission and welcomed connection that sent it. An admission survives grace. A new occupant of the same player number receives a new admission.

`PartySession` owns captaincy, navigation, readiness, match and Cup progression, spectator rules, wake deadlines, replay eligibility and projected screens. The host supplies identity, elapsed time, wall dates and seeds. It runs scenes, transports, effects and archive work. Roster and layout remain separate v5 messages. The [coverage map](session-coverage.md) links each decision to its implementation and tests.

**Lobby bots** use loopback in Release and by default in Debug. To compare in-process fill, launch Debug with `--local-bots` and change the fill target from the captain's phone. A local seat has a controller identity and admission, with no network connection or delivery worker. Every new match starts with neutral input. Both providers share capacity, marks, human priority and difficulty changes. See [transport evidence](transport-baseline.md) before changing the default.

### Match and Party Cup results

A controller can receive a match result live or on reconnect under the same admission that started
the match. Reconnecting within the host's grace period keeps that admission. Leaving the party or
letting the grace period expire ends it. After rejoining, the controller can receive results for
matches it participates in from the start.

At the first accepted completion the host detaches the scene and displays the frozen result in the finishing phase. It submits one match write and, for the last event, one Cup write in that order. The final Cup screen waits for the Cup receipt. A duplicate completion cannot score twice. A write failure can leave a result available in memory with a warning for that archive. A queued clear follows both accepted writes.

The host retains up to eight match references per admission. PartyPad stores personal results independently of the host. Clearing personal history remembers those IDs across relaunch so replay cannot restore them. Previously unseen results remain eligible.

Party Cup points and the final Cup result follow the controller listed in the Cup standings. The
controller can leave and rejoin between events and keep the points it already earned. On a new
connection, including a fresh admission, the host can replay results from the eight most recent
Cups completed during the current host session. Results remain eligible after leaving the Cup results
screen or after automatic host recovery. An explicit stop ends the session's replay window. The host
may resend results the phone already saved, and the phone deduplicates them by record ID. Clearing TV
history removes the corresponding results from future sends that are still queued, whether they were
queued live or for replay.

### Host controls

| Action | Apple TV (Siri Remote) | Mac (keyboard) | Any phone |
|---|---|---|---|
| Navigate | Swipe / click a direction | ↑ ↓ ← → | ▲ ▼ buttons |
| Select | Click touch surface | Return or Space | **SELECT** |
| Back | Menu button | Esc | **BACK** |

### Debug-only launch arguments

**All of these are compiled out of Release builds.** Set them in
**Product ▸ Scheme ▸ Edit Scheme… ▸ Run ▸ Arguments Passed On Launch**.

Host (`PartyBox`):

| Argument | Effect |
|---|---|
| `--host-name <name>` | Override the advertised Bonjour name |
| `--local-bots` | Opt in to in-process bots for captain-controlled lobby fill. `--bot-count` always selects loopback. |
| `--bot-count <0…8>` | Spawn N loopback bot controllers — lets you drive a full match on one machine with no phones |
| `--seed <UInt64>` | Deterministic Pong physics |
| `--disable-animations` | Remove SwiftUI transitions |
| `--disable-effects` | Mute the arcade sounds |
| `--scenario <name>` | Static UI fixture, **networking disabled**: `empty-lobby`, `menu`, `four-way-match`, `<game-id>-match` for every other game (e.g. `cash-chase-match`), `cup-setup`, `cup-standings`, `cup-final-match`, `cup-complete`, `game-over` (any other value, e.g. `four-player-lobby`, gives a populated lobby) |
| `--freeze-scenario` | Keep a host `--scenario` screen fixed during screenshot UI tests; requires a Debug build, `--ui-testing`, and `--scenario <name>` |
| `--ui-testing` | Marks a UI-test run |

PartyPad controller (`PartyBox Controller` target):

| Argument | Effect |
|---|---|
| `--host <HOST:PORT>` | Add a direct-address row to the picker, bypassing Bonjour (see [§9.8](TROUBLESHOOTING.md#98-last-resort-escape-hatch-connect-by-address)) |
| `--display-name <name>` | Force the player name |
| `--controller-id <UUID>` | Force the persistent identity |
| `--defaults-suite <name>` | Isolate `UserDefaults` |
| `--disable-effects` | Suppress haptics |
| `--disable-animations`, `--seed`, `--ui-testing` | As above |
| `--scenario <name>` | Static UI fixture: `empty-picker`, `populated-picker`, `connecting`, `menu`, `paddle-bottom`/`-top`/`-left`/`-right`, `pong-bench`, one per game (`snake-pit`, `last-light`, `bumper-brawl`, `paint-rush`, `sky-hop`, `hot-fuse`, `cash-chase`; use `snake-pit-arrows` for arrows and `last-light-swipe` or `bumper-brawl-swipe` for trackpad controls), `spectator`, `game-over`, `reconnecting`, `full-rejection`, `version-rejection`, `local-network-denial`, `connection-loss` |

> `--bot-count 4 --host-name "Test PartyBox"` on the host is the fastest way to confirm a full four-player
> match works before anyone shows up.

### Messages you might see, and what they mean

| Message | Where | Meaning |
|---|---|---|
| `Ready for controllers` | Host status | Listeners bound, Bonjour advertising |
| `Could not start: …` | Host status | Listener failed — permissions or firewall |
| `<name> joined` / `<name> left the party` | Host status | Roster changes |
| `Waiting 15 seconds for <name>…` | Host status | Reconnect grace running |
| `This host already has 8 controllers.` | Phone, **CAN'T JOIN** | Party is full |
| `Controller version is incompatible with host protocol N.` | Phone, **CAN'T JOIN** | Rebuild both apps |
| `This controller was replaced by another connection using the same identity.` | Phone, **CAN'T JOIN** | Same controller ID joined elsewhere |
| `The host could not understand this controller.` | Phone, **CAN'T JOIN** | Malformed handshake |
| `The host is no longer reachable.` | Phone, **CONNECTION LOST** | Host went away |
| `Local Network access is off…` | Phone, discovery card | See [§9.3](TROUBLESHOOTING.md#93-local-network-permission-on-the-iphone) |
| `The host address is invalid.` | Phone | Bad `--host` argument ([§9.8](TROUBLESHOOTING.md#98-last-resort-escape-hatch-connect-by-address)) |

---
