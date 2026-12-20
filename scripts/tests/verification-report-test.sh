#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT_DIR/scripts/verification-report.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export PROFILE=normal

# Run the same unguarded stage and EXIT trap used by the real gate. Putting
# the stage inside an if or || expression would disable Bash's errexit.
attempt() {
    local expected=$1
    shift
    local actual
    set +e
    (
        set -e
        ARTIFACT_DIR="$scratch/artifacts with spaces"
        mkdir -p "$ARTIFACT_DIR"
        initialize_report
        echo "$REPORT" > "$scratch/latest"
        trap 'finish_report "$?"' EXIT
        if [[ $1 == evidence ]]; then
            echo "testLiveConnectionThroughFaultRig $2" > "$ARTIFACT_DIR/ios-normal.log"
            require_evidence live-controller 'testLiveConnectionThroughFaultRig.*passed' ios-normal
        else
            run_logged partynet-tests "$@"
        fi
    ) > "$scratch/output" 2>&1
    actual=$?
    set -e
    if [[ $actual != "$expected" ]]; then
        cat "$scratch/output" >&2
        echo "Expected $expected, got $actual" >&2
        exit 1
    fi
    latest="$(cat "$scratch/latest")"
}

assert_row() {
    awk -F '\t' -v stage="$1" -v result="$2" -v code="$3" '
        $3 == stage && $4 == result && $5 == code {count++}
        END {exit count != 1}
    ' "$latest"
}

attempt 17 /bin/bash -c 'echo "test failed"; exit 17'
assert_row partynet-tests failed 17
assert_row macos-normal blocked -
first="$(dirname "$latest")/first-failure.tsv"
cp "$first" "$scratch/expected"
grep -Fq 'test failed' "$(cut -f7 "$first")"
grep -Fq '/bin/bash' "$first"
attempt 124 python3 "$ROOT_DIR/scripts/run-test-with-deadline.py" fixture 1 /bin/sleep 5
assert_row partynet-tests deadline 124
assert_row live-controller blocked -
attempt 0 /usr/bin/true
assert_row partynet-tests passed 0
assert_row live-controller skipped -
cmp "$first" "$scratch/expected"
grep -Fq 'test failed' "$(cut -f7 "$first")"

# A successful Xcode command with a skipped integration is insufficient.
attempt 1 evidence skipped
assert_row live-controller failed 1
attempt 0 evidence passed
assert_row live-controller passed 0
# Use a separate shell so the signal targets only the gate. Teardown must see the
# completed report and finish even if the user sends a second signal.
for signal in HUP INT QUIT TERM; do
    case $signal in
        HUP) expected=129 ;;
        INT) expected=130 ;;
        QUIT) expected=131 ;;
        TERM) expected=143 ;;
    esac
    dir="$scratch/$signal"
    mkdir "$dir"
    actual=0
    /bin/bash -euo pipefail -s -- "$ROOT_DIR" "$dir" "$signal" > "$scratch/output" 2>&1 <<'GATE' || actual=$?
ROOT_DIR=$1
ARTIFACT_DIR=$2
source "$ROOT_DIR/scripts/verification-report.sh"
teardown_verification() {
    test -s "$ARTIFACT_DIR/first-failure.tsv"
    kill -TERM "$$"
    echo done > "$ARTIFACT_DIR/teardown"
}
install_verification_traps
initialize_report
run_logged tvos-partygames /bin/bash -c 'echo running; kill -s "$1" "$2"' stage "$3" "$$"
GATE
    if [[ $actual != "$expected" ]]; then
        cat "$scratch/output" >&2
        echo "Expected $expected for $signal, got $actual" >&2
        exit 1
    fi
    latest="$dir/stages.tsv"
    assert_row tvos-partygames signal-or-exit "$expected"
    assert_row live-controller blocked -
    [[ $(cut -f3 "$dir/first-failure.tsv") == tvos-partygames ]]
    grep -Fq running "$(cut -f7 "$dir/first-failure.tsv")"
    grep -Fq "done" "$dir/teardown"
done
echo "Stage reports preserve failures, deadlines, blocked stages and retries."
