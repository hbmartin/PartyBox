#!/bin/bash
# Sourced by verify.sh. Commands and logs are local artifacts, never uploaded automatically.

install_verification_traps() {
    trap 'finalize_verification "$?"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 131' QUIT
    trap 'exit 143' TERM
}

finalize_verification() {
    trap '' HUP INT QUIT TERM
    local status=$1
    if [[ -n ${REPORT:-} ]]; then
        finish_report "$status" || echo "Could not finalize $REPORT" >&2
        echo "Verification report: $REPORT" >&2
    fi
    teardown_verification
    exit "$status"
}

initialize_report() {
    ACTIVE_STAGE=""
    REPORT_ROOT="$ARTIFACT_DIR"
    # Keep the original run (including its xcresults) intact when a directory is reused.
    if [[ -e "$REPORT_ROOT/stages.tsv" ]]; then
        ARTIFACT_DIR="$(mktemp -d "$REPORT_ROOT/retry.XXXXXXXX")"
    fi
    REVISION="$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    printf 'revision\tprofile\tstage\tresult\tstatus\tseconds\tartifact\tcommand\n' > "$ARTIFACT_DIR/stages.tsv"
    PLAN=()
    case "$PROFILE" in
        normal|all)
            PLAN+=(simulator-selection golden-recording-safety verification-report watchdog
                partynet-tests forced-loss partynet-release-tests session-discovery session-target
                partykit-tests partykit-release-tests partyfault-tests macos-normal loopback
                tvos-normal tvos-partygames partybox-fault-build partyload-build ios-normal live-controller
                release-macos release-tvos release-ios partynet-release partykit-release partyfault-release)
            ;;
    esac
    local mode iteration
    for mode in asan tsan; do
        if [[ $PROFILE == "$mode" || $PROFILE == all ]]; then
            PLAN+=("partynet-$mode" "partykit-$mode" "macos-$mode" "ios-$mode")
        fi
    done
    if [[ $PROFILE == soak || $PROFILE == all ]]; then
        if [[ $PROFILE == soak ]]; then PLAN+=(partybox-fault-build partyload-build); fi
        PLAN+=(macos-soak ios-soak)
        for iteration in $(seq 1 "${PARTYBOX_SOAK_ITERATIONS:-25}"); do
            PLAN+=("partynet-soak-$iteration" "partykit-soak-$iteration")
        done
        PLAN+=(partyload-stable partyload-udp-loss partyload-recovery partyload-seeded-faults
            partynet-tcp-cut partynet-host-restart)
    fi
    REPORT="$ARTIFACT_DIR/stages.tsv"
}

record_stage() {
    local label=$1 result=$2 status=$3 elapsed=$4 log=$5 command=$6
    local row
    printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$REVISION" "$PROFILE" "$label" "$result" "$status" "$elapsed" "$log" "$command"
    printf '%s\n' "$row" >> "$REPORT"
    if [[ $status != 0 && $status != - ]]; then
        if [[ ! -e "$REPORT_ROOT/first-failure.tsv" ]]; then
            printf '%s\n' "$row" > "$REPORT_ROOT/first-failure.tsv"
        fi
        printf 'Failed stage %s (%s, exit %s). See %s\n' "$label" "$result" "$status" "$log" >&2
    fi
}

finish_report() {
    local status=$1 result=blocked
    # A signal trap can run immediately after a pipeline, before run_stage logs its status.
    if [[ $status != 0 && -n $ACTIVE_STAGE ]] && ! awk -F '\t' -v label="$ACTIVE_STAGE" \
        '$3 == label {found=1} END {exit !found}' "$REPORT"; then
        record_stage "$ACTIVE_STAGE" signal-or-exit "$status" "$((SECONDS - ACTIVE_START))" \
            "$ACTIVE_LOG" "$ACTIVE_COMMAND"
    fi
    if [[ $status != 0 ]] && ! awk -F '\t' 'NR > 1 && $5 != 0 {found=1} END {exit !found}' "$REPORT"; then
        record_stage setup-or-cleanup failed "$status" "$SECONDS" "$ARTIFACT_DIR" "scripts/verify.sh $PROFILE"
    fi
    if [[ $status == 0 ]]; then result=skipped; fi
    local missing
    missing="$(awk -F '\t' -v plan="${PLAN[*]}" 'BEGIN {n=split(plan,stages," ")} {seen[$3]=1} END {
        for (i=1; i<=n; i++) if (!(stages[i] in seen)) print stages[i]
    }' "$REPORT")"
    local stage
    for stage in $missing; do
        record_stage "$stage" "$result" - - - -
    done
}

run_stage() {
    local kind=$1 label=$2
    shift 2
    local start=$SECONDS log="$ARTIFACT_DIR/$label.log" command result=passed status=0
    printf -v command '%q ' "$@"
    ACTIVE_START=$start
    ACTIVE_LOG=$log
    ACTIVE_COMMAND=$command
    ACTIVE_STAGE=$label
    echo "==> $label ($REVISION) $log"
    local -a statuses
    if [[ $kind == xcode ]] && command -v xcbeautify >/dev/null 2>&1; then
        "$@" 2>&1 | tee "$log" | xcbeautify || {
            statuses=("${PIPESTATUS[@]}")
            status=${statuses[0]}
            if [[ $status == 0 ]]; then status=${statuses[1]}; fi
        }
    else
        "$@" 2>&1 | tee "$log" || status=$?
    fi
    case "$status" in
        0) ;;
        124) result=deadline ;;
        129|130|131|137|143) result=signal-or-exit ;;
        *) result=failed ;;
    esac
    record_stage "$label" "$result" "$status" "$((SECONDS - start))" "$log" "$command"
    ACTIVE_STAGE=""
    return "$status"
}

run_logged() {
    run_stage plain "$@"
}

run_xcode() {
    local label=$1
    shift
    run_stage xcode "$label" xcodebuild -collect-test-diagnostics never "$@"
}

require_evidence() {
    local label=$1 pattern=$2 log=$3
    run_logged "$label" grep -E "$pattern" "$ARTIFACT_DIR/$log.log"
}
