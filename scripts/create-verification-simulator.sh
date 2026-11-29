#!/bin/bash
set -euo pipefail

platform=${1:?Expected iOS or tvOS}
case "$platform" in
    iOS)  family=iPhone; minimum=27.0 ;;
    tvOS) family="Apple TV"; minimum=26.0 ;;
    *) echo "Unknown simulator platform: $platform" >&2; exit 2 ;;
esac

selection="$(xcrun simctl list runtimes --json | jq -r \
    --arg platform "$platform" --arg family "$family" --arg minimum "$minimum" '
    def version_parts: (split(".") | map(tonumber)) + [0, 0] | .[:3];
    [.runtimes[] | select(.isAvailable and
        (.identifier | startswith("com.apple.CoreSimulator.SimRuntime." + $platform + "-")) and
        ((.version | version_parts) >= ($minimum | version_parts)))]
    | sort_by(.version | version_parts) | reverse
    | first(.[] | .identifier as $runtime | .supportedDeviceTypes[]?
            | select(.productFamily == $family) | [$runtime, .identifier] | @tsv) // empty
')"
if [[ -z "$selection" ]]; then
    echo "No available $platform runtime $minimum or later supports an $family simulator." >&2
    exit 1
fi

IFS=$'\t' read -r runtime device_type <<< "$selection"
xcrun simctl create "PartyBox Verify $family $$" "$device_type" "$runtime"
