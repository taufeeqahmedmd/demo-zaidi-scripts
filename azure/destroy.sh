#!/usr/bin/env bash
# Deletes the lab: the whole resource group created by deploy.sh.
# Usage: bash destroy.sh [-g RESOURCE_GROUP] [-y]
set -euo pipefail

RG=${RG:-rg-fincore-puppet}
ASSUME_YES=0
while (($#)); do
  case $1 in
    -g | --resource-group) RG=$2 && shift 2 ;;
    -y | --yes) ASSUME_YES=1 && shift ;;
    *) echo "unknown option: $1" >&2 && exit 1 ;;
  esac
done

if [[ $(az group show -n "$RG" --query tags.project -o tsv) != fincore-capstone ]]; then
  echo "Resource group $RG was not created by deploy.sh; not deleting it." >&2
  exit 1
fi
if ((!ASSUME_YES)); then
  az resource list -g "$RG" --query '[].{name:name, type:type}' -o table
  read -rp "Delete resource group $RG and everything listed above? [y/N] " answer
  [[ $answer == [yY]* ]] || exit 1
fi
az group delete -n "$RG" --yes --no-wait
echo "Deletion of $RG started. Check with: az group exists -n $RG"
