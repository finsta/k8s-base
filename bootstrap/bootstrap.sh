#!/usr/bin/env bash
# Bootstrap a new cluster (laptop): what it needs before Flux can run it.
#
#   bootstrap/bootstrap.sh --env FILE [--kubeconfig FILE] [--age-key FILE]
#                          [--git-key FILE] [--dry-run | --confirm] [STEP...]
#
# FILE holds the cluster's variables as shell assignments (lab-infra renders it
# as build/cluster/cluster.env); nothing here knows where they came from. The
# kubeconfig defaults to $KUBECONFIG. The two keys are read once, at the start,
# so they can be process substitutions (<(sops -d ...)) and never touch disk:
#   --age-key  the cluster's age private key (AGE-SECRET-KEY-1...), for sops
#   --git-key  the Flux repo's SSH deploy key (OpenSSH private key), for flux
# Each is handed only to the step that needs it, in its environment.
#
# Steps run in order, each idempotent and safe to rerun:
#   gateway-api  the Gateway API CRDs, vendored in crds/gateway-api/<version>/
#                (GATEWAY_API_VERSION, GATEWAY_API_CHANNEL). Before the CNI:
#                Cilium's Gateway API controller needs them when it starts.
#   cni          the CNI named by CNI: cni/$CNI/install.sh (contract in
#                cni/README.md). Done when every node is Ready.
#   sops         the flux-system/sops-age Secret (age.agekey) Flux decrypts with.
#                Never replaces a different key: delete the Secret to rotate.
#   flux         the cluster-vars ConfigMap (every variable in FILE), the Flux
#                Operator (FLUX_OPERATOR_VERSION) and the FluxInstance
#                (FLUX_VERSION). With FLUX_REPO set, also the deploy key Secret
#                and the sync of FLUX_REPO at FLUX_BRANCH, FLUX_PATH; without it,
#                Flux runs with nothing to sync.
# With no STEP, all of them. --dry-run (the default) checks each step against the
# cluster (server-side dry runs) and says what it would change; --confirm does it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_cmd kubectl helm jq yq perl

env_file="" MODE=dry-run steps=() age_key="" git_key=""
while (($#)); do
  case $1 in
    --env)        env_file=${2:?--env needs a file}; shift ;;
    --kubeconfig) KUBECONFIG=${2:?--kubeconfig needs a file}; shift ;;
    --age-key)    age_key=$(cat "${2:?--age-key needs a file}") || die "can't read --age-key $2"; shift ;;
    --git-key)    git_key=$(cat "${2:?--git-key needs a file}") || die "can't read --git-key $2"; shift ;;
    --dry-run)    MODE=dry-run ;;
    --confirm)    MODE=confirm ;;
    -h|--help)    sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           die "unknown argument: $1" ;;
    *)            steps+=("$1") ;;
  esac
  shift
done
[[ -n $env_file ]] || die "--env FILE is required"
[[ -f $env_file ]] || die "env file not found: $env_file"
[[ -n ${KUBECONFIG:-} && -f $KUBECONFIG ]] || die "no kubeconfig (--kubeconfig FILE or \$KUBECONFIG)"

# Every variable in the file is exported, so steps and subst see them.
set -a
source "$env_file"
set +a
BOOTSTRAP_ENV_FILE=$(cd "$(dirname "$env_file")" && pwd)/$(basename "$env_file")
export MODE KUBECONFIG K8S_BASE_ROOT BOOTSTRAP_ENV_FILE

# Steps are steps/NN-<name>.sh, run in NN order.
mapfile -t all < <(cd "$K8S_BASE_ROOT/bootstrap/steps" && ls [0-9][0-9]-*.sh | sort)
names() { local f; for f in "${all[@]}"; do f=${f#[0-9][0-9]-}; echo "${f%.sh}"; done; }
if ((${#steps[@]} == 0)); then
  mapfile -t steps < <(names)
else
  for s in "${steps[@]}"; do names | grep -qx "$s" || die "unknown step $s (steps: $(names | xargs))"; done
fi

log "Cluster:    ${CLUSTER_NAME:-?} ($(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}'))"
log "k8s-base:   $(git -C "$K8S_BASE_ROOT" describe --always --dirty 2>/dev/null || echo 'not a git checkout')"
kubectl get --raw /readyz >/dev/null || die "the API server isn't ready"

for f in "${all[@]}"; do
  name=${f#[0-9][0-9]-}
  name=${name%.sh}
  printf '%s\n' "${steps[@]}" | grep -qx "$name" || continue
  log ""
  log "== $name"
  # a key goes only to the step that uses it
  keys=()
  case $name in
    sops) keys=(BOOTSTRAP_AGE_KEY="$age_key") ;;
    flux) keys=(BOOTSTRAP_GIT_KEY="$git_key") ;;
  esac
  env "${keys[@]}" bash "$K8S_BASE_ROOT/bootstrap/steps/$f" </dev/null
done
confirm || { log ""; log "Dry run: nothing changed. Rerun with --confirm."; }
