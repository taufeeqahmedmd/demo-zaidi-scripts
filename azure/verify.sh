#!/usr/bin/env bash
# Runs the acceptance checks of the four project phases and saves the output as evidence.
# Usage: bash verify.sh [-g RESOURCE_GROUP]
set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=azure/lib.sh
source "$HERE/lib.sh"

RG=${RG:-rg-fincore-puppet}
[[ ${1:-} == -g || ${1:-} == --resource-group ]] && RG=$2
REPORT=${REPORT:-$HOME/fincore-evidence.txt}
LOGDIR=$HOME/fincore-logs
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$LOGDIR"

mapfile -t VMS < <(vm_names)
mapfile -t WEBS < <(printf '%s\n' "${VMS[@]}" | grep '^web' || true)
mapfile -t LBS < <(printf '%s\n' "${VMS[@]}" | grep '^lb' || true)
((${#WEBS[@]} && ${#LBS[@]})) || die "No complete lab found in resource group $RG."

section() { printf '\n===== %s =====\n' "$*" | tee -a "$REPORT"; }

# run_check VM MODE [ARG]
run_check() {
  local vm=$1 result=$WORKDIR/$1-$2.out
  shift
  if run_on "$vm" "$HERE/node/check.sh" "$@" >"$result"; then
    stdout_of "$result"
  else
    echo "FAIL $vm: check '$1' did not complete"
    tail -n 15 "$result"
  fi | tee -a "$REPORT"
}

idempotency() { run_on "$1" "$HERE/node/check.sh" idempotency >"$WORKDIR/$1.idem"; }

printf 'FinCore acceptance evidence, %s UTC\n' "$(date -u '+%F %T')" >"$REPORT"

section 'Phase 1: code deployment, code quality, second agent run'
run_check puppet quality
pids=()
for vm in "${VMS[@]}"; do
  idempotency "$vm" &
  pids+=($!)
done
for i in "${!pids[@]}"; do
  # Wait here, not inside the pipeline: a subshell cannot wait for these jobs.
  status=0
  wait "${pids[i]}" || status=$?
  if ((status == 0)); then
    stdout_of "$WORKDIR/${VMS[i]}.idem"
  else
    echo "FAIL ${VMS[i]}: idempotency check did not complete"
  fi | tee -a "$REPORT"
done

section 'Phase 2: Hiera merge and encrypted secrets'
run_check puppet data

section 'Phase 3: exported resources and custom facts'
for lb in "${LBS[@]}"; do
  run_check "$lb" pool "${#WEBS[@]}"
done
run_check "${WEBS[0]}" facts
run_check puppet monitoring "${#VMS[@]}"

section 'Phase 4: drift remediation'
run_check "${WEBS[0]}" drift

passed=$(grep -c '^PASS' "$REPORT" || true)
failed=$(grep -c '^FAIL' "$REPORT" || true)
section "Result: $passed passed, $failed failed"
echo "Evidence saved to $REPORT"
((failed == 0))
