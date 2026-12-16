#!/usr/bin/env bash
# Shows what this Azure subscription allows. Read-only: it creates and changes nothing.
#
#   bash azure/probe.sh [region]
#
# Prints a short summary and writes the details to ~/fincore-probe.txt.
# No 'set -e': a command that is refused is a result to record, not a reason to stop.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=azure/lib.sh
source "$HERE/lib.sh"

LOCATION=${1:-eastus}
REPORT=$HOME/fincore-probe.txt
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
OUT='' RC=0

command -v az >/dev/null || die 'Azure CLI not found. Run this in Azure Cloud Shell.'
az account show -o none 2>/dev/null || die "Not signed in. Run 'az login' first."

# IDs are hidden so that the report can be shared.
mask() { sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/<id>/g'; }
note() { printf '%s\n' "$*" | mask | tee -a "$REPORT" | fold -s -w 100; }
detail() { printf '%s\n' "$*" | mask >>"$REPORT"; }

# fetch az-arguments...: run a read-only command into OUT and RC.
fetch() {
  RC=0
  OUT=$(az "$@" 2>"$TMP/err" </dev/null) || RC=$?
}
record() {
  detail ''
  detail "== $1 (exit $RC)"
  [[ -z $OUT ]] || detail "$OUT"
  ((RC == 0)) || detail "$(tail -n 5 "$TMP/err")"
}
why() { grep -m1 . "$TMP/err" | cut -c1-90; }
rows() { grep -c . <<<"$OUT"; }
# one_line: join the lines of OUT, or say why there are none.
one_line() {
  if ((RC)); then
    echo "refused: $(why)"
  elif [[ -z $OUT ]]; then
    echo none
  else
    paste -sd';' <<<"$OUT" | tr '\t' ' ' | cut -c1-180
  fi
}

: >"$REPORT"
note "FinCore probe, region $LOCATION"

fetch account show --query '[name, state]' -o tsv
record 'Subscription'
note "Subscription: $(one_line)"

fetch group list --query '[].[name, location]' -o tsv
record 'Resource groups'
note "Resource groups: $(one_line)"
RG_LIST=$(cut -f1 <<<"$OUT" | head -n 3)

# What the signed-in account may do, at subscription level and in each group.
permissions() { # permissions LABEL SCOPE
  fetch rest --method get --url "$2/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" \
    --query "value[].[join(', ', actions), join(', ', notActions)]" -o tsv
  record "Permissions on $1 (allowed, then excluded)"
  if ((RC == 0)); then OUT=$(cut -f1 <<<"$OUT"); fi
  note "May do on $1: $(one_line)"
}
permissions subscription '/subscriptions/{subscriptionId}'
for rg in $RG_LIST; do
  permissions "group $rg" "/subscriptions/{subscriptionId}/resourcegroups/$rg"
done

# Policy: which regions, sizes and images are allowed or denied.
SCOPE_FLAG=--disable-scope-strict-match
fetch policy assignment list "$SCOPE_FLAG" --query '[].[name, displayName, policyDefinitionId]' -o tsv
if ((RC)) && grep -qi 'unrecognized' "$TMP/err"; then # not every CLI version has the flag
  SCOPE_FLAG=--only-show-errors
  fetch policy assignment list --query '[].[name, displayName, policyDefinitionId]' -o tsv
fi
record 'Policy assignments'
note "Policy assignments: $( ((RC)) && echo "refused: $(why)" || rows)"
: >"$TMP/policy"
ASSIGNMENTS=$OUT
if ((RC == 0)); then
  while IFS=$'\t' read -r name title definition; do
    [[ -n $name ]] || continue
    note "  - $([[ -n $title && $title != None ]] && echo "$title" || echo "$name")"
    fetch policy assignment list "$SCOPE_FLAG" --query "[?name=='$name'].parameters" -o json
    record "Policy parameters: $name"
    printf '%s\n' "$OUT" >>"$TMP/policy"
    # Only an Azure resource ID is fetched, so the sign-in token stays with Azure.
    if [[ $definition == /subscriptions/* || $definition == /providers/* ]]; then
      fetch rest --method get --url "$definition?api-version=2021-06-01" \
        --query 'properties.[policyRule, policyDefinitions[].[policyDefinitionId, parameters]]' -o json
      record "Policy rule: $name"
      printf '%s\n' "$OUT" >>"$TMP/policy"
    fi
  done <<<"$ASSIGNMENTS"
fi
NAMED=$(grep -ohE 'Standard_[A-Z][A-Za-z0-9_-]*' "$TMP/policy" | grep -vE '_(LRS|GRS|ZRS|RAGRS|GZRS|RAGZRS)$' | sort -u | paste -sd' ')
[[ -z $NAMED ]] || note "VM sizes named in policy: $NAMED"
REGIONS='(east|west|central|north|south|southeast)[a-z]*[0-9]?|(uk|japan|korea|canada|france|germany|australia|brazil|uae|sweden|switzerland|poland|italy|norway|qatar|israel|spain|mexico|newzealand)[a-z]+[0-9]?'
NAMED=$(grep -ohiE "\"($REGIONS)\"" "$TMP/policy" | tr -d '"' | sort -u | paste -sd' ')
[[ -z $NAMED ]] || note "Regions named in policy: $NAMED"

fetch vm list-usage -l "$LOCATION" --query '[].[name.value, currentValue, limit]' -o tsv
record 'vCPU usage'
CORES=$(awk -F'\t' 'tolower($1) == "cores" { print $2 " used of " $3 }' <<<"$OUT")
note "vCPU usage rows: $( ((RC)) && echo "refused: $(why)" || rows); regional total: ${CORES:-not reported}"

note 'Listing VM sizes (slow)...'
fetch vm list-skus -l "$LOCATION" --resource-type virtualMachines \
  --query '[?length(restrictions[?type==`Location`])==`0`].[name, family, capabilities[?name==`vCPUs`].value | [0]]' -o tsv
SIZES=$OUT
SIZE_COUNT=$( ((RC)) && echo "refused: $(why)" || rows)
OUT=$(awk -F'\t' '$1 ~ /^Standard_[BD]/ && $3 <= 4' <<<"$SIZES")
record 'B and D sizes offered with up to 4 vCPUs'
note "VM sizes offered: $SIZE_COUNT"
if [[ -z $SIZES ]]; then
  note '  which of our sizes are usable: unknown, there is no size list'
else
  MISSING=0
  for role in PRIMARY NODE; do
    list=${role}_DEFAULTS
    offered=''
    for size in ${!list}; do
      if cut -f1 <<<"$SIZES" | grep -qxF "$size"; then offered+=" $size"; fi
    done
    note "  usable for ${role,,}:${offered:- none of ours}"
    [[ -n $offered ]] || MISSING=1
  done
  if ((MISSING)); then
    # B and D sizes if there are any, otherwise whatever is offered.
    note "  sizes offered include: $(cut -f1 <<<"${OUT:-$SIZES}" | head -n 10 | paste -sd' ')"
  fi
fi

fetch vm image show --urn "$ROCKY_URN" --query '[name, plan.name]' -o tsv
record 'Rocky Linux image'
note "Rocky image: $(one_line)"
fetch vm image terms show --urn "$ROCKY_URN" --query accepted -o tsv
record 'Rocky Linux terms accepted'
note "Rocky terms accepted: $(one_line)"
fetch vm image show --urn "$UBUNTU_URN" --query name -o tsv
record 'Ubuntu image'
note "Ubuntu image: $(one_line)"

for namespace in Microsoft.Compute Microsoft.Network; do
  fetch provider show -n "$namespace" --query registrationState -o tsv
  record "Provider $namespace"
  note "$namespace: $(one_line)"
done

fetch vm list --query '[].[name, resourceGroup, location, hardwareProfile.vmSize]' -o tsv
record 'Existing VMs'
note "Existing VMs: $(one_line)"

printf '\nDetails saved in %s\n' "$REPORT"
printf 'To download it: Cloud Shell toolbar > Manage files > Download > fincore-probe.txt\n'
