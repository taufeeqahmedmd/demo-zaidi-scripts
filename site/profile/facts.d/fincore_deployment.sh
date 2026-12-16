#!/bin/sh
# External structured fact: deployment tier, derived from the FinCore host naming pattern.
case "$(hostname -s)" in
  web[0-9]*) tier=web ;;
  db[0-9]*)  tier=database ;;
  lb[0-9]*)  tier=loadbalancer ;;
  puppet*)   tier=primary ;;
  *)         tier=unknown ;;
esac
printf '{"fincore_deployment":{"tier":"%s"}}\n' "$tier"
