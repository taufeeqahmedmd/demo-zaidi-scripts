#!/bin/bash
# Acceptance checks, run on one node. Prints PASS/FAIL lines.
# Usage: check.sh converge|idempotency|quality|data|pool N|facts|monitoring N|drift
set -uo pipefail
export HOME=/root LANG=C.UTF-8 PATH="/opt/puppetlabs/bin:/opt/puppetlabs/puppet/bin:$PATH"
HOST=$(hostname -s)
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

check() { # check LABEL COMMAND...
  local label=$1
  shift
  if "$@" >"$OUT" 2>&1; then
    echo "PASS $HOST: $label"
  else
    echo "FAIL $HOST: $label"
    tail -n 5 "$OUT"
  fi
}

agent_run() {
  puppet agent -t --color=false --waitforlock 10 --maxwaitforlock 600
}

case $1 in
  converge)
    /usr/local/sbin/fincore-converge || exit 1
    ;;

  idempotency)
    rc=0
    agent_run >"$OUT" 2>&1 || rc=$?
    if [[ $rc == 0 ]]; then
      echo "PASS $HOST: repeat agent run changed nothing (exit 0)"
    else
      echo "FAIL $HOST: repeat agent run exited $rc"
      grep -E '^(Notice: /Stage|Error|Warning)' "$OUT" | head -n 6 | cut -c1-200
    fi
    ;;

  quality)
    cd /etc/puppetlabs/code/environments/production || exit 1
    mapfile -t manifests < <(find manifests site -name '*.pp')
    mapfile -t templates < <(find site -name '*.epp')
    check 'r10k deploy environment -p' r10k deploy environment -p
    check 'puppet parser validate' puppet parser validate "${manifests[@]}"
    check 'puppet epp validate' puppet epp validate "${templates[@]}"
    check 'puppet-lint with zero warnings' puppet-lint --fail-on-warnings manifests site
    check 'custom fact Ruby syntax' ruby -c site/profile/lib/facter/compliance_status.rb
    echo "environments: $(ls /etc/puppetlabs/code/environments | tr '\n' ' ')"
    ;;

  data)
    cd /etc/puppetlabs/code/environments/production || exit 1
    keys=/etc/puppetlabs/puppet/eyaml
    echo '--- puppet lookup --explain (firewall rules on db01, deep merge)'
    puppet lookup profile::base::firewall_rules --node db01.fincore.internal \
      --environment production --explain 2>&1 | head -n 32 | cut -c1-120
    cipher=$(grep '^profile::database::db_password:' data/environments/production.yaml | grep -oE 'ENC\[PKCS7,[^]]+\]')
    password=$(eyaml decrypt -s "$cipher" \
      --pkcs7-private-key="$keys/private_key.pkcs7.pem" --pkcs7-public-key="$keys/public_key.pkcs7.pem")
    export PGPASSWORD=$password
    check 'database accepts the eyaml-decrypted password' \
      psql -h db01.fincore.internal -U fincore_app -d fincore -tAc 'select 1'
    unset PGPASSWORD
    if [[ -n $password ]] && ! git -C /var/lib/fincore/control-repo.git log -p --all | grep -qF -- "$password"; then
      echo "PASS $HOST: the plaintext password is nowhere in Git history"
    else
      echo "FAIL $HOST: secret check on Git history"
    fi
    ;;

  pool)
    expected=$2
    echo '--- HAProxy backend members'
    grep -E '^\s*server web' /etc/haproxy/haproxy.cfg
    members=$(grep -cE '^\s*server web' /etc/haproxy/haproxy.cfg)
    check "backend has $expected web members (found $members)" test "$members" -eq "$expected"
    echo '--- requests through the load balancer'
    for _ in 1 2 3; do
      curl -fsS -m 10 -H 'Host: app.fincore.internal' http://127.0.0.1/
      echo
    done
    check 'app virtual host answers' curl -fsS -m 10 -H 'Host: app.fincore.internal' http://127.0.0.1/
    check 'api virtual host answers' curl -fsS -m 10 -H 'Host: api.fincore.internal' http://127.0.0.1/
    ;;

  facts)
    facter -p compliance_status fincore_deployment
    check 'custom Ruby fact reports compliant' test "$(facter -p compliance_status.compliant)" = true
    check 'external fact reports the tier' test "$(facter -p fincore_deployment.tier)" = web
    ;;

  monitoring)
    expected=$2
    ls /etc/fincore/monitoring-targets
    found=$(find /etc/fincore/monitoring-targets -name '*.json' | wc -l)
    check "one monitoring target per node ($found of $expected)" test "$found" -ge "$expected"
    ;;

  drift)
    echo 'breaking the node: PermitRootLogin yes, nginx stopped'
    sed -i 's/^PermitRootLogin no/PermitRootLogin yes/' /etc/ssh/sshd_config
    systemctl stop nginx
    agent_run >"$OUT" 2>&1
    grep -E '^Notice: /Stage' "$OUT" | cut -c1-160 | head -n 6
    check 'one run restored sshd_config' grep -q '^PermitRootLogin no' /etc/ssh/sshd_config
    check 'one run restarted nginx' systemctl is-active --quiet nginx
    ;;

  *)
    echo "unknown check: $1"
    exit 1
    ;;
esac
echo '__FINCORE_OK__'
