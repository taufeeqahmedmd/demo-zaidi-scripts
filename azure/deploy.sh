#!/usr/bin/env bash
# FinCore Puppet lab on Azure. Run in Azure Cloud Shell (Bash):
#
#   git clone https://github.com/taufeeqahmedmd/demo-zaidi-scripts.git fincore && bash fincore/azure/deploy.sh
#
# Safe to re-run: existing resources are reused and unfinished steps are completed.
set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=azure/lib.sh
source "$HERE/lib.sh"

usage() {
  cat <<'EOF'
Usage: bash deploy.sh [options]
  -g, --resource-group NAME   Resource group (default: rg-fincore-puppet)
  -l, --location REGION       Azure region (default: eastus)
      --lab                   Smaller lab: puppet, lb01, web01, web02, db01 (default: all 9 VMs)
      --add NAME              Add one node to an existing lab, for example --add web05
      --no-verify             Skip the acceptance checks at the end
  -y, --yes                   Do not ask for confirmation
Environment variables NODE_SIZE, PRIMARY_SIZE, REPO_URL and REPO_REF override detected values.
EOF
}

RG=${RG:-rg-fincore-puppet}
LOCATION=${LOCATION:-eastus}
LAB=0 ADD='' VERIFY=1 ASSUME_YES=0
while (($#)); do
  case $1 in
    -g | --resource-group) RG=$2 && shift 2 ;;
    -l | --location) LOCATION=$2 && shift 2 ;;
    --lab) LAB=1 && shift ;;
    --add) ADD=$2 && shift 2 ;;
    --no-verify) VERIFY=0 && shift ;;
    -y | --yes) ASSUME_YES=1 && shift ;;
    -h | --help) usage && exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

UBUNTU_URN=Canonical:0001-com-ubuntu-server-jammy:22_04-lts-gen2:latest
ROCKY_URN=resf:rockylinux-x86_64:9-base:latest
SSH_KEY=$HOME/.ssh/id_rsa
LOGDIR=$HOME/fincore-logs
WORKDIR=$(mktemp -d)
ENROLMENT_OPEN=0
mkdir -p "$LOGDIR"

cleanup() {
  if ((ENROLMENT_OPEN)); then
    run_on puppet "$HERE/node/allow.sh" close >/dev/null 2>&1 || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

command -v az >/dev/null || die 'Azure CLI not found. Run this in Azure Cloud Shell.'
az account show -o none 2>/dev/null || die "Not signed in. Run 'az login' first."

# ---- Which code to deploy: the repository this script was cloned from ------------------
REPO_URL=${REPO_URL:-$(git -C "$HERE" remote get-url origin 2>/dev/null || true)}
[[ -n $REPO_URL ]] || die 'Cannot tell which repository to deploy. Clone it from GitHub, or set REPO_URL.'
[[ $REPO_URL == git@github.com:* ]] && REPO_URL="https://github.com/${REPO_URL#git@github.com:}"
REPO_URL=$(sed -E 's#^(https://)[^/@]*@#\1#' <<<"$REPO_URL")
REPO_REF=${REPO_REF:-$(git -C "$HERE" rev-parse --abbrev-ref HEAD)}
[[ $REPO_REF != HEAD ]] || die 'Detached checkout: set REPO_REF to a branch name.'
GIT_TERMINAL_PROMPT=0 git -c credential.helper= ls-remote --exit-code "$REPO_URL" "refs/heads/$REPO_REF" >/dev/null 2>&1 ||
  die "Cannot read branch $REPO_REF of $REPO_URL without a password. The repository must be public and pushed."

# ---- What to build --------------------------------------------------------------------
GROUP_EXISTS=0
EXISTING=''
if [[ $(az group exists -n "$RG") == true ]]; then
  [[ $(az group show -n "$RG" --query tags.project -o tsv) == fincore-capstone ]] ||
    die "Resource group $RG exists but was not created by this script. Choose another with -g."
  GROUP_EXISTS=1
  LOCATION=$(az group show -n "$RG" --query location -o tsv)
  EXISTING=$(vm_names)
fi

if [[ -n $ADD ]]; then
  [[ $ADD =~ ^(web|lb|db)[0-9]{2}$ ]] || die '--add takes a name such as web05, lb02 or db02.'
  grep -qxF puppet <<<"$EXISTING" || die "No lab in $RG. Run without --add first."
  NODES=("$ADD")
  WANTED=("$ADD")
else
  if ((LAB)); then
    NODES=(lb01 web01 web02 db01)
  else
    NODES=(lb01 lb02 web01 web02 web03 web04 db01 db02)
  fi
  WANTED=(puppet "${NODES[@]}")
fi

NEW=()
NEW_NODE_COUNT=0
NEW_PRIMARY=0
for vm in "${WANTED[@]}"; do
  grep -qxF "$vm" <<<"$EXISTING" && continue
  NEW+=("$vm")
  if [[ $vm == puppet ]]; then
    NEW_PRIMARY=1
  else
    NEW_NODE_COUNT=$((NEW_NODE_COUNT + 1))
  fi
done

# ---- Preflight: find VM sizes that are available and fit in the vCPU quota ------------
declare -A FREE
# choose_size VARIABLE COUNT CANDIDATE...
choose_size() {
  local -n chosen=$1
  local count=$2 candidate name family cpus
  shift 2
  for candidate in "$@"; do
    IFS=$'\t' read -r name family cpus < <(awk -F'\t' -v s="$candidate" '$1 == s' "$WORKDIR/skus.tsv") || continue
    if ((${FREE[$family]:-0} >= cpus * count && ${FREE[cores]:-0} >= cpus * count)); then
      chosen=$name
      FREE[$family]=$((${FREE[$family]} - cpus * count))
      FREE[cores]=$((${FREE[cores]} - cpus * count))
      return 0
    fi
  done
  return 1
}

quota_error() {
  die "No suitable VM size fits your vCPU quota in $LOCATION (free regional vCPUs: ${FREE[cores]:-unknown}).
Try another region (-l), the smaller lab (--lab), or request more quota in the portal under Quotas.
A free trial subscription (4 vCPUs) is too small for this lab."
}

read -ra PRIMARY_CANDIDATES <<<"${PRIMARY_SIZE:-Standard_D2as_v5 Standard_D2s_v5 Standard_B2ms Standard_B2as_v2 Standard_B2s_v2 Standard_D2s_v3}"
read -ra NODE_CANDIDATES <<<"${NODE_SIZE:-Standard_B1ms Standard_B2als_v2 Standard_B2ls_v2 Standard_B2s Standard_B2as_v2 Standard_D2as_v5 Standard_D2s_v5}"

if ((${#NEW[@]})); then
  log "Checking VM sizes and quota in $LOCATION (the size list is slow to load)"
  az vm list-skus -l "$LOCATION" --resource-type virtualMachines \
    --query '[?length(restrictions[?type==`Location`])==`0`].[name, family, capabilities[?name==`vCPUs`].value | [0]]' \
    -o tsv >"$WORKDIR/skus.tsv"
  while IFS=$'\t' read -r name used limit; do
    FREE[$name]=$((limit - used))
  done < <(az vm list-usage -l "$LOCATION" --query '[].[name.value, currentValue, limit]' -o tsv)

  PRIMARY_SIZE=''
  NODE_SIZE=''
  if ((NEW_PRIMARY)); then
    choose_size PRIMARY_SIZE 1 "${PRIMARY_CANDIDATES[@]}" || quota_error
  fi
  if ((NEW_NODE_COUNT)); then
    choose_size NODE_SIZE "$NEW_NODE_COUNT" "${NODE_CANDIDATES[@]}" || quota_error
  fi
fi

cat <<EOF

Resource group : $RG ($LOCATION)
Code           : $REPO_URL (branch $REPO_REF)
New VMs        : ${NEW[*]:-none}
VM sizes       : primary ${PRIMARY_SIZE:-unchanged}, nodes ${NODE_SIZE:-unchanged}
The VMs, disks and NAT gateway are billed until you run: bash $HERE/destroy.sh -g $RG
EOF
if ((!ASSUME_YES && ${#NEW[@]})); then
  read -rp 'Continue? [y/N] ' answer
  [[ $answer == [yY]* ]] || exit 1
fi

# ---- Network: private subnet, outbound through NAT, private DNS -----------------------
if ((!GROUP_EXISTS)); then
  az group create -n "$RG" -l "$LOCATION" --tags project=fincore-capstone -o none
fi

if [[ -z $ADD ]]; then
  log 'Creating network, NAT gateway and private DNS zone'
  az network nsg show -g "$RG" -n nsg-fincore -o none 2>/dev/null ||
    az network nsg create -g "$RG" -n nsg-fincore -o none
  az network public-ip show -g "$RG" -n pip-fincore-nat -o none 2>/dev/null ||
    az network public-ip create -g "$RG" -n pip-fincore-nat --sku Standard --allocation-method Static -o none
  az network nat gateway show -g "$RG" -n nat-fincore -o none 2>/dev/null ||
    az network nat gateway create -g "$RG" -n nat-fincore --public-ip-addresses pip-fincore-nat -o none
  az network vnet show -g "$RG" -n vnet-fincore -o none 2>/dev/null ||
    az network vnet create -g "$RG" -n vnet-fincore --address-prefixes 10.10.0.0/16 \
      --subnet-name snet-fincore --subnet-prefixes 10.10.1.0/24 -o none
  az network vnet subnet update -g "$RG" --vnet-name vnet-fincore -n snet-fincore \
    --nat-gateway nat-fincore --network-security-group nsg-fincore -o none
  az network private-dns zone show -g "$RG" -n fincore.internal -o none 2>/dev/null ||
    az network private-dns zone create -g "$RG" -n fincore.internal -o none
  az network private-dns link vnet show -g "$RG" -z fincore.internal -n link-fincore -o none 2>/dev/null ||
    az network private-dns link vnet create -g "$RG" -z fincore.internal -n link-fincore \
      -v vnet-fincore -e true -o none
fi

# ---- Virtual machines -----------------------------------------------------------------
create_vm() {
  local name=$1 image size disk=32
  local -a plan=()
  if [[ $name == web* ]]; then
    image=$UBUNTU_URN
  else
    image=$ROCKY_URN
    plan=("${ROCKY_PLAN[@]}")
  fi
  size=$NODE_SIZE
  if [[ $name == puppet ]]; then
    size=$PRIMARY_SIZE
    disk=64
  fi
  az vm create -g "$RG" -n "$name" --computer-name "$name" --image "$image" --size "$size" \
    --vnet-name vnet-fincore --subnet snet-fincore --nsg '' --public-ip-address '' \
    --admin-username azureuser --ssh-key-values "$SSH_KEY.pub" --os-disk-size-gb "$disk" \
    --os-disk-delete-option Delete --nic-delete-option Delete "${plan[@]}" -o none
}

if ((${#NEW[@]})); then
  if [[ ! -f $SSH_KEY.pub ]]; then
    mkdir -p "$HOME/.ssh"
    ssh-keygen -q -t rsa -b 4096 -N '' -f "$SSH_KEY"
  fi
  ROCKY_PLAN=()
  if [[ -n $(az vm image show --urn "$ROCKY_URN" --query plan.name -o tsv) ]]; then
    az vm image terms accept --urn "$ROCKY_URN" -o none ||
      die 'Could not accept the Rocky Linux marketplace terms. Your subscription may not allow marketplace images.'
    ROCKY_PLAN=(--plan-publisher resf --plan-product rockylinux-x86_64 --plan-name 9-base)
  fi
  log "Creating VMs: ${NEW[*]}"
  in_parallel create_vm "${NEW[@]}"
fi

# ---- Puppet primary -------------------------------------------------------------------
node_failed() {
  tail -n 40 "$LOGDIR/$1.log"
  die "Setup failed on $1. The full log is /var/log/fincore-bootstrap.log on that VM. Fix the cause and run the same command again."
}

if [[ -z $ADD ]]; then
  log 'Setting up the Puppet primary (the longest step; no output until it finishes)'
  run_on puppet "$HERE/node/primary.sh" "$REPO_URL" "$REPO_REF" >"$LOGDIR/puppet.log" || node_failed puppet
  stdout_of "$LOGDIR/puppet.log"
fi

# ---- Agents ---------------------------------------------------------------------------
TOKEN=$(openssl rand -hex 24)
NEW_CERTS=()
for vm in "${NEW[@]}"; do
  [[ $vm == puppet ]] || NEW_CERTS+=("$vm.fincore.internal")
done
run_on puppet "$HERE/node/allow.sh" open "$TOKEN" "${NEW_CERTS[@]}" >"$LOGDIR/puppet.log" || node_failed puppet
ENROLMENT_OPEN=1

enrol() { run_on "$1" "$HERE/node/agent.sh" "$1" "$(role_of "$1")" "$TOKEN"; }
converge() { run_on "$1" "$HERE/node/check.sh" converge; }

# Web nodes export themselves first, so the load balancers find them on their first run.
FIRST=()
LAST=()
for vm in "${NODES[@]}"; do
  if [[ $vm == lb* ]]; then LAST+=("$vm"); else FIRST+=("$vm"); fi
done
if ((${#FIRST[@]})); then
  log "Enrolling agents: ${FIRST[*]}"
  in_parallel enrol "${FIRST[@]}"
  sleep 30
fi
if ((${#LAST[@]})); then
  log "Enrolling load balancers: ${LAST[*]}"
  in_parallel enrol "${LAST[@]}"
fi
if [[ $ADD == web* ]]; then
  mapfile -t LBS < <(vm_names | grep '^lb')
  log "Updating load balancers: ${LBS[*]}"
  in_parallel converge "${LBS[@]}"
fi
log 'Collecting monitoring targets on the primary'
converge puppet >"$LOGDIR/puppet.log" || node_failed puppet

run_on puppet "$HERE/node/allow.sh" close >"$LOGDIR/puppet.log" || node_failed puppet
ENROLMENT_OPEN=0

# ---- Verification ---------------------------------------------------------------------
if [[ $ADD == web* ]]; then
  log 'Load balancer pool on lb01'
  WEB_COUNT=$(vm_names | grep -c '^web')
  run_on lb01 "$HERE/node/check.sh" pool "$WEB_COUNT" >"$LOGDIR/lb01.log" || node_failed lb01
  stdout_of "$LOGDIR/lb01.log"
elif [[ -z $ADD ]] && ((VERIFY)); then
  bash "$HERE/verify.sh" -g "$RG" || log 'Some checks failed: see the FAIL lines above.'
fi

cat <<EOF

Finished. Logs are in $LOGDIR.
  Run the checks again : bash $HERE/verify.sh -g $RG
  Add a web node       : bash $HERE/deploy.sh -g $RG --add web05
  Delete everything    : bash $HERE/destroy.sh -g $RG
EOF
