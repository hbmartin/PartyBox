#!/bin/bash
set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ $(uname -s) == Darwin ]]; then bash "$scripts_dir/tests/xcode-deployment-floor-test.sh"; fi
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
checkout="$tmp_dir/fixture checkout"
mkdir -p "$checkout/scripts/tests" "$checkout/PartyBox.xcodeproj" "$checkout/PartyKit" "$tmp_dir/bin" "$tmp_dir/sdks"
cp "$scripts_dir/verify.sh" "$scripts_dir/verification-report.sh" "$scripts_dir/create-verification-simulator.sh" \
    "$scripts_dir/select-verification-runtime.jq" "$scripts_dir/run-test-with-deadline.py" "$checkout/scripts/"
export PATH="$tmp_dir/bin:$PATH" FIXTURE="$tmp_dir" PARTYBOX_ARTIFACT_DIR="$tmp_dir/run label"
unset PARTYBOX_IOS_DESTINATION PARTYBOX_TVOS_DESTINATION
cp -R "$scripts_dir/../TestPlans" "$checkout/"
settings="$tmp_dir/settings"

fail() { echo "$*" >&2; exit 1; }

cat > "$settings" <<'JSON'
{
    "Debug": {
        "PartyBox Controller":{"IPHONEOS_DEPLOYMENT_TARGET":"27.0"},
        "PartyBox ControllerTests":{"IPHONEOS_DEPLOYMENT_TARGET":"27.0"},
        "PartyBox ControllerUITests":{"IPHONEOS_DEPLOYMENT_TARGET":"27.0"},
        "PartyBox":{"TVOS_DEPLOYMENT_TARGET":"26.0"},
        "PartyBoxTests":{"TVOS_DEPLOYMENT_TARGET":"26.0"},
        "PartyBoxUITests":{"TVOS_DEPLOYMENT_TARGET":"26.0"}
    },
    "Release": {
        "PartyBox Controller":{"IPHONEOS_DEPLOYMENT_TARGET":"27.2"},
        "PartyBox":{"TVOS_DEPLOYMENT_TARGET":"26.0"}
    }
}
JSON
cp "$settings" "$tmp_dir/original-settings"
echo '{"platforms":[{"platformName":"tvos","version":"26.0"}]}' > "$tmp_dir/package.json"

jq -n '
    def device($family; $id): {productFamily: $family, identifier: $id};
    def runtime($os; $version; $build; $devices): {
        identifier: ("com.apple.CoreSimulator.SimRuntime." + $os + "-" + ($version | gsub("\\."; "-"))),
        version: $version, buildversion: $build, isAvailable: true, supportedDeviceTypes: $devices,
        bundlePath: ("/Runtime Builds/" + $build + "/" + $os + " " + $version + ".simruntime")
    };
    [runtime("iOS"; "15.5"; "ipod"; [device("iPhone"; "ipod")]),
     runtime("iOS"; "18.6"; "old"; [device("iPhone"; "old-phone")]),
     runtime("iOS"; "26.9"; "previous"; [device("iPhone"; "previous-phone")]),
     runtime("iOS"; "27.0"; "floor"; [device("iPhone"; "floor-phone")]),
     runtime("iOS"; "27.2.1"; "phone-build"; [device("iPad"; "tablet"), device("iPhone"; "phone")]),
     runtime("iOS"; "27.2.1"; "tablet-build"; [device("iPad"; "tablet")]),
     runtime("iOS"; "27.10"; "newest"; [device("iPhone"; "new-phone")]),
     runtime("iOS"; "27.2"; "other"; [device("iPhone"; "other-phone")]),
     runtime("iOS"; "28.0"; "tablet"; [device("iPad"; "new-tablet")]),
     (runtime("iOS"; "29.0"; "unavailable"; [device("iPhone"; "unavailable-phone")]) | .isAvailable = false),
     runtime("tvOS"; "26.0"; "tv-build"; [device("Apple TV"; "tv")])]
    | {runtimes: .}
' > "$tmp_dir/all.json"
cp "$tmp_dir/all.json" "$tmp_dir/inventory"
echo '{}' > "$tmp_dir/matches"
for sdk in iphoneos iphonesimulator appletvos appletvsimulator; do echo 27.2 > "$tmp_dir/sdks/$sdk"; done

# verify.sh requires plutil for the live fault rig. Preflight itself must not invoke it.
cat > "$tmp_dir/bin/plutil" <<'STUB'
#!/bin/bash
echo "Unexpected plutil arguments: $*" >&2
exit 2
STUB
cat > "$tmp_dir/bin/xcrun" <<'STUB'
#!/bin/bash
set -eu
bad_args() { echo "Unexpected xcrun arguments: $*" >&2; exit 2; }
echo "$*" >> "$FIXTURE/calls"
if [[ $1 == --sdk && $# == 3 && $3 == --show-sdk-version ]]; then
    cat "$FIXTURE/sdks/$2"
    exit
fi
case "$*" in
    'simctl runtime match list -j') cat "$FIXTURE/matches" ;;
    'simctl list runtimes --json') cat "$FIXTURE/inventory" ;;
    'simctl create '*)
        [[ $# == 5 ]] || bad_args "$@"
        printf '%s\n' "$3" "$4" "$5" > "$FIXTURE/created"
        echo fixture-udid ;;
    'simctl boot fixture-udid'|'simctl bootstatus fixture-udid -b'|'simctl shutdown fixture-udid'|'simctl delete fixture-udid') ;;
    'simctl getenv fixture-udid SIMULATOR_RUNTIME_BUILD_VERSION')
        if [[ ${GETENV_FAIL:-0} == 1 ]]; then echo 'simctl fixture read error' >&2; exit 7; fi
        echo "${BOOTED_BUILD:?}" ;;
    *) bad_args "$@" ;;
esac
STUB
cat > "$tmp_dir/bin/swift" <<'STUB'
#!/bin/bash
set -eu
if [[ $1 == package && $2 == --package-path && $3 == "$FIXTURE/fixture checkout/PartyKit" && $4 == dump-package ]]; then
    cat "$FIXTURE/package.json"
    exit
fi
echo "swift $*" >> "$FIXTURE/suites"
if [[ $1 == build && ${STOP_BEFORE_RIG:-0} == 1 ]]; then exit 73; fi
STUB
cat > "$tmp_dir/bin/xcodebuild" <<'STUB'
#!/bin/bash
set -eu
if [[ $1 != -project ]]; then
    echo "xcodebuild $*" >> "$FIXTURE/suites"
    exit
fi
[[ $2 == "$FIXTURE/fixture checkout/PartyBox.xcodeproj" ]] || { echo "Unexpected project: $2" >&2; exit 2; }
shift 2
targets=()
while [[ $1 == -target ]]; do targets+=("$2"); shift 2; done
[[ $1 == -configuration && $3 == -sdk && ${*:5} == '-disableAutomaticPackageResolution -showBuildSettings -json' ]] || {
    echo "Unexpected build settings arguments: $*" >&2; exit 2;
}
echo "$2 $4 ${targets[*]}" >> "$FIXTURE/queries"
jq --arg config "$2" '.[$config] as $settings | [$ARGS.positional[] | select($settings[.] != null)
    | {target: ., buildSettings: $settings[.]}]' "$FIXTURE/settings" --args "${targets[@]}"
STUB
chmod +x "$tmp_dir/bin/"*
# Stop a successful normal preflight at its first suite, before it launches nested tests.
cat > "$checkout/scripts/tests/simulator-selection-test.sh" <<'STUB'
echo simulator-selection >> "$FIXTURE/suites"
exit 73
STUB

run_gate() {
    local expected_status=$1 profile=$2 status=0
    : > "$tmp_dir/calls"
    : > "$tmp_dir/created"
    : > "$tmp_dir/suites"
    : > "$tmp_dir/queries"
    PARTYBOX_ARTIFACT_DIR="$(mktemp -d "$tmp_dir/gate.XXXXXXXX")/run label"
    mkdir -p "$PARTYBOX_ARTIFACT_DIR"
    : > "$PARTYBOX_ARTIFACT_DIR/simulators.log"
    bash "$checkout/scripts/verify.sh" "$profile" > "$tmp_dir/stdout" 2> "$tmp_dir/stderr" || status=$?
    if [[ $status != "$expected_status" ]]; then
        cat "$tmp_dir/stdout" "$tmp_dir/stderr" >&2
        fail "$profile returned $status, expected $expected_status"
    fi
}

expect_preflight_failure() {
    run_gate 1 "${2:-normal}"
    grep -Fqx -- "$1" "$tmp_dir/stderr" || { cat "$tmp_dir/stderr" >&2; fail "Missing diagnostic: $1"; }
    [[ ! -s "$tmp_dir/created" ]] || fail "Unexpected device creation: $(cat "$tmp_dir/created")"
    [[ ! -s "$tmp_dir/suites" ]] || fail "Suites started before preflight passed: $(cat "$tmp_dir/suites")"
    [[ ! -s "$tmp_dir/stdout" ]] || fail "Unexpected preflight stdout: $(cat "$tmp_dir/stdout")"
}

expect_creation() {
    local device=$1 path=$2 expected
    expected="$(printf '%s\n' 'PartyBox Verify iPhone run label' "$device" "$path")"
    [[ $(cat "$tmp_dir/created") == "$expected" ]] || fail "Expected create arguments [$expected], got [$(cat "$tmp_dir/created")]"
    [[ $(sed -n '/^simctl delete /p' "$tmp_dir/calls") == 'simctl delete fixture-udid' ]] || fail 'Wrong simulator cleanup'
}

# This checks numerical ordering, including a runtime newer than the stub SDK.
export BOOTED_BUILD=newest
run_gate 0 asan
expect_creation new-phone '/Runtime Builds/newest/iOS 27.10.simruntime'

# The standalone entry point prints only the new UDID and passes the bundle path as one argument.
udid="$(bash "$checkout/scripts/create-verification-simulator.sh" tvOS)"
[[ $udid == fixture-udid ]] || fail "Unexpected standalone stdout: $udid"
[[ $(sed -n '1p' "$tmp_dir/created") =~ ^PartyBox\ Verify\ Apple\ TV\ [0-9]+$ ]] || fail 'Wrong standalone Apple TV name'
[[ $(sed -n '2p' "$tmp_dir/created") == tv ]] || fail 'Wrong standalone Apple TV model'
[[ $(sed -n '3p' "$tmp_dir/created") == '/Runtime Builds/tv-build/tvOS 26.0.simruntime' ]] || fail 'Wrong standalone tvOS runtime'

jq 'del(.runtimes[] | select(.version == "27.10" or .version == "27.2" or .version == "26.0"))' \
    "$tmp_dir/all.json" > "$tmp_dir/inventory"
export BOOTED_BUILD=floor
run_gate 0 asan
expect_creation floor-phone '/Runtime Builds/floor/iOS 27.0.simruntime'
if grep -Eq 'appletv' "$tmp_dir/calls"; then fail 'An iOS-only profile requested a tvOS SDK'; fi
expect_preflight_failure 'No eligible Apple TV simulator for tvOS 26.0 or later.'

jq '.runtimes |= map(select(.version == "27.2.1"))' "$tmp_dir/all.json" > "$tmp_dir/duplicates"
cp "$tmp_dir/duplicates" "$tmp_dir/inventory"
echo '{"appletvos27.2":{"chosenRuntimeBuild":"phone-build"},"iphoneos27.0":{"chosenRuntimeBuild":"phone-build"}}' > "$tmp_dir/matches"
expect_preflight_failure 'iOS 27.2.1 builds phone-build, tablet-build have no common iPhone model.' asan
echo '{"iphoneos27.2":{"chosenRuntimeBuild":"tablet-build"}}' > "$tmp_dir/matches"
expect_preflight_failure 'iOS 27.2.1 mapped build tablet-build has no iPhone model.' tsan
echo '{"iphoneos27.2":{"chosenRuntimeBuild":"phone-build"}}' > "$tmp_dir/matches"
for order in '.' 'reverse'; do
    jq ".runtimes |= $order" "$tmp_dir/duplicates" > "$tmp_dir/inventory"
    BOOTED_BUILD=phone-build run_gate 0 asan
    expect_creation phone '/Runtime Builds/phone-build/iOS 27.2.1.simruntime'
done
BOOTED_BUILD=tablet-build run_gate 1 asan
grep -Fq 'booted build tablet-build. Expected: phone-build.' "$tmp_dir/stderr" || fail 'Missing mapped build mismatch'
[[ ! -s "$tmp_dir/suites" ]] || fail 'A test ran on a sibling of the mapped build'
expect_creation phone '/Runtime Builds/phone-build/iOS 27.2.1.simruntime'

# The active SDK points at an uninstalled build. Only models in both installed builds are eligible.
echo '{"iphoneos27.2":{"chosenRuntimeBuild":"uninstalled"}}' > "$tmp_dir/matches"
jq '.runtimes[] |= (.supportedDeviceTypes +=
    (if .buildversion == "phone-build" then ["shared-a","shared-b"] else ["shared-b","shared-a"] end
     | map({productFamily:"iPhone", identifier:.})))' "$tmp_dir/duplicates" > "$tmp_dir/shared"
runtime_id=com.apple.CoreSimulator.SimRuntime.iOS-27-2-1
for build in phone-build tablet-build; do
    if [[ $build == phone-build ]]; then cp "$tmp_dir/shared" "$tmp_dir/inventory"
    else jq '.runtimes |= reverse' "$tmp_dir/shared" > "$tmp_dir/inventory"; fi
    BOOTED_BUILD="$build" run_gate 0 asan
    expect_creation shared-a "$runtime_id"
    grep -Fqx "PartyBox Verify iPhone run label (booted runtime build $build, UDID fixture-udid)" \
        "$PARTYBOX_ARTIFACT_DIR/simulators.log" || fail "Missing booted build $build in simulator log"
done
BOOTED_BUILD=unknown run_gate 1 asan
grep -Fq 'booted build unknown. Expected: phone-build, tablet-build.' "$tmp_dir/stderr" || fail 'Missing build-set mismatch'
[[ ! -s "$tmp_dir/suites" ]] || fail 'A test ran on an unexpected build'
expect_creation shared-a "$runtime_id"
GETENV_FAIL=1 run_gate 1 asan
grep -Fxq 'simctl fixture read error' "$tmp_dir/stderr" || fail 'Lost original simctl error'
grep -Fq 'SIMULATOR_RUNTIME_BUILD_VERSION for PartyBox Verify iPhone run label (fixture-udid). Expected: phone-build, tablet-build.' \
    "$tmp_dir/stderr" || fail 'Missing context for the failed build query'
[[ ! -s "$tmp_dir/suites" ]] || fail 'A test ran after the build query failed'
expect_creation shared-a "$runtime_id"

cp "$tmp_dir/all.json" "$tmp_dir/inventory"
jq '.Debug["PartyBox Controller"].IPHONEOS_DEPLOYMENT_TARGET = "28.0"' "$tmp_dir/original-settings" > "$settings"
echo 28.0 > "$tmp_dir/sdks/iphonesimulator"
expect_preflight_failure 'iOS 28.0 build tablet has no iPhone model.'
cp "$tmp_dir/original-settings" "$settings"

echo 26.9 > "$tmp_dir/sdks/iphonesimulator"
expect_preflight_failure 'The iphonesimulator SDK is 26.9. Verification requires version 27.0 or later.'
PARTYBOX_IOS_DESTINATION='id=caller' run_gate 0 asan
[[ ! -s "$tmp_dir/calls" && ! -s "$tmp_dir/queries" ]] || fail 'An ID-only test destination caused an SDK lookup or simulator command'
grep -Fq -- '-destination id=caller ' "$tmp_dir/suites" || fail 'Xcode did not receive the ID-only destination'
PARTYBOX_IOS_DESTINATION='platform=iOS,id=caller' run_gate 0 asan
[[ $(cat "$tmp_dir/calls") == '--sdk iphoneos --show-sdk-version' ]] || fail 'A physical override should check only the device SDK'
PARTYBOX_IOS_DESTINATION='id=caller,platform=iOS Simulator' \
    expect_preflight_failure 'The iphonesimulator SDK is 26.9. Verification requires version 27.0 or later.' tsan
for destination in 'generic/platform=iOS' 'generic/platform=iOS Simulator'; do
    PARTYBOX_IOS_DESTINATION="$destination" \
        expect_preflight_failure 'A generic iOS destination cannot run tests. Choose a concrete device or simulator.' asan
    [[ ! -s "$tmp_dir/calls" ]] || fail 'Generic destination caused an SDK lookup or simulator command'
done
echo 27.2 > "$tmp_dir/sdks/iphonesimulator"
echo 27.0 > "$tmp_dir/sdks/iphoneos"
expect_preflight_failure 'The iphoneos SDK is 27.0. Verification requires version 27.2 or later.' all
echo 27.2 > "$tmp_dir/sdks/iphoneos"

mv "$tmp_dir/sdks/iphoneos" "$tmp_dir/hidden-sdk"
PARTYBOX_IOS_DESTINATION='platform=iOS Simulator,id=caller' \
    expect_preflight_failure 'Missing iphoneos SDK. Verification requires version 27.2 or later.'
PARTYBOX_IOS_DESTINATION='id=caller' \
    expect_preflight_failure 'Missing iphoneos SDK. Verification requires version 27.2 or later.'
mv "$tmp_dir/hidden-sdk" "$tmp_dir/sdks/iphoneos"

jq 'del(.runtimes[] | select(.version | startswith("27.")))' "$tmp_dir/all.json" > "$tmp_dir/inventory"
expect_preflight_failure 'No eligible iPhone simulator for iOS 27.0 or later.'
PARTYBOX_IOS_DESTINATION='platform=iOS Simulator,id=caller' run_gate 73 normal
[[ ! -s "$tmp_dir/created" ]] || fail 'Preflight created an overridden or deferred simulator'
grep -Fqx 'simulator-selection' "$tmp_dir/suites" || fail 'Valid tvOS 26.0 and explicit iOS destination did not reach the first suite'

# The Soak plan contains unit tests only. Normal and all include UI tests.
cp "$tmp_dir/all.json" "$tmp_dir/inventory"
jq '.Debug["PartyBox ControllerTests"].IPHONEOS_DEPLOYMENT_TARGET = "27.2"
    | .Debug["PartyBox ControllerUITests"].IPHONEOS_DEPLOYMENT_TARGET = "27.10"' \
    "$tmp_dir/original-settings" > "$settings"
for profile in normal all; do
    expect_preflight_failure 'The iphonesimulator SDK is 27.2. Verification requires version 27.10 or later.' "$profile"
done
BOOTED_BUILD=newest STOP_BEFORE_RIG=1 run_gate 73 soak
grep -Fxq 'Debug iphonesimulator PartyBox Controller PartyBox ControllerTests' "$tmp_dir/queries" || fail 'Unexpected Soak targets'
echo 27.10 > "$tmp_dir/sdks/iphonesimulator"
run_gate 73 normal
[[ $(wc -l < "$tmp_dir/queries") -eq 4 ]] || fail 'Expected one settings query per platform and configuration'
grep -Fxq 'Release iphoneos PartyBox Controller' "$tmp_dir/queries" || fail 'Release should resolve the app alone'
echo 27.2 > "$tmp_dir/sdks/iphonesimulator"
cp "$tmp_dir/original-settings" "$settings"

# A target unique to ASan participates in all, unless the test plan disables it.
plan="$checkout/TestPlans/PartyBoxController-ASan.xctestplan"
jq '.testTargets += [{target:{name:"Extra Tests"},enabled:false}]' "$scripts_dir/../TestPlans/PartyBoxController-ASan.xctestplan" > "$plan"
run_gate 73 all
jq '.testTargets[-1].enabled = true' "$plan" > "$tmp_dir/enabled-plan"
cp "$tmp_dir/enabled-plan" "$plan"
run_gate 73 normal
expect_preflight_failure 'Cannot resolve IPHONEOS_DEPLOYMENT_TARGET for Extra Tests (Debug, iphonesimulator).' all

echo '{"platforms":[{"platformName":"tvos","version":"27.1"}]}' > "$tmp_dir/package.json"
expect_preflight_failure 'No eligible Apple TV simulator for tvOS 27.1 or later.'
if bash "$checkout/scripts/create-verification-simulator.sh" tvOS > "$tmp_dir/stdout" 2> "$tmp_dir/stderr"; then
    fail 'Standalone tvOS creation ignored the package minimum'
fi
grep -Fxq 'No eligible Apple TV simulator for tvOS 27.1 or later.' "$tmp_dir/stderr" || fail 'Standalone tvOS did not use the Normal floor'
echo '{"platforms":[]}' > "$tmp_dir/package.json"
expect_preflight_failure 'Cannot resolve TVOS_DEPLOYMENT_TARGET for PartyKit (Debug, appletvsimulator).'

jq 'del(.Debug["PartyBox Controller"].IPHONEOS_DEPLOYMENT_TARGET)' "$tmp_dir/original-settings" > "$settings"
expect_preflight_failure 'Cannot resolve IPHONEOS_DEPLOYMENT_TARGET for PartyBox Controller (Debug, iphonesimulator).'
echo 'Simulator selection tests passed'
