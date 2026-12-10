#!/bin/bash
set -euo pipefail

verification_test_targets() {
    local root=$1 app=$2 profile=$3 plan
    local -a plans files
    case "$profile" in
        normal|create) plans=(Normal) ;;
        asan) plans=(ASan) ;;
        tsan) plans=(TSan) ;;
        soak) plans=(Soak) ;;
        all)
            plans=(Normal)
            if [[ $app == 'PartyBox Controller' ]]; then plans+=(ASan TSan Soak); fi ;;
        *) echo "Unknown verification profile: $profile" >&2; return 1 ;;
    esac
    files=()
    for plan in "${plans[@]}"; do
        files+=("$root/TestPlans/${app// /}-$plan.xctestplan")
    done
    jq -scr --arg app "$app" '
        [$app, (.[] | .testTargets[] | select(.enabled != false)
            | .target.name // error("Missing enabled test target name"))] | unique[]' "${files[@]}"
}

# Ask Xcode once for the exact targets. Scheme-wide settings can include disabled test bundles.
deployment_floor() {
    local project=$1 sdk=$2 configuration=$3 setting=$4 targets=$5 package_floor=${6:-}
    local target settings
    local -a args=()
    while IFS= read -r target; do args+=(-target "$target"); done <<< "$targets"
    if ! settings="$(xcodebuild -project "$project" "${args[@]}" -configuration "$configuration" \
        -sdk "$sdk" -disableAutomaticPackageResolution -showBuildSettings -json)"; then
        echo "Cannot query $setting for ${targets//$'\n'/, } ($configuration, $sdk)." >&2
        return 1
    fi
    jq -er --arg targets "$targets" --arg setting "$setting" --arg context "$configuration, $sdk" \
        --arg package "$package_floor" '
        def version($target):
            if type == "string" and test("^[0-9]+(\\.[0-9]+){0,2}$") then .
            else "Cannot resolve \($setting) for \($target) (\($context)).\n" | halt_error(1) end;
        INDEX(.[]; .target) as $settings
        | [($targets | split("\n")[]) as $target | $settings[$target].buildSettings[$setting] | version($target)]
        + [select($package != "") | $package | version("PartyKit")]
        | max_by((split(".") | map(tonumber)) + [0, 0] | .[:3])
    ' <<< "$settings"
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
    local platform=$1 destination=$2 profile=$3 root=$4
    local target setting family device_sdk simulator_sdk debug_sdk debug_floor release_floor sdk_version mapped_build targets package_floor
    case "$platform" in
        iOS) target='PartyBox Controller'; setting=IPHONEOS_DEPLOYMENT_TARGET; family=iPhone
             device_sdk=iphoneos; simulator_sdk=iphonesimulator ;;
        tvOS) target=PartyBox; setting=TVOS_DEPLOYMENT_TARGET; family='Apple TV'
              device_sdk=appletvos; simulator_sdk=appletvsimulator ;;
        *) echo "Unknown verification platform: $platform" >&2; return 2 ;;
    esac
    local project="$root/PartyBox.xcodeproj"
    case ",$destination," in
        ,generic/*)
            echo "A generic $platform destination cannot run tests. Choose a concrete device or simulator." >&2
            return 1 ;;
        *",platform=$platform,"*) debug_sdk=$device_sdk ;;
        ,,|*",platform=$platform Simulator,"*) debug_sdk=$simulator_sdk ;;
        *) debug_sdk="" ;; # Xcode resolves an ID-only override.
    esac
    if [[ -n $debug_sdk ]]; then
        targets="$(verification_test_targets "$root" "$target" "$profile")" || return 1
        package_floor=""
        if [[ $platform == tvOS && ( $profile == normal || $profile == all || $profile == create ) ]]; then
            # Normal also runs PartyGamesTests using the separate PartyKit-Package scheme.
            if ! package_floor="$(swift package --package-path "$root/PartyKit" dump-package \
                | jq -er 'first(.platforms[] | select(.platformName == "tvos") | .version) | strings | select(length > 0)')"; then
                echo "Cannot resolve $setting for PartyKit (Debug, $debug_sdk)." >&2
                return 1
            fi
        fi
        debug_floor="$(deployment_floor "$project" "$debug_sdk" Debug "$setting" "$targets" "$package_floor")" || return 1
        if [[ $profile != create ]]; then require_sdk "$debug_sdk" "$debug_floor" || return 1; fi
    fi
    if [[ $profile == normal || $profile == all ]]; then
        release_floor="$(deployment_floor "$project" "$device_sdk" Release "$setting" "$target")" || return 1
        require_sdk "$device_sdk" "$release_floor" || return 1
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
    selection="$(prepare_verification_platform "${1:?Expected iOS or tvOS}" "" create "$root_dir")"
    family="$(jq -er '.family' <<< "$selection")"
    create_verification_simulator "PartyBox Verify $family $$" "$selection"
fi
