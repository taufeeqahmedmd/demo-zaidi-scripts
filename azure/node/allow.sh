#!/bin/bash
# Opens or closes certificate autosigning on the primary.
# Usage: allow.sh open TOKEN [CERTNAME_OF_NEW_VM...]  |  allow.sh close
set -euo pipefail
export HOME=/root LANG=C.UTF-8 PATH="/opt/puppetlabs/bin:$PATH"
TOKEN_FILE=/etc/puppetlabs/puppet/autosign.token

case $1 in
  open)
    token=$2
    shift 2
    install -o root -g puppet -m 0640 /dev/null "$TOKEN_FILE"
    printf '%s\n' "$token" >"$TOKEN_FILE"
    # Drop requests left over from an earlier attempt, and certificates of rebuilt VMs.
    rm -f /etc/puppetlabs/puppetserver/ca/requests/*.pem
    for certname in "$@"; do
      puppetserver ca clean --certname "$certname" >/dev/null 2>&1 || true
    done
    ;;
  close)
    rm -f "$TOKEN_FILE"
    ;;
esac
echo '__FINCORE_OK__'
