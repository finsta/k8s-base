#!/usr/bin/env bash
# Step sops: the flux-system/sops-age Secret, with the cluster's age private key
# as age.agekey (Flux detects age keys by the .agekey suffix). The key comes from
# bootstrap.sh --age-key, in BOOTSTRAP_AGE_KEY. A Secret that already holds the
# same key is left alone; one holding a different key is never replaced, because
# everything encrypted for it would stop decrypting: delete it by hand to rotate.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

NS=flux-system NAME=sops-age KEY=age.agekey
key=${BOOTSTRAP_AGE_KEY:-}
unset BOOTSTRAP_AGE_KEY

if [[ -z $key ]]; then
  if secret_exists "$NS" "$NAME"; then
    log "  $NS/$NAME exists; no --age-key given, left alone"
    exit 0
  fi
  confirm && die "$NS/$NAME doesn't exist: give the cluster's age key with --age-key"
  log "  would need --age-key: $NS/$NAME doesn't exist"
  exit 0
fi
# one X25519 identity, nothing else (age 1.4's post-quantum keys aren't for SOPS)
[[ $(grep -c . <<<"$key") == 1 && $key =~ ^AGE-SECRET-KEY-1[0-9A-Z]+$ ]] \
  || die "--age-key isn't a single age X25519 private key (AGE-SECRET-KEY-1...)"

if secret_matches "$NS" "$NAME" "$KEY" "$key"; then
  log "  $NS/$NAME holds this key; nothing to do"
  exit 0
fi
secret_exists "$NS" "$NAME" \
  && die "$NS/$NAME holds a different key; replacing it would break decryption. Delete it by hand to rotate."

if ! confirm; then
  log "  would: create namespace $NS (if missing) and Secret $NS/$NAME ($KEY)"
  exit 0
fi
apply_ns "$NS"
printf '%s\n' "$key" \
  | kubectl -n "$NS" create secret generic "$NAME" --from-file="$KEY=/dev/stdin" --dry-run=client -o yaml \
  | kubectl apply --server-side --field-manager=k8s-base -f - >/dev/null
secret_matches "$NS" "$NAME" "$KEY" "$key" || die "$NS/$NAME doesn't hold the key after creating it"
log "  created $NS/$NAME"
