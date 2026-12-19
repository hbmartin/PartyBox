#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT_DIR
readonly PROFILE="${1:-normal}"
readonly PARTYNET_TEST_TIMEOUT_SECONDS="${PARTYBOX_PARTYNET_TEST_TIMEOUT_SECONDS-600}"
if [[ ! $PARTYNET_TEST_TIMEOUT_SECONDS =~ ^0*[1-9][0-9]*$ ]]; then
    echo "PARTYBOX_PARTYNET_TEST_TIMEOUT_SECONDS must be a positive integer" >&2
    exit 2
fi
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
readonly TIMESTAMP
ARTIFACT_DIR="${PARTYBOX_ARTIFACT_DIR:-$ROOT_DIR/.verification/$TIMESTAMP}"
mkdir -p "$ARTIFACT_DIR"
ARTIFACT_DIR="$(cd "$ARTIFACT_DIR" && pwd)"
readonly PROJECT="$ROOT_DIR/PartyBox.xcodeproj"
# shellcheck source=/dev/null
source "$ROOT_DIR/scripts/create-verification-simulator.sh"

IOS_UDID=""
TVOS_UDID=""
IOS_DESTINATION="${PARTYBOX_IOS_DESTINATION:-}"
TVOS_DESTINATION="${PARTYBOX_TVOS_DESTINATION:-}"
FAULT_PID=""
FAULT_READY=""
FAULT_ADDRESS=""
CONTROL_ADDRESS=""

for tool in jq plutil ps python3 swift xcodebuild xcrun; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "Required tool not found: $tool" >&2
        exit 1
    }
done

delete_owned_simulator() {
    [[ -n "$1" ]] || return 0
    # Xcode can shut the device down itself after the test session.
    xcrun simctl shutdown "$1" >/dev/null 2>&1 || true
    xcrun simctl delete "$1"
}

cleanup() {
    local status=$?
    if [[ -n "$FAULT_PID" ]] && kill -0 "$FAULT_PID" 2>/dev/null; then
        kill "$FAULT_PID" 2>/dev/null || true
        wait "$FAULT_PID" 2>/dev/null || true
    fi
    delete_owned_simulator "$IOS_UDID" >/dev/null 2>&1 || true
    delete_owned_simulator "$TVOS_UDID" >/dev/null 2>&1 || true
    if [[ -n ${REPORT:-} ]]; then
        finish_report "$status"
        echo "Verification report: $REPORT" >&2
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
    echo "usage: scripts/verify.sh [normal|asan|tsan|soak|all]"
}

case "$PROFILE" in
    normal|asan|tsan|soak|all) ;;
    *) usage; exit 2 ;;
esac

# shellcheck source=/dev/null
source "$ROOT_DIR/scripts/verification-report.sh"
initialize_report
readonly ARTIFACT_DIR

IOS_SELECTION="$(prepare_verification_platform iOS "$IOS_DESTINATION" "$PROFILE" "$ROOT_DIR")"
TVOS_SELECTION=""
if [[ $PROFILE == normal || $PROFILE == all ]]; then
    TVOS_SELECTION="$(prepare_verification_platform tvOS "$TVOS_DESTINATION" "$PROFILE" "$ROOT_DIR")"
fi

run_partynet_tests() {
    local label=$1
    shift
    run_logged "$label" python3 "$ROOT_DIR/scripts/run-test-with-deadline.py" \
        "$label" "$PARTYNET_TEST_TIMEOUT_SECONDS" swift test --package-path "$ROOT_DIR/PartyNet" "$@"
}

boot_owned_simulator() {
    local udid_variable=$1 selection=$2 family name expected_builds udid booted_build
    family="$(jq -er '.family' <<< "$selection")"
    expected_builds="$(jq -er '.builds | join(", ")' <<< "$selection")"
    name="PartyBox Verify $family ${ARTIFACT_DIR##*/}"
    udid="$(create_verification_simulator "$name" "$selection")"
    # Record ownership before logging or booting so the exit trap covers either failure.
    printf -v "$udid_variable" '%s' "$udid"
    printf '%s (expected runtime builds %s, UDID %s)\n' "$name" "$expected_builds" "$udid" | tee -a "$ARTIFACT_DIR/simulators.log"
    xcrun simctl boot "$udid"
    xcrun simctl bootstatus "$udid" -b
    # CoreSimulator can resolve the shared runtime identifier again at boot.
    if ! booted_build="$(xcrun simctl getenv "$udid" SIMULATOR_RUNTIME_BUILD_VERSION)"; then
        echo "Cannot read SIMULATOR_RUNTIME_BUILD_VERSION for $name ($udid). Expected: $expected_builds." >&2
        return 1
    fi
    printf '%s (booted runtime build %s, UDID %s)\n' "$name" "$booted_build" "$udid" | tee -a "$ARTIFACT_DIR/simulators.log"
    if ! jq -e --arg build "$booted_build" '.builds | index($build) != null' <<< "$selection" >/dev/null; then
        echo "$name ($udid) booted build $booted_build. Expected: $expected_builds. Check the selected Xcode runtime mapping." >&2
        return 1
    fi
}

ensure_ios_destination() {
    if [[ -n "$IOS_DESTINATION" ]]; then return; fi
    boot_owned_simulator IOS_UDID "$IOS_SELECTION"
    IOS_DESTINATION="platform=iOS Simulator,id=$IOS_UDID"
}

ensure_tvos_destination() {
    if [[ -n "$TVOS_DESTINATION" ]]; then return; fi
    boot_owned_simulator TVOS_UDID "$TVOS_SELECTION"
    TVOS_DESTINATION="platform=tvOS Simulator,id=$TVOS_UDID"
}

start_fault_rig() {
    if [[ -n "$FAULT_PID" ]] && kill -0 "$FAULT_PID" 2>/dev/null; then return; fi
    run_logged partybox-fault-build swift build --package-path "$ROOT_DIR/PartyNet" --product partybox-fault
    run_logged partyload-build swift build --package-path "$ROOT_DIR/PartyNet" --product partyload
    FAULT_READY="$ARTIFACT_DIR/partybox-fault-ready.json"
    rm -f "$FAULT_READY"
    "$ROOT_DIR/PartyNet/.build/debug/partybox-fault" serve \
        --ready-file "$FAULT_READY" --seed 42 >"$ARTIFACT_DIR/partybox-fault.log" 2>&1 &
    FAULT_PID=$!
    for _ in $(seq 1 200); do
        [[ -s "$FAULT_READY" ]] && break
        kill -0 "$FAULT_PID" 2>/dev/null || { cat "$ARTIFACT_DIR/partybox-fault.log"; exit 1; }
        sleep 0.05
    done
    [[ -s "$FAULT_READY" ]] || { echo "partybox-fault did not become ready" >&2; exit 1; }
    local host tcp_port control_port
    host="$(plutil -extract host raw "$FAULT_READY")"
    tcp_port="$(plutil -extract tcpPort raw "$FAULT_READY")"
    control_port="$(plutil -extract controlPort raw "$FAULT_READY")"
    FAULT_ADDRESS="$host:$tcp_port"
    CONTROL_ADDRESS="127.0.0.1:$control_port"
}

fault_control() {
    "$ROOT_DIR/PartyNet/.build/debug/partybox-fault" control --address "$CONTROL_ADDRESS" "$@"
}

normal() {
    run_logged simulator-selection /bin/bash "$ROOT_DIR/scripts/tests/simulator-selection-test.sh"
    run_logged golden-recording-safety /bin/bash "$ROOT_DIR/scripts/tests/record-goldens-test.sh"
    run_logged verification-report /bin/bash "$ROOT_DIR/scripts/tests/verification-report-test.sh"
    run_logged watchdog python3 "$ROOT_DIR/scripts/tests/run-test-with-deadline-test.py"
    run_partynet_tests partynet-tests
    require_evidence forced-loss 'completeUDPLossFallsBackThenRecoversFromProbes.*passed' partynet-tests
    run_partynet_tests partynet-release-tests -c release
    run_logged session-discovery swift test --package-path "$ROOT_DIR/PartyKit" list
    require_evidence session-target 'PartySessionTests[./]' session-discovery
    run_logged partykit-tests swift test --package-path "$ROOT_DIR/PartyKit"
    run_logged partykit-release-tests swift test --package-path "$ROOT_DIR/PartyKit" -c release
    run_logged partyfault-tests swift test --package-path "$ROOT_DIR/PartyFault"

    run_xcode macos-normal -project "$PROJECT" -scheme PartyBox -testPlan PartyBox-Normal \
        -destination "${PARTYBOX_MACOS_DESTINATION:-platform=macOS}" \
        -resultBundlePath "$ARTIFACT_DIR/macos-normal.xcresult" test
    require_evidence loopback 'releaseBotsFillSafelyAndSendRealInputFrames.*passed' macos-normal
    ensure_tvos_destination
    run_xcode tvos-normal -project "$PROJECT" -scheme PartyBox -testPlan PartyBox-Normal \
        -destination "$TVOS_DESTINATION" \
        -resultBundlePath "$ARTIFACT_DIR/tvos-normal.xcresult" test
    # Xcode's project test-plan picker does not expose test targets from the
    # local Swift package. Run its generated package scheme on tvOS explicitly.
    (
        cd "$ROOT_DIR/PartyKit"
        run_xcode tvos-partygames -scheme PartyKit-Package \
            -destination "$TVOS_DESTINATION" \
            -only-testing:PartyGamesTests -only-testing:PartySessionTests \
            -resultBundlePath "$ARTIFACT_DIR/tvos-partygames.xcresult" test
    )
    if [[ -n $TVOS_UDID ]]; then
        delete_owned_simulator "$TVOS_UDID"
        TVOS_UDID=""
        TVOS_DESTINATION=""
    fi
    ensure_ios_destination
    start_fault_rig
    run_xcode ios-normal -project "$PROJECT" \
        -scheme "PartyBox Controller" -testPlan PartyBoxController-Normal \
        -destination "$IOS_DESTINATION" \
        -resultBundlePath "$ARTIFACT_DIR/ios-normal.xcresult" \
        PARTYBOX_FAULT_HOST="$FAULT_ADDRESS" test

    require_evidence live-controller 'testLiveConnectionThroughFaultRig.*passed' ios-normal
    fault_control metrics >"$ARTIFACT_DIR/fault-metrics.json"
    run_xcode release-macos -project "$PROJECT" -scheme PartyBox \
        -configuration Release -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build
    run_xcode release-tvos -project "$PROJECT" -scheme PartyBox \
        -configuration Release -destination 'generic/platform=tvOS' CODE_SIGNING_ALLOWED=NO build
    run_xcode release-ios -project "$PROJECT" -scheme "PartyBox Controller" \
        -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
    run_logged partynet-release swift build --package-path "$ROOT_DIR/PartyNet" -c release
    run_logged partykit-release swift build --package-path "$ROOT_DIR/PartyKit" -c release
    run_logged partyfault-release swift build --package-path "$ROOT_DIR/PartyFault" -c release
}

asan() {
    ensure_ios_destination
    run_partynet_tests partynet-asan --sanitize address
    run_logged partykit-asan swift test --package-path "$ROOT_DIR/PartyKit" --sanitize address
    run_xcode macos-asan -project "$PROJECT" -scheme PartyBox -testPlan PartyBox-ASan \
        -destination "${PARTYBOX_MACOS_DESTINATION:-platform=macOS}" \
        -resultBundlePath "$ARTIFACT_DIR/macos-asan.xcresult" test
    run_xcode ios-asan -project "$PROJECT" -scheme "PartyBox Controller" \
        -testPlan PartyBoxController-ASan -destination "$IOS_DESTINATION" \
        -resultBundlePath "$ARTIFACT_DIR/ios-asan.xcresult" test
}

tsan() {
    ensure_ios_destination
    run_partynet_tests partynet-tsan --sanitize thread
    run_logged partykit-tsan swift test --package-path "$ROOT_DIR/PartyKit" --sanitize thread
    run_xcode macos-tsan -project "$PROJECT" -scheme PartyBox -testPlan PartyBox-TSan \
        -destination "${PARTYBOX_MACOS_DESTINATION:-platform=macOS}" \
        -resultBundlePath "$ARTIFACT_DIR/macos-tsan.xcresult" test
    run_xcode ios-tsan -project "$PROJECT" -scheme "PartyBox Controller" \
        -testPlan PartyBoxController-TSan -destination "$IOS_DESTINATION" \
        -resultBundlePath "$ARTIFACT_DIR/ios-tsan.xcresult" test
}

soak() {
    local iterations="${PARTYBOX_SOAK_ITERATIONS:-25}"
    local seconds="${PARTYBOX_SOAK_SECONDS:-300}"
    local fault_seconds="${PARTYBOX_FAULT_SECONDS:-30}"
    ensure_ios_destination
    start_fault_rig

    run_xcode macos-soak -project "$PROJECT" -scheme PartyBox -testPlan PartyBox-Soak \
        -destination "${PARTYBOX_MACOS_DESTINATION:-platform=macOS}" \
        -resultBundlePath "$ARTIFACT_DIR/macos-soak.xcresult" test
    run_xcode ios-soak -project "$PROJECT" -scheme "PartyBox Controller" \
        -testPlan PartyBoxController-Soak -destination "$IOS_DESTINATION" \
        -resultBundlePath "$ARTIFACT_DIR/ios-soak.xcresult" test

    for iteration in $(seq 1 "$iterations"); do
        run_partynet_tests "partynet-soak-$iteration"
        run_logged "partykit-soak-$iteration" swift test --package-path "$ROOT_DIR/PartyKit"
    done
    run_logged partyload-stable "$ROOT_DIR/PartyNet/.build/debug/partyload" \
        --address "$FAULT_ADDRESS" --control-address "$CONTROL_ADDRESS" \
        --count 8 --hz 60 --seconds "$seconds" \
        --expect-transport udp

    fault_control udp --drop 1 --delay-ms 0 --jitter-ms 0 --reorder-window 1 \
        >"$ARTIFACT_DIR/fault-udp-loss.json"
    run_logged partyload-udp-loss "$ROOT_DIR/PartyNet/.build/debug/partyload" \
        --address "$FAULT_ADDRESS" --control-address "$CONTROL_ADDRESS" \
        --count 8 --hz 60 --seconds "$fault_seconds" \
        --expect-transport fallback
    fault_control metrics >"$ARTIFACT_DIR/fault-udp-loss-metrics.json"
    fault_control reset >"$ARTIFACT_DIR/fault-recovery.json"
    run_logged partyload-recovery "$ROOT_DIR/PartyNet/.build/debug/partyload" \
        --address "$FAULT_ADDRESS" --control-address "$CONTROL_ADDRESS" \
        --count 8 --hz 60 --seconds "$fault_seconds" \
        --expect-transport udp
    fault_control metrics >"$ARTIFACT_DIR/fault-recovery-metrics.json"
    fault_control reset >/dev/null
    fault_control udp --drop 0.15 --delay-ms 12 --jitter-ms 7 --reorder-window 2 \
        >"$ARTIFACT_DIR/fault-seeded.json"
    run_logged partyload-seeded-faults "$ROOT_DIR/PartyNet/.build/debug/partyload" \
        --address "$FAULT_ADDRESS" --control-address "$CONTROL_ADDRESS" \
        --count 8 --hz 60 --seconds "$fault_seconds"
    fault_control metrics >"$ARTIFACT_DIR/fault-seeded-metrics.json"

    run_partynet_tests partynet-tcp-cut \
        --filter 'TCPCutReconnectsToSameHostInstance'
    run_partynet_tests partynet-host-restart \
        --filter 'upstreamRestartReturnsExistingControllerToPicker'
    fault_control metrics >"$ARTIFACT_DIR/fault-soak-metrics.json"
}

case "$PROFILE" in
    normal) normal ;;
    asan) asan ;;
    tsan) tsan ;;
    soak) soak ;;
    all) normal; asan; tsan; soak ;;
esac

echo "Verification artifacts: $ARTIFACT_DIR"
