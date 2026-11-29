#!/bin/bash
set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export PATH="$tmp_dir:$PATH"
export INVENTORY="$tmp_dir/runtimes.json" CREATED="$tmp_dir/created"

# Keep device creation observable while running the same selector as the normal gate.
cat > "$tmp_dir/xcrun" <<'STUB'
#!/bin/bash
set -euo pipefail
case "$1 $2" in
    'simctl list') [[ "$3 $4" == 'runtimes --json' ]]; cat "$INVENTORY" ;;
    'simctl create') printf '%s\n' "$4 $5" >> "$CREATED"; echo fixture-udid ;;
    *) exit 2 ;;
esac
STUB
chmod +x "$tmp_dir/xcrun"

jq -n '
    def device($family; $id): {productFamily: $family, identifier: $id};
    def runtime($os; $version; $devices): {
        identifier: ("com.apple.CoreSimulator.SimRuntime." + $os + "-" + ($version | gsub("\\."; "-"))),
        version: $version, isAvailable: true, supportedDeviceTypes: $devices
    };
    [runtime("iOS"; "15.5"; [device("iPhone"; "ipod")]),
     runtime("iOS"; "18.6"; [device("iPhone"; "old-phone")]),
     runtime("iOS"; "26.9"; [device("iPhone"; "previous-phone")]),
     runtime("iOS"; "27.0"; [device("iPad"; "tablet"), device("iPhone"; "phone")]),
     runtime("iOS"; "27.10"; [device("iPhone"; "new-phone")]),
     runtime("iOS"; "27.2"; [device("iPhone"; "other-phone")]),
     runtime("iOS"; "28.0"; [device("iPad"; "new-tablet")]),
     (runtime("iOS"; "29.0"; [device("iPhone"; "unavailable-phone")]) | .isAvailable = false),
     runtime("tvOS"; "26.0"; [device("Apple TV"; "tv")])]
    | {runtimes: .}
' > "$tmp_dir/all.json"

expect_creation() {
    local platform=$1 device=$2 runtime=$3 udid
    : > "$CREATED"
    udid="$(bash "$scripts_dir/create-verification-simulator.sh" "$platform")"
    [[ "$udid" == fixture-udid && "$(cat "$CREATED")" == "$device com.apple.CoreSimulator.SimRuntime.$runtime" ]] || {
        echo "Expected $platform to create $device on $runtime, got $(cat "$CREATED")" >&2
        exit 1
    }
}

cp "$tmp_dir/all.json" "$INVENTORY"
expect_creation iOS new-phone iOS-27-10
expect_creation tvOS tv tvOS-26-0

jq 'del(.runtimes[] | select(.version == "27.10" or .version == "27.2"))' "$tmp_dir/all.json" > "$INVENTORY"
expect_creation iOS phone iOS-27-0

jq 'del(.runtimes[] | select(.version | startswith("27.")))' "$tmp_dir/all.json" > "$INVENTORY"
: > "$CREATED"
if bash "$scripts_dir/create-verification-simulator.sh" iOS > "$tmp_dir/stdout" 2> "$tmp_dir/stderr"; then
    echo "Expected simulator selection to fail without a supported iPhone runtime" >&2
    exit 1
fi
[[ ! -s "$CREATED" && ! -s "$tmp_dir/stdout" ]]
grep -Fx 'No available iOS runtime 27.0 or later supports an iPhone simulator.' "$tmp_dir/stderr"
echo "Simulator selection tests passed"
