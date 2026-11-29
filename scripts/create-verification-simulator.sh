#!/bin/bash
set -euo pipefail

deployment_target() {
    local target=$1 configuration=$2 setting=$3 minimum
    if ! minimum="$(jq -er --arg target "$target" --arg config "$configuration" --arg setting "$setting" '
        .objects as $objects
        | .objects[] | select(.isa == "PBXNativeTarget" and .name == $target)
        | $objects[.buildConfigurationList].buildConfigurations[] | $objects[.]
        | select(.name == $config) | .buildSettings[$setting] | strings
        | select(test("^[0-9]+(\\.[0-9]+){0,2}$"))
    ')"; then
        echo "Cannot read $setting for $target ($configuration) in project.pbxproj." >&2
        return 1
    fi
    printf '%s\n' "$minimum"
}

require_sdk() {
    local sdk=$1 minimum=$2 installed
    installed="$(xcrun --sdk "$sdk" --show-sdk-version)" || {
        echo "Missing $sdk SDK. Verification requires version $minimum or later." >&2
        return 1
    }
    if ! jq -en --arg sdk "$installed" --arg floor "$minimum" '
        def parts: (split(".") | map(tonumber)) + [0, 0] | .[:3];
        ($sdk | parts) >= ($floor | parts)
    ' >/dev/null; then
        echo "The $sdk SDK is $installed. Verification requires version $minimum or later." >&2
        return 1
    fi
}

# Print the selected runtime and device together. An explicit destination needs only SDK checks.
prepare_verification_platform() {
    local platform=$1 destination=$2 profile=$3 project_json=$4
    local target setting family device_sdk simulator_sdk debug_floor release_floor matches selection
    case "$platform" in
        iOS) target='PartyBox Controller'; setting=IPHONEOS_DEPLOYMENT_TARGET; family=iPhone
             device_sdk=iphoneos; simulator_sdk=iphonesimulator ;;
        tvOS) target=PartyBox; setting=TVOS_DEPLOYMENT_TARGET; family='Apple TV'
              device_sdk=appletvos; simulator_sdk=appletvsimulator ;;
        *) echo "Unknown verification platform: $platform" >&2; return 2 ;;
    esac
    debug_floor="$(deployment_target "$target" Debug "$setting" <<< "$project_json")" || return 1
    if [[ $profile != create ]]; then
        case ",$destination," in
            *",platform=$platform,"*) require_sdk "$device_sdk" "$debug_floor" || return 1 ;;
            *) require_sdk "$simulator_sdk" "$debug_floor" || return 1 ;;
        esac
        if [[ $profile == normal || $profile == all ]]; then
            release_floor="$(deployment_target "$target" Release "$setting" <<< "$project_json")" || return 1
            require_sdk "$device_sdk" "$release_floor" || return 1
        fi
    fi
    [[ -z $destination ]] || return 0

    matches="$(xcrun simctl runtime match list -j)" || return 1
    selection="$(xcrun simctl list runtimes --json | jq -cr --argjson matches "$matches" \
        --arg platform "$platform" --arg sdk "$device_sdk" --arg family "$family" --arg minimum "$debug_floor" '
        def parts: (split(".") | map(tonumber)) + [0, 0] | .[:3];
        # An SDK mapping applies only when its chosen build is actually installed.
        def matched_builds:
            $matches[$sdk + .[0].version].chosenRuntimeBuild as $build
            | if any(.[]; .buildversion == $build) then map(select(.buildversion == $build)) else . end;
        [.runtimes[] | select(.isAvailable and
            (.identifier | startswith("com.apple.CoreSimulator.SimRuntime." + $platform + "-")) and
            ((.version | parts) >= ($minimum | parts)))]
        | group_by(.identifier) | sort_by(.[0].version | parts) | reverse
        | first(.[] | matched_builds | reverse[] | select(.bundlePath and .buildversion) as $runtime | $runtime.supportedDeviceTypes[]?
                | select(.productFamily == $family)
                | {family: $family, device: .identifier, path: $runtime.bundlePath, build: $runtime.buildversion})
        // empty
    ')" || return 1
    if [[ -z $selection ]]; then
        echo "No available $platform runtime $debug_floor or later supports an $family simulator." >&2
        return 1
    fi
    printf '%s\n' "$selection"
}

create_verification_simulator() {
    local name=$1 selection=$2 device runtime_path
    device="$(jq -er '.device' <<< "$selection")" || return 1
    runtime_path="$(jq -er '.path' <<< "$selection")" || return 1
    xcrun simctl create "$name" "$device" "$runtime_path"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    root_dir="$(cd "$(dirname "$0")/.." && pwd)"
    project_json="$(plutil -convert json -o - "$root_dir/PartyBox.xcodeproj/project.pbxproj")"
    selection="$(prepare_verification_platform "${1:?Expected iOS or tvOS}" "" create "$project_json")"
    family="$(jq -er '.family' <<< "$selection")"
    create_verification_simulator "PartyBox Verify $family $$" "$selection"
fi
