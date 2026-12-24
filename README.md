# PartyBox

A local-network party game for the living room. One **host** — an Apple TV or a Mac — runs the game on the
big screen; up to **eight iPhones** join over Wi-Fi and act as the controllers. Gameplay runs over
Bonjour on your LAN and works offline. Configured TestFlight builds send native crash diagnostics
to Sentry.

The library has eight fast arcade games: **Four-Way Pong**, **Snake Pit**, **Last Light**,
**Bumper Brawl**, **Paint Rush**, **Sky Hop**, **Hot Fuse**, and the **Cash Chase** police pursuit. Every game
supports one to eight players (Pong seats four and rotates the rest in from a winner-stays bench), bots can
fill the room, and a three-event **Party Cup** awards persistent trophies. Touch anywhere during play. Snake Pit defaults to swipes. The corner menu offers arrows,
trackpad steering, calibrated motion controls and optional haptic ticks for presses, turns and travel limits.
Phones also provide brief, gentle private color and haptic cues—never torch or distributed audio.

> **▶ New here? Read [QUICKSTART.md](QUICKSTART.md).** It covers setup and signing, both host paths
> (Apple TV and Mac), getting the controller onto your friends' phones, and a step-by-step playtest.
> Use [network troubleshooting](docs/TROUBLESHOOTING.md) when connection problems arise.

The [release guide](docs/RELEASE.md) covers TestFlight uploads and Sentry symbols for iPhone, Apple TV, and Mac.

## Targets

| Target | Product | Platforms |
|---|---|---|
| `PartyBox` | The host app | tvOS 26+ **and** macOS 26+ (one target, native on both) |
| `PartyBox Controller` | PartyPad, the iPhone controller | iOS 27.0+, iPhone only, portrait |
| `PartyNet` | Local Swift package | The shared transport, used by both apps. It is app-neutral: PartyKit's `PartyHostConfiguration.partyBox` supplies the Bonjour service type and player colors |
| `PartyKit` | Local Swift package | `PartyBoxCore` (app protocol and models), `PartyGameRuntime`, and `PartyGames` (game implementations with headless tests), built on PartyNet |

Building PartyPad requires Xcode with the **iOS 27.0 SDK or later**. Running its simulator tests
also requires an iOS 27.0 or later runtime with an iPhone device type. The shared PartyNet and PartyKit
packages support iOS, tvOS, and macOS 26.0 and can be built with Xcode 26.3 and Swift 6.2.

## How it works

Discovery is Bonjour (`_partybox._tcp`). Each phone then holds two channels to the host: a **JSON-over-TCP
control channel** for handshake, roster, layout pushes and menu actions, and a **binary UDP channel** for
60 Hz input, with automatic fallback to TCP if UDP goes quiet. The host is authoritative for all game
state. Peer-to-peer/AWDL is deliberately disabled — everyone shares one real Wi-Fi/LAN subnet.

## Layout

```
PartyBox/              Host app (tvOS + macOS): Cup flow and SwiftUI screens
PartyBox Controller/   PartyPad iPhone app: touch/motion controls, private cues, trophies
PartyNet/              Shared transport and wire protocol, plus the partybox-fault rig and load tools
PartyKit/              App protocol and models, game runtime, and the PartyGames library
PartyFault/            Apache-2.0 generic Network.framework fault proxy library + partyfault CLI
Config/                Info.plists (Bonjour service + Local Network usage strings)
TestPlans/             Normal / ASan / TSan / Soak test plans for both apps
scripts/verify.sh      Automated build, test, sanitizer and soak suite
```

## Verification automation

GitHub Actions runs Bash syntax checks, ShellCheck, the golden recording, distribution, simulator selection,
and verification watchdog tests, and JSON validation on Linux for pull requests and pushes to `main`.
Changes under `PartyNet/`, `PartyKit/`, or to `.github/workflows/party-net-tests.yml` also run both packages' Swift tests on a
hosted macOS runner, including gameplay, protocol policies, and the UDP queue limit. From PartyNet's
`NetworkIntegrationTests`, the hosted selection runs only `ControlledTransportTests`, whose results
do not depend on real timing. On a development Mac, `scripts/verify.sh normal` runs the complete
PartyNet and PartyKit packages in Debug and Release, plus the Apple app and simulator tests.

Local verification uses Python 3 to give each PartyNet test command, including its build, a
10-minute deadline. Set `PARTYBOX_PARTYNET_TEST_TIMEOUT_SECONDS` to a positive integer to override
the deadline. The watchdog reports a timeout, stops the test processes, and returns 124 even if a
signal arrives during cleanup. Otherwise Ctrl-C, `SIGTERM`, a terminal hangup, or `SIGQUIT` returns
128 plus the signal number. These are the watchdog's statuses. The outer Bash pipeline can report
`tee`'s exit status when `tee` also fails.

If a test command leaves processes running, the watchdog attempts to stop them and warns if cleanup
cannot be confirmed. A failed process scan triggers a warning and cleanup continues with the known
groups and bounded retries. After cleanup, the watchdog spends up to five seconds flushing test
output. A slow reader or a stop signal can truncate the log. If the watchdog itself is killed with
`SIGKILL`, the test processes keep running.

Verification selects the newest installed runtime that meets the deployment target and supports
the required device family. Xcode can support a simulator runtime newer than its SDK. For example,
Xcode 16.2 paired the iOS 18.2 SDK with the iOS 18.3 runtime for iPhone 16e.
[Apple’s Xcode 16.2 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-16_2-release-notes)

When several builds share a runtime identifier, verification uses the active SDK’s mapped build if
it is installed. Otherwise it chooses a model supported by every build in that group. The run
records the build CoreSimulator actually booted in `simulators.log`.

On a development Mac, `scripts/verify.sh normal` is enforced by the project-local Codex `Stop` hook
after relevant source, test, project, configuration, asset, or verification-harness edits. A
`PostToolUse` hook records files changed through `apply_patch`; documentation-only turns are skipped,
successful working-tree fingerprints are cached, and an unchanged failure can trigger at most one
automatic continuation. Hook state, logs, and artifacts live under the ignored `.verification/`
directory.

Project-local hooks are inactive until you use `/hooks` to review and trust their current definition.
Codex invalidates that trust when the hook definition changes. See the supported
[Codex Hooks mechanism](https://learn.chatgpt.com/docs/hooks.md) for the review flow and event contract.

The soak, ASan, and TSan profiles remain manual. Run `scripts/verify.sh soak` when you want the load and
fault-injection soak, or `scripts/verify.sh all` for the complete local acceptance suite. Load runs
require both client transmission metrics and host-observed changing input for every controller; there
is no scheduled soak job.
The normal gate also runs PartyKit's `PartyGamesTests` on tvOS through Xcode's
`PartyKit-Package` scheme because the app test-plan picker does not expose that package test target.

### Which fault tool?

The repo has two fault proxies with different jobs:

| Tool | Package | Use it for |
|---|---|---|
| `partybox-fault` | `PartyNet` (`PartyNetTestSupport`'s `FaultRig` and `NetworkFaultProxy`) | Impairing PartyBox controller traffic, UDP input included. It starts its own `PartyHost` behind the proxy and understands the PartyBox protocol: it rewrites the host's `Welcome.udpPort` so controller input flows through the proxy, and it can apply per-controller loss. `scripts/verify.sh soak`, the controller UI tests, and `partyload` use it. |
| `partyfault` | `PartyFault` (Apache-2.0, no dependency on PartyBox code) | Any TCP or UDP service. It works on bytes and knows nothing about PartyBox. In front of a PartyBox host it impairs only the TCP control channel, because the host's `Welcome` still names the host's own UDP port. |

For repeatable UDP loss in the PartyNet fault rig, set the seed with `partybox-fault serve --seed N`
alongside the required `--ready-file` option. By default, all controllers share one packet counter
and loss sequence. To give each controller an independent sequence, run
`partybox-fault control --address HOST:PORT udp --drop 0.5 --loss-scope per-controller`.
To switch back at the same loss rate, run
`partybox-fault control --address HOST:PORT udp --drop 0.5 --loss-scope shared`.
Omitting `--loss-scope` keeps the current scope. On every `udp` command, omitted drop, delay,
and jitter values default to zero and the reorder window defaults to one. Repeat any numeric
settings you want to keep.
`partybox-fault control --address HOST:PORT reset` restores the default fault profile and clears
cumulative counters while keeping the seed. Active TCP bridges, TCP handlers, and UDP sessions may
still be counted after reset. Datagrams already scheduled for delayed forwarding keep their deadlines.
Reapplying a profile restarts its sequences and preserves cumulative metrics. In per-controller mode,
reconnecting the same controller restarts only its sequence. Loss and jitter now use independent
random draws, so changing jitter preserves which packets drop. Earlier recordings that enabled jitter
can produce a different pattern. Shared-mode loss with zero jitter retains its original sequence.

To update controller-screen JSON fixtures, run `scripts/record-goldens.sh` from a Git checkout on a
development Mac. Each worktree allows one recorder at a time, including during rollback. A second
invocation exits immediately. The recorder generates candidates in a temporary directory, installs
them only after both recording tests pass, and reruns ordinary comparisons. If a comparison fails,
the script prints the end of its verification log and validates both backups before restoring the previous fixtures.
The script prints the temporary rollback backup path before installing candidates. A missing or
incomplete backup stops automatic restoration without deleting fixtures.
If restoration fails or is interrupted, the script reports the backup location and appends recovery
information to `recovery.log` when it can write there. It prints exact restore commands only after a
fresh integrity check of both backup folders. Use the printed commands after inspecting the backup
and fixture diff. If the check failed or was interrupted, recover the originals from Git or another
verified copy.

The printed restore commands recopy the visible top-level JSON fixtures even when their size and
timestamp match, and remove extra visible top-level JSON fixtures. Hidden files and subdirectories
are preserved. If both fixture sets are restored and staging cleanup fails, use the printed cleanup
command to remove temporary files from that recording run.

The lock and new backups live under `partybox-goldens/` in the worktree Git directory shown by
`git rev-parse --absolute-git-dir`. They survive `git clean -fdx`. The recorder also stops for
backups left in the legacy `.verification/golden-backups/` directory. Keep retained backups in place
until recovery is confirmed, and put off checkout cleanup while you need a legacy backup.

After a forced termination, `recovery.log` may be absent. With the recorder stopped, inspect the
fixture diff and set `backup` to the retained path printed by the script. Run this from the checkout
in Bash when both sets need restoration. It verifies both backups before restoring either set.

```bash
backup=/absolute/path/to/partybox-goldens.backup
fixture_manifest() (
    export LC_ALL=C
    shopt -s nullglob
    cd -- "$1" || exit 1
    for fixture in *.json; do
        printf '%s ' "$fixture"
        cksum <"$fixture" || exit 1
    done
)
restore=(rsync -a --delete --ignore-times --exclude='.*' --exclude='*/' --include='*.json' --exclude='*')
if root=$(git rev-parse --show-toplevel) &&
    [[ -d "$root/PartyKit/Tests/PartyGamesTests/Fixtures" && -d "$root/PartyBoxTests/Fixtures" ]] &&
    [[ -f "$backup/games.manifest" && -f "$backup/host.manifest" ]] &&
    games_manifest=$(fixture_manifest "$backup/backup-games") &&
    host_manifest=$(fixture_manifest "$backup/backup-host") &&
    [[ "$games_manifest" == "$(<"$backup/games.manifest")" &&
       "$host_manifest" == "$(<"$backup/host.manifest")" ]]; then
    "${restore[@]}" "$backup/backup-games/" "$root/PartyKit/Tests/PartyGamesTests/Fixtures/" &&
    "${restore[@]}" "$backup/backup-host/" "$root/PartyBoxTests/Fixtures/"
else
    echo 'Backup integrity could not be confirmed. Recover from Git or another verified copy.' >&2
fi
```

Inspect the recovered fixture diff, then remove only hidden staging files that match
`.partybox-fixture.<stage-tag>.*` in the two fixture directories. The backup's `stage-tag` file
identifies the run. Move or remove the backup after confirming recovery so recording can resume.

Use `scripts/record-goldens.sh --allow-set-change` when adding, renaming, or removing
fixture files; without that flag, only existing fixture values can change. The recording command
temporarily disables the macOS host app sandbox for its Xcode test invocation; normal builds and
tests retain their configured sandbox. Review the fixture diff before committing. The old
`PARTYBOX_RECORD_GOLDENS` and `PARTYGAMES_RECORD_GOLDENS` environment flags are no longer used.

## Docs

- **[QUICKSTART.md](QUICKSTART.md)** — build it, install it, and play it.
- **[Network troubleshooting](docs/TROUBLESHOOTING.md)** — diagnose discovery and connection problems.
- **[App reference](docs/REFERENCE.md)** — controls, launch arguments, and protocol constants.
- **[PartyFault/README.md](PartyFault/README.md)** — generic TCP/UDP impairment proxy and JSON control socket.
- [CANDIDATE STACK.md](CANDIDATE%20STACK.md) — the chosen architecture and reliability advice.
- [CHECKLIST.md](CHECKLIST.md) — landscape survey behind the transport decision.
- [REFERENCES.md](REFERENCES.md) — prior art on pairing, identity and reconnection.

## Note on security

The control channel is unencrypted and there is no join code: anyone on the same LAN with the controller
app can join. Run it on a network you trust.
