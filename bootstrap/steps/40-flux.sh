#!/usr/bin/env bash
# Step flux: Flux, run by the Flux Operator.
#   1. the flux-system/cluster-vars ConfigMap: every variable in the env file, for
#      postBuild.substituteFrom, so Flux fills in the same values the bootstrap did.
#      Labelled for Flux to watch, so a change reaches every Kustomization that
#      substitutes from it at once, not at its next interval.
#   2. the Flux Operator, Helm release flux-operator (FLUX_OPERATOR_VERSION)
#   3. with FLUX_REPO set: the flux-system Secret with the deploy key (from
#      bootstrap.sh --git-key, in BOOTSTRAP_GIT_KEY) and known_hosts from
#      flux/known_hosts (pinned host keys, never scanned)
#   4. the FluxInstance (flux/flux-instance.yaml, FLUX_VERSION), with the sync in
#      flux/sync.yaml (FLUX_REPO at FLUX_BRANCH, FLUX_PATH) when FLUX_REPO is set
# Once Flux manages itself (flux/kustomization.yaml, applied by a Kustomization in
# the Flux repo), 2 and 4 are left to Flux, which gets the versions from
# cluster-vars; 1 and 3 always stay here, since they never go in git. Once
# helm-controller runs the operator's release, the Helm CLI's field manager is
# dropped from its objects (drop_helm_cli_manager in lib.sh).
# Done when the FluxInstance is Ready. With a sync, its health check covers the
# sync Kustomization, so it's Ready only once FLUX_PATH in the Flux repo builds
# and applies; when it isn't, this says whether the fetch or the path failed.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
need FLUX_OPERATOR_VERSION FLUX_VERSION BOOTSTRAP_ENV_FILE

NS=flux-system
CHART=oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator
git_key=${BOOTSTRAP_GIT_KEY:-}
unset BOOTSTRAP_GIT_KEY

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- 1. cluster-vars: the env file's variables, with the values bootstrap.sh exported
names=$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$BOOTSTRAP_ENV_FILE")
literals=()
for v in $names; do literals+=(--from-literal="$v=${!v}"); done
kubectl -n "$NS" create configmap cluster-vars "${literals[@]}" --dry-run=client -o yaml >"$tmp/cluster-vars.yaml"
yq -i '.metadata.labels["reconcile.fluxcd.io/watch"] = "Enabled"' "$tmp/cluster-vars.yaml"

# --- 2. the operator. The chart is public: an empty Docker config keeps Helm away
# from credential helpers (Docker Desktop's breaks OCI pulls without Docker running).
mkdir -p "$tmp/docker"
echo '{}' >"$tmp/docker/config.json"
ophelm() { DOCKER_CONFIG=$tmp/docker helm "$@"; }
op_args=(upgrade --install flux-operator "$CHART" --version "${FLUX_OPERATOR_VERSION#v}" --namespace "$NS")
have=$(helm -n "$NS" list --filter '^flux-operator$' -o json | jq -r '.[0].chart // empty')
log "  operator installed: ${have:-none}; want flux-operator-${FLUX_OPERATOR_VERSION#v}"
op_owner=$(flux_owner helmreleases.helm.toolkit.fluxcd.io flux-operator "$NS") || op_owner=""
[[ -z $op_owner ]] || log "  operator managed by Flux (Kustomization $op_owner): left alone"

# --- 3. the deploy key, only with a Flux repo
if [[ -n ${FLUX_REPO:-} ]]; then
  need FLUX_BRANCH FLUX_PATH
  # Flux takes ssh:// URLs only (not scp-style git@host:path)
  [[ $FLUX_REPO =~ ^ssh://[^@/]+@([^/:]+)(:[0-9]+)?/.+ ]] || die "FLUX_REPO must be ssh://user@host/path, got $FLUX_REPO"
  host=${BASH_REMATCH[1]}
  grep -q "^$host " "$K8S_BASE_ROOT/flux/known_hosts" || die "no host key for $host in flux/known_hosts (add the host's published key)"
  grep "^$host " "$K8S_BASE_ROOT/flux/known_hosts" >"$tmp/known_hosts"
  subst "$K8S_BASE_ROOT/flux/sync.yaml" >"$tmp/sync.yaml"
  GIT_SECRET=$(yq '.spec.sync.pullSecret' "$tmp/sync.yaml")
  if [[ -n $git_key ]]; then
    # format only: ssh-keygen would need the key in a 0600 file to check more
    [[ $(head -1 <<<"$git_key") == "-----BEGIN OPENSSH PRIVATE KEY-----" && $(tail -1 <<<"$git_key") == "-----END OPENSSH PRIVATE KEY-----" ]] \
      || die "--git-key isn't an OpenSSH private key"
    log "  deploy key: given (its public half must be a deploy key on $FLUX_REPO)"
  elif ! secret_exists "$NS" "$GIT_SECRET"; then
    confirm && die "FLUX_REPO is set but $NS/$GIT_SECRET doesn't exist: give the deploy key with --git-key"
    log "  would need --git-key: $NS/$GIT_SECRET doesn't exist"
  fi
fi

# --- 4. the FluxInstance
subst "$K8S_BASE_ROOT/flux/flux-instance.yaml" >"$tmp/flux-instance.yaml"
if [[ -n ${FLUX_REPO:-} ]]; then
  SYNC=$tmp/sync.yaml yq -i '.spec.sync = load(strenv(SYNC)).spec.sync' "$tmp/flux-instance.yaml"
  log "  sync: $FLUX_REPO $FLUX_BRANCH:$FLUX_PATH"
else
  log "  sync: none (FLUX_REPO isn't set)"
fi
fi_owner=$(flux_owner fluxinstances.fluxcd.controlplane.io flux "$NS") || fi_owner=""
[[ -z $fi_owner ]] || log "  FluxInstance managed by Flux (Kustomization $fi_owner): left alone"

if ! confirm; then
  if kubectl get namespace "$NS" >/dev/null 2>&1; then
    kubectl apply --server-side --field-manager=k8s-base --dry-run=server -f "$tmp/cluster-vars.yaml" >/dev/null
    log "  would: apply $NS/cluster-vars ($(wc -w <<<"$names" | tr -d ' ') variables; server-side dry run OK)"
  else
    log "  would: create namespace $NS and apply $NS/cluster-vars ($(wc -w <<<"$names" | tr -d ' ') variables)"
  fi
  if [[ -z $op_owner ]]; then
    ophelm "${op_args[@]}" --create-namespace --dry-run=server >/dev/null
    log "  would: helm upgrade --install flux-operator ${FLUX_OPERATOR_VERSION#v} (server-side dry run OK)"
  else
    drop_helm_cli_manager flux-operator "$NS"
  fi
  [[ -n ${FLUX_REPO:-} && -n $git_key ]] && log "  would: apply $NS/$GIT_SECRET (identity, known_hosts for $host)"
  if [[ -z $fi_owner ]]; then
    if kubectl get crd fluxinstances.fluxcd.controlplane.io >/dev/null 2>&1; then
      kubectl apply --server-side --field-manager=k8s-base --dry-run=server -f "$tmp/flux-instance.yaml" >/dev/null
      log "  would: apply FluxInstance flux (Flux $FLUX_VERSION; server-side dry run OK)"
    else
      log "  would: apply FluxInstance flux (Flux $FLUX_VERSION) once the operator's CRDs exist"
    fi
  fi
  exit 0
fi

apply_ns "$NS"
log "  + apply $NS/cluster-vars"
kubectl apply --server-side --field-manager=k8s-base -f "$tmp/cluster-vars.yaml" >/dev/null

if [[ -z $op_owner ]]; then
  log "  + helm upgrade --install flux-operator ${FLUX_OPERATOR_VERSION#v}"
  ophelm "${op_args[@]}" --wait --timeout 10m
else
  drop_helm_cli_manager flux-operator "$NS"
fi
kubectl wait --for=condition=Established --timeout=60s crd/fluxinstances.fluxcd.controlplane.io

if [[ -n ${FLUX_REPO:-} && -n $git_key ]]; then
  log "  + apply $NS/$GIT_SECRET"
  printf '%s\n' "$git_key" \
    | kubectl -n "$NS" create secret generic "$GIT_SECRET" --from-file=identity=/dev/stdin \
        --from-file=known_hosts="$tmp/known_hosts" --dry-run=client -o yaml \
    | kubectl apply --server-side --field-manager=k8s-base -f - >/dev/null
fi

if [[ -z $fi_owner ]]; then
  log "  + apply FluxInstance flux"
  kubectl apply --server-side --field-manager=k8s-base -f "$tmp/flux-instance.yaml" >/dev/null
fi
log "  waiting for the FluxInstance to be Ready (up to 10 min)"
if ! kubectl -n "$NS" wait fluxinstance/flux --for=condition=Ready --timeout=10m >/dev/null; then
  # The sync objects are named after the namespace: GitRepository and Kustomization flux-system.
  ready_msg() { kubectl -n "$NS" get "$1" flux-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null; }
  if [[ -n ${FLUX_REPO:-} ]]; then
    src=$(ready_msg gitrepository) ks=$(ready_msg kustomization)
    [[ $src == True* ]] || die "Flux can't fetch $FLUX_REPO (is the deploy key on the repo?): ${src#* }"
    [[ $ks == True* ]] || die "Flux fetched $FLUX_REPO but $FLUX_BRANCH:$FLUX_PATH doesn't build (pushed?): ${ks#* }. Flux retries by itself; rerun this step to check."
  fi
  kubectl -n "$NS" get fluxinstance flux -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
  die "the FluxInstance isn't Ready"
fi
kubectl -n "$NS" get fluxinstance flux
[[ -z ${FLUX_REPO:-} ]] || kubectl -n "$NS" get gitrepository,kustomization
