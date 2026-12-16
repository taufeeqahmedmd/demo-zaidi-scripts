#!/bin/bash
# fincore-sync: publish the GitHub code to the internal control repository and deploy it.
#
# The public repository holds ENC[PKCS7,REPLACE_ME] where secrets belong. Each of
# the three environment branches built here is a copy of the upstream code with
# those values replaced by random secrets, encrypted with this server's eyaml
# public key. The ciphertext is kept, so a secret does not change between syncs.
#
# Run on the primary after pushing to GitHub:  sudo /usr/local/sbin/fincore-sync
set -Eeuo pipefail
umask 022
export HOME=${HOME:-/root} LANG=${LANG:-C.UTF-8} # Azure run-command sets neither

CONF=${FINCORE_CONF:-/etc/fincore-sync.conf}
BARE=${FINCORE_BARE:-/var/lib/fincore/control-repo.git}
WORK=${FINCORE_WORK:-/var/lib/fincore/work}
SECRETS=${FINCORE_SECRETS:-/etc/puppetlabs/puppet/fincore-secrets}
PUBLIC_KEY=${FINCORE_PUBLIC_KEY:-/etc/puppetlabs/puppet/eyaml/public_key.pkcs7.pem}
EYAML=${FINCORE_EYAML:-/opt/puppetlabs/puppet/bin/eyaml}
R10K=${FINCORE_R10K:-/opt/puppetlabs/puppet/bin/r10k}
PLACEHOLDER='ENC[PKCS7,REPLACE_ME]'

# shellcheck source=/dev/null
source "$CONF" # UPSTREAM_URL, UPSTREAM_REF

fill_secrets() {
  local file key cache
  while IFS= read -r file; do
    while IFS= read -r key; do
      # One secret per file and key, so every branch carries the same value for a given setting.
      cache=$SECRETS/$(tr '/:' '__' <<<"$file.$key").enc
      if ! grep -qs '^ENC\[PKCS7,' "$cache"; then
        openssl rand -hex 16 | tr -d '\n' |
          "$EYAML" encrypt --stdin -o string --pkcs7-public-key="$PUBLIC_KEY" |
          tr -d '\r\n' >"$cache"
        grep -q '^ENC\[PKCS7,' "$cache"
      fi
      sed -i "s#^\([[:space:]]*${key}:\).*ENC\[PKCS7,REPLACE_ME\].*#\1 '$(cat "$cache")'#" "$file"
    done < <(grep -F -- "$PLACEHOLDER" "$file" | grep -v '^[[:space:]]*#' |
      sed -E 's/^[[:space:]]*([^[:space:]]+):[[:space:]].*/\1/')
  done < <(grep -rlF -- "$PLACEHOLDER" data || true)
}

mkdir -p "$SECRETS"
chmod 0700 "$SECRETS"
[[ -d $BARE ]] || git init -q --bare "$BARE"
[[ -d $WORK/.git ]] || git clone -q "$UPSTREAM_URL" "$WORK"
cd "$WORK"
git config core.autocrlf false
git remote set-url origin "$UPSTREAM_URL"
git remote get-url lab >/dev/null 2>&1 || git remote add lab "$BARE"
git fetch -q --prune origin

for env in production staging development; do
  # Use the upstream branch of the same name if there is one.
  source_ref=origin/$env
  git rev-parse -q --verify "$source_ref" >/dev/null || source_ref=origin/$UPSTREAM_REF

  if git fetch -q lab "$env" 2>/dev/null; then
    git checkout -q -f -B "lab-$env" FETCH_HEAD
  else
    git checkout -q -f --no-track -B "lab-$env" "$source_ref"
  fi

  git rm -q -r -f --ignore-unmatch . >/dev/null
  git clean -q -f -d -x
  git checkout "$source_ref" -- .
  fill_secrets
  git add -A
  git update-index --chmod=+x site/profile/facts.d/fincore_deployment.sh
  git diff --cached --quiet ||
    git -c user.name='FinCore bootstrap' -c user.email='bootstrap@fincore.internal' \
      commit -q -m "$env from $(git rev-parse --short "$source_ref")"
  git push -q lab "lab-$env:$env"
done

git -C "$BARE" symbolic-ref HEAD refs/heads/production
"$R10K" deploy environment --modules
echo "deployed branches: $(git -C "$BARE" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' ')"
