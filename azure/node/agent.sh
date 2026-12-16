#!/bin/bash
# Installs the agent on a node, requests a certificate carrying its role and converges.
# Runs as root; safe to re-run. Usage: agent.sh HOSTNAME ROLE TOKEN
set -Eeuo pipefail

SHORT=$1 # not NAME: /etc/os-release defines that
ROLE=$2
TOKEN=$3
FQDN=$SHORT.fincore.internal
SERVER=puppet.fincore.internal
LOG=/var/log/fincore-bootstrap.log

exec 3>&1
exec >>"$LOG" 2>&1
trap 'rc=$?; { tail -n 30 "$LOG"; echo "__FINCORE_FAIL__ line $LINENO, exit $rc"; } >&3' ERR
export HOME=/root LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive PATH="/opt/puppetlabs/bin:$PATH"
umask 022

retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    echo "attempt $attempt failed: $*"
    sleep 20
  done
  return 1
}

cloud-init status --wait || true
hostnamectl set-hostname "$FQDN"
echo 'preserve_hostname: true' >/etc/cloud/cloud.cfg.d/99-fincore-hostname.cfg
grep -q " $FQDN" /etc/hosts || echo "$(hostname -I | awk '{print $1}') $FQDN $SHORT" >>/etc/hosts
retry getent hosts "$SERVER"

# shellcheck source=/dev/null
source /etc/os-release
if [[ ! -x /opt/puppetlabs/bin/puppet ]]; then
  case $ID in
    ubuntu)
      retry curl -fsSLo /tmp/openvox-release.deb "https://apt.voxpupuli.org/openvox8-release-ubuntu${VERSION_ID}.deb"
      retry dpkg -i /tmp/openvox-release.deb
      retry apt-get -o DPkg::Lock::Timeout=600 update
      retry apt-get -o DPkg::Lock::Timeout=600 install -y openvox-agent
      ;;
    rocky)
      rpm -q openvox8-release || retry rpm -Uvh https://yum.voxpupuli.org/openvox8-release-el-9.noarch.rpm
      retry dnf -y install openvox-agent iptables-nft
      ;;
    *)
      echo "unsupported operating system: $ID"
      false
      ;;
  esac
fi

puppet config set server "$SERVER" --section main
puppet config set certname "$FQDN" --section main
puppet config set environment production --section agent

SSL=/etc/puppetlabs/puppet/ssl
CSR_ATTRIBUTES=/etc/puppetlabs/puppet/csr_attributes.yaml
if [[ ! -f $SSL/certs/$FQDN.pem ]]; then
  rm -rf "$SSL"
  install -m 0600 /dev/null "$CSR_ATTRIBUTES"
  cat >"$CSR_ATTRIBUTES" <<EOF
---
custom_attributes:
  1.2.840.113549.1.9.7: '$TOKEN'
extension_requests:
  pp_role: '$ROLE'
EOF
fi

cat >/usr/local/sbin/fincore-converge <<'EOF'
#!/bin/bash
# Run the agent until a run finishes without failures (exit 0 = no change, 2 = changed).
for attempt in 1 2 3; do
  rc=0
  /opt/puppetlabs/bin/puppet agent -t --color=false --waitforlock 10 --maxwaitforlock 600 \
    --waitforcert 10 --maxwaitforcert 120 >/var/log/fincore-agent.log 2>&1 || rc=$?
  echo "puppet agent attempt $attempt: exit $rc"
  [[ $rc == 0 || $rc == 2 ]] && exit 0
  sleep 15
done
grep -E '^(Error|Warning)' /var/log/fincore-agent.log | head -n 15
exit 1
EOF
chmod 0755 /usr/local/sbin/fincore-converge
/usr/local/sbin/fincore-converge
rm -f "$CSR_ATTRIBUTES"

{
  echo "$FQDN converged as $ROLE"
  echo '__FINCORE_OK__'
} >&3
