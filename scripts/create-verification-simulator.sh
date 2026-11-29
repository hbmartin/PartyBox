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
    local target setting family device_sdk simulator_sdk debug_floor release_floor sdk_version mapped_build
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
            ,generic/*)
                echo "A generic $platform destination cannot run tests. Choose a concrete device or simulator." >&2
                return 1 ;;
            *",platform=$platform,"*) require_sdk "$device_sdk" "$debug_floor" || return 1 ;;
            ,,|*",platform=$platform Simulator,"*) require_sdk "$simulator_sdk" "$debug_floor" || return 1 ;;
            # An ID alone can refer to a simulator or a physical device. Xcode resolves it.
        esac
        if [[ $profile == normal || $profile == all ]]; then
            release_floor="$(deployment_target "$target" Release "$setting" <<< "$project_json")" || return 1
            require_sdk "$device_sdk" "$release_floor" || return 1
        fi
    fi
    [[ -z $destination ]] || return 0

    # Simulator-only profiles also work without a device SDK or its preferred runtime build.
    sdk_version="$(xcrun --sdk "$device_sdk" --show-sdk-version 2>/dev/null)" || sdk_version=""
    mapped_build="$(xcrun simctl runtime match list -j | jq -r --arg sdk "$device_sdk$sdk_version" \
        '.[$sdk].chosenRuntimeBuild // ""')" || return 1
    xcrun simctl list runtimes --json | jq -cer --arg mapped_build "$mapped_build" \
        --arg platform "$platform" --arg family "$family" --arg minimum "$debug_floor" \
        -f "$(dirname "${BASH_SOURCE[0]}")/select-verification-runtime.jq"
}

create_verification_simulator() {
    local name=$1 selection=$2 device runtime
    device="$(jq -er '.device' <<< "$selection")" || return 1
    runtime="$(jq -er '.runtime' <<< "$selection")" || return 1
    xcrun simctl create "$name" "$device" "$runtime"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    root_dir="$(cd "$(dirname "$0")/.." && pwd)"
    project_json="$(plutil -convert json -o - "$root_dir/PartyBox.xcodeproj/project.pbxproj")"
    selection="$(prepare_verification_platform "${1:?Expected iOS or tvOS}" "" create "$project_json")"
    family="$(jq -er '.family' <<< "$selection")"
    create_verification_simulator "PartyBox Verify $family $$" "$selection"
fi
