#!/bin/bash
# Turns a fresh Rocky Linux 9 VM into the Puppet primary. Runs as root; safe to re-run.
# Usage: primary.sh REPO_URL REPO_REF
set -Eeuo pipefail

REPO_URL=$1
REPO_REF=$2
FQDN=puppet.fincore.internal
LOG=/var/log/fincore-bootstrap.log

# Everything goes to the log; only the outcome is returned to the caller.
exec 3>&1
exec >>"$LOG" 2>&1
trap 'rc=$?; { tail -n 30 "$LOG"; echo "__FINCORE_FAIL__ line $LINENO, exit $rc"; } >&3' ERR
export HOME=/root LANG=C.UTF-8 PATH="/opt/puppetlabs/bin:/opt/puppetlabs/puppet/bin:$PATH"
umask 022
step() { echo "=== $(date '+%F %T') $*"; }
# Downloads are retried: the network can drop briefly after the host name changes.
retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    echo "attempt $attempt failed: $*"
    sleep 20
  done
  return 1
}

step 'host name'
cloud-init status --wait || true
hostnamectl set-hostname "$FQDN"
echo 'preserve_hostname: true' >/etc/cloud/cloud.cfg.d/99-fincore-hostname.cfg
grep -q " $FQDN" /etc/hosts || echo "$(hostname -I | awk '{print $1}') $FQDN puppet" >>/etc/hosts

step 'packages'
rpm -q openvox8-release || retry rpm -Uvh https://yum.voxpupuli.org/openvox8-release-el-9.noarch.rpm
retry dnf -y module enable postgresql:16
retry dnf -y install git openvox-agent openvox-server openvoxdb openvoxdb-termini \
  postgresql-server postgresql-contrib iptables-nft

step 'gems'
AGENT_GEM=/opt/puppetlabs/puppet/bin/gem
for name in hiera-eyaml r10k puppet-lint; do
  "$AGENT_GEM" list -i "^$name\$" || retry "$AGENT_GEM" install --no-document "$name"
done
puppetserver gem list -i '^hiera-eyaml$' || retry puppetserver gem install --no-document hiera-eyaml

step 'eyaml keys'
KEYS=/etc/puppetlabs/puppet/eyaml
if [[ ! -f $KEYS/private_key.pkcs7.pem ]]; then
  mkdir -p "$KEYS"
  eyaml createkeys \
    --pkcs7-private-key="$KEYS/private_key.pkcs7.pem" \
    --pkcs7-public-key="$KEYS/public_key.pkcs7.pem"
fi
chown -R puppet:puppet "$KEYS"
chmod 0500 "$KEYS"
chmod 0400 "$KEYS"/*.pem

step 'puppet.conf'
puppet config set certname "$FQDN" --section main
puppet config set server "$FQDN" --section main
puppet config set dns_alt_names "puppet,$FQDN" --section main
puppet config set environment production --section agent
puppet config set autosign /etc/puppetlabs/puppet/autosign.rb --section server

step 'source code'
mkdir -p /var/lib/fincore
printf "UPSTREAM_URL='%s'\nUPSTREAM_REF='%s'\n" "$REPO_URL" "$REPO_REF" >/etc/fincore-sync.conf
[[ -d /var/lib/fincore/work/.git ]] || retry git clone -q "$REPO_URL" /var/lib/fincore/work
git -C /var/lib/fincore/work remote set-url origin "$REPO_URL"
retry git -C /var/lib/fincore/work fetch -q --prune origin
git -C /var/lib/fincore/work show "origin/$REPO_REF:azure/node/fincore-sync.sh" >/usr/local/sbin/fincore-sync
git -C /var/lib/fincore/work show "origin/$REPO_REF:azure/node/autosign.rb" >/etc/puppetlabs/puppet/autosign.rb
chmod 0755 /usr/local/sbin/fincore-sync /etc/puppetlabs/puppet/autosign.rb

step 'certificate authority'
[[ -f /etc/puppetlabs/puppetserver/ca/ca_crt.pem ]] || puppetserver ca setup

step 'PostgreSQL for PuppetDB'
[[ -f /var/lib/pgsql/data/PG_VERSION ]] || postgresql-setup --initdb
sed -i -E 's#^(host\s+all\s+all\s+(127\.0\.0\.1/32|::1/128)\s+)ident#\1scram-sha-256#' /var/lib/pgsql/data/pg_hba.conf
systemctl enable --now postgresql
systemctl reload postgresql

DB_INI=/etc/puppetlabs/puppetdb/conf.d/database.ini
if ! grep -q '^password *= *[0-9a-f]' "$DB_INI"; then
  cd /tmp
  runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='puppetdb'" | grep -q 1 ||
    runuser -u postgres -- createuser puppetdb
  runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='puppetdb'" | grep -q 1 ||
    runuser -u postgres -- createdb -T template0 -E UTF8 -O puppetdb puppetdb
  runuser -u postgres -- psql -d puppetdb -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm'
  db_password=$(openssl rand -hex 24)
  echo "ALTER USER puppetdb PASSWORD '$db_password';" | runuser -u postgres -- psql
  printf '[database]\nsubname = //127.0.0.1:5432/puppetdb\nusername = puppetdb\npassword = %s\n' "$db_password" >"$DB_INI"
  unset db_password
  cd /root
fi
chown root:puppetdb "$DB_INI"
chmod 0640 "$DB_INI"

step 'PuppetDB'
sed -i -E 's/-Xmx[0-9]+[mMgG]/-Xmx1g/' /etc/sysconfig/puppetdb
[[ -f /etc/puppetlabs/puppetdb/ssl/private.pem ]] || puppetdb ssl-setup
sed -i -E 's/^#? *ssl-host *=.*/ssl-host = 0.0.0.0/' /etc/puppetlabs/puppetdb/conf.d/jetty.ini
systemctl enable puppetdb
systemctl restart puppetdb
for _ in $(seq 60); do
  curl -fsS http://127.0.0.1:8080/status/v1/services/puppetdb-status | grep -q '"state":"running"' && break
  sleep 5
done
curl -fsS http://127.0.0.1:8080/status/v1/services/puppetdb-status | grep -q '"state":"running"'

step 'Puppet Server'
printf '[main]\nserver_urls = https://%s:8081\nsoft_write_failure = false\n' "$FQDN" >/etc/puppetlabs/puppet/puppetdb.conf
printf -- '---\nserver:\n  facts:\n    terminus: puppetdb\n    cache: yaml\n' >/etc/puppetlabs/puppet/routes.yaml
puppet config set storeconfigs true --section server
puppet config set storeconfigs_backend puppetdb --section server
puppet config set reports store,puppetdb --section server
chmod 0644 /etc/puppetlabs/puppet/puppetdb.conf /etc/puppetlabs/puppet/routes.yaml
systemctl enable puppetserver
systemctl restart puppetserver

step 'r10k and code deployment'
mkdir -p /etc/puppetlabs/r10k
# Must match what profile::puppet_primary writes, so Puppet sees no change.
cat >/etc/puppetlabs/r10k/r10k.yaml <<'EOF'
---
cachedir: /opt/puppetlabs/puppet/cache/r10k
sources:
  fincore:
    remote: /var/lib/fincore/control-repo.git
    basedir: /etc/puppetlabs/code/environments
EOF
# The packaged placeholder environment is not an r10k checkout.
[[ -d /etc/puppetlabs/code/environments/production/.git ]] || rm -rf /etc/puppetlabs/code/environments/production
retry /usr/local/sbin/fincore-sync

step 'agent run on the primary'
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

step 'primary ready'
{
  echo "environments: $(ls /etc/puppetlabs/code/environments | tr '\n' ' ')"
  echo '__FINCORE_OK__'
} >&3
