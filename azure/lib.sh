#!/usr/bin/env bash
# Shared by deploy.sh, verify.sh and probe.sh. The VM helpers expect RG, WORKDIR and LOGDIR.

# shellcheck disable=SC2034  # these are used by the scripts that source this file
{
  UBUNTU_URN=Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
  ROCKY_URN=resf:rockylinux-x86_64:9-base:latest
  # VM sizes to try, cheapest suitable first.
  PRIMARY_DEFAULTS='Standard_D2as_v5 Standard_D2s_v5 Standard_B2ms Standard_B2as_v2 Standard_B2s_v2 Standard_D2s_v3'
  NODE_DEFAULTS='Standard_B1ms Standard_B2als_v2 Standard_B2ls_v2 Standard_B2s Standard_B2as_v2 Standard_D2as_v5 Standard_D2s_v5'
}

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() {
  printf '\nERROR: %s\n' "$*" >&2
  exit 1
}

role_of() {
  case $1 in
    web*) echo web_server ;;
    lb*) echo load_balancer ;;
    db*) echo db_server ;;
  esac
}

vm_names() { az vm list -g "$RG" --query '[].name' -o tsv | sort; }

# run_on VM SCRIPT [ARG...]: run a local script on a VM as root and print its output.
# Succeeds only if the script reached its __FINCORE_OK__ line.
run_on() {
  local vm=$1 script=$2 wrapper arg out
  shift 2
  wrapper=$(mktemp "$WORKDIR/run.XXXXXX")
  {
    printf 'echo %s | base64 -d > /root/fincore-step.sh\n' "$(base64 -w0 "$script")"
    printf 'bash /root/fincore-step.sh'
    for arg in "$@"; do printf " '%s'" "$arg"; done
    printf '\nrm -f /root/fincore-step.sh\n'
  } >"$wrapper"
  if ! out=$(az vm run-command invoke -g "$RG" -n "$vm" --command-id RunShellScript \
    --scripts @"$wrapper" --query 'value[0].message' -o tsv); then
    rm -f "$wrapper"
    return 1
  fi
  rm -f "$wrapper"
  printf '%s\n' "$out"
  [[ $out == *__FINCORE_OK__* ]]
}

# The standard output section of a saved run_on result.
stdout_of() {
  sed -n '/^\[stdout\]/,/^\[stderr\]/{/^\[stdout\]/d;/^\[stderr\]/d;/__FINCORE_OK__/d;p;}' "$1"
}

# in_parallel FUNCTION ITEM...: run FUNCTION for every item at once, fail if any fails.
in_parallel() {
  local task=$1 item i
  shift
  local -a items=("$@") pids=() failed=()
  for item in "${items[@]}"; do
    "$task" "$item" >"$LOGDIR/$item.log" 2>&1 &
    pids+=($!)
  done
  for i in "${!pids[@]}"; do
    if wait "${pids[i]}"; then
      echo "  ${items[i]}: done"
    else
      failed+=("${items[i]}")
    fi
  done
  if ((${#failed[@]})); then
    for item in "${failed[@]}"; do
      printf -- '\n---- %s ----\n' "$item"
      tail -n 40 "$LOGDIR/$item.log"
    done
    die "failed on: ${failed[*]}. Fix the cause and run the same command again."
  fi
}
