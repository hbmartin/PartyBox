#!/bin/bash
set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
checkout="$tmp_dir/fixture checkout"
mkdir -p "$checkout/scripts/tests" "$checkout/PartyBox.xcodeproj" "$tmp_dir/bin" "$tmp_dir/sdks"
cp "$scripts_dir/verify.sh" "$scripts_dir/create-verification-simulator.sh" "$checkout/scripts/"
export PATH="$tmp_dir/bin:$PATH" FIXTURE="$tmp_dir" PARTYBOX_ARTIFACT_DIR="$tmp_dir/run label"
unset PARTYBOX_IOS_DESTINATION PARTYBOX_TVOS_DESTINATION
project="$checkout/PartyBox.xcodeproj/project.pbxproj"

fail() { echo "$*" >&2; exit 1; }

# Use the same target/configuration references as the Xcode project. The project-level floor is a decoy.
cat > "$project" <<'JSON'
{"objects":{
    "project":{"isa":"PBXProject","buildConfigurationList":"projectConfigs"},
    "projectConfigs":{"buildConfigurations":["projectDebug"]},
    "projectDebug":{"name":"Debug","buildSettings":{"TVOS_DEPLOYMENT_TARGET":"99.0"}},
    "controller":{"isa":"PBXNativeTarget","name":"PartyBox Controller","buildConfigurationList":"ios"},
    "host":{"isa":"PBXNativeTarget","name":"PartyBox","buildConfigurationList":"tvos"},
    "ios":{"buildConfigurations":["iosDebug","iosRelease"]},
    "tvos":{"buildConfigurations":["tvDebug","tvRelease"]},
    "iosDebug":{"name":"Debug","buildSettings":{"IPHONEOS_DEPLOYMENT_TARGET":"27.0"}},
    "iosRelease":{"name":"Release","buildSettings":{"IPHONEOS_DEPLOYMENT_TARGET":"27.2"}},
    "tvDebug":{"name":"Debug","buildSettings":{"TVOS_DEPLOYMENT_TARGET":"26.0"}},
    "tvRelease":{"name":"Release","buildSettings":{"TVOS_DEPLOYMENT_TARGET":"26.0"}}
}}
JSON
cp "$project" "$tmp_dir/original-project"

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
     runtime("iOS"; "27.0"; "phone-build"; [device("iPad"; "tablet"), device("iPhone"; "phone")]),
     runtime("iOS"; "27.0"; "tablet-build"; [device("iPad"; "tablet")]),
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

cat > "$tmp_dir/bin/plutil" <<'STUB'
#!/bin/bash
set -eu
[[ $# == 5 && "$1 $2 $3 $4" == '-convert json -o -' ]] || { echo "Unexpected plutil arguments: $*" >&2; exit 2; }
cat "$5"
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
    'simctl getenv fixture-udid SIMULATOR_RUNTIME_BUILD_VERSION') echo "${BOOTED_BUILD:?}" ;;
    *) bad_args "$@" ;;
esac
STUB
cat > "$tmp_dir/bin/swift" <<'STUB'
#!/bin/bash
echo "swift $*" >> "$FIXTURE/suites"
STUB
cp "$tmp_dir/bin/swift" "$tmp_dir/bin/xcodebuild"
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
    grep -Fqx 'simctl delete fixture-udid' "$tmp_dir/calls" || fail 'Owned simulator was left behind'
}

export BOOTED_BUILD=newest
run_gate 0 asan
expect_creation new-phone '/Runtime Builds/newest/iOS 27.10.simruntime'

jq 'del(.runtimes[] | select(.version == "27.10" or .version == "27.2" or .version == "26.0"))' \
    "$tmp_dir/all.json" > "$tmp_dir/inventory"
export BOOTED_BUILD=phone-build
run_gate 0 asan
expect_creation phone '/Runtime Builds/phone-build/iOS 27.0.simruntime'
grep -Fqx 'PartyBox Verify iPhone run label (runtime build phone-build, UDID fixture-udid)' \
    "$PARTYBOX_ARTIFACT_DIR/simulators.log" || fail 'Missing simulator metadata for this run'
if grep -Eq 'appletv' "$tmp_dir/calls"; then fail 'An iOS-only profile requested a tvOS SDK'; fi
expect_preflight_failure 'No available tvOS runtime 26.0 or later supports an Apple TV simulator.'

# A mapping can make a same-identifier build that only supports tablets the effective runtime.
echo '{"iphoneos27.0":{"chosenRuntimeBuild":"tablet-build"}}' > "$tmp_dir/matches"
expect_preflight_failure 'No available iOS runtime 27.0 or later supports an iPhone simulator.' tsan
echo '{}' > "$tmp_dir/matches"
BOOTED_BUILD=tablet-build run_gate 1 asan
grep -Fq 'booted build tablet-build. Expected phone-build.' "$tmp_dir/stderr" || fail 'Missing boot build mismatch'
[[ ! -s "$tmp_dir/suites" ]] || fail 'A test ran on the wrong runtime build'
expect_creation phone '/Runtime Builds/phone-build/iOS 27.0.simruntime'

cp "$tmp_dir/all.json" "$tmp_dir/inventory"
jq '.objects.iosDebug.buildSettings.IPHONEOS_DEPLOYMENT_TARGET = "28.0"' "$tmp_dir/original-project" > "$project"
echo 28.0 > "$tmp_dir/sdks/iphonesimulator"
expect_preflight_failure 'No available iOS runtime 28.0 or later supports an iPhone simulator.'
cp "$tmp_dir/original-project" "$project"

echo 26.9 > "$tmp_dir/sdks/iphonesimulator"
expect_preflight_failure 'The iphonesimulator SDK is 26.9. Verification requires version 27.0 or later.'
echo 27.2 > "$tmp_dir/sdks/iphonesimulator"
echo 27.0 > "$tmp_dir/sdks/iphoneos"
expect_preflight_failure 'The iphoneos SDK is 27.0. Verification requires version 27.2 or later.' all
echo 27.2 > "$tmp_dir/sdks/iphoneos"

mv "$tmp_dir/sdks/iphoneos" "$tmp_dir/hidden-sdk"
PARTYBOX_IOS_DESTINATION='platform=iOS Simulator,id=caller' \
    expect_preflight_failure 'Missing iphoneos SDK. Verification requires version 27.2 or later.'
mv "$tmp_dir/hidden-sdk" "$tmp_dir/sdks/iphoneos"

jq 'del(.runtimes[] | select(.version | startswith("27.")))' "$tmp_dir/all.json" > "$tmp_dir/inventory"
expect_preflight_failure 'No available iOS runtime 27.0 or later supports an iPhone simulator.'
PARTYBOX_IOS_DESTINATION='platform=iOS Simulator,id=caller' run_gate 73 normal
[[ ! -s "$tmp_dir/created" ]] || fail 'Preflight created an overridden or deferred simulator'
grep -Fqx 'simulator-selection' "$tmp_dir/suites" || fail 'Valid tvOS 26.0 and explicit iOS destination did not reach the first suite'

jq 'del(.objects.iosDebug.buildSettings.IPHONEOS_DEPLOYMENT_TARGET)' "$tmp_dir/original-project" > "$project"
expect_preflight_failure 'Cannot read IPHONEOS_DEPLOYMENT_TARGET for PartyBox Controller (Debug) in project.pbxproj.'
echo 'Simulator selection tests passed'
