# Shared helpers for the bootstrap and its steps. Source, don't execute.
# bootstrap.sh exports MODE (dry-run or confirm), KUBECONFIG, K8S_BASE_ROOT and
# the cluster's variables before running a step.

K8S_BASE_ROOT=${K8S_BASE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null || die "missing required command: $c"
  done
}

# need VAR...: each must be set (they come from the cluster's env file)
need() {
  local v
  for v in "$@"; do
    [[ -n ${!v:-} ]] || die "$v is not set (the cluster's env file)"
  done
}

confirm() { [[ ${MODE:-dry-run} == confirm ]]; }

# subst FILE: FILE with each ${VAR} replaced by its value, and $$ by $. The same
# syntax Flux's postBuild substitution reads, so a file means the same thing at
# bootstrap and under Flux. An unset variable is an error, not an empty string.
subst() {
  perl -pe 's/\$\$|\$\{([A-Za-z_][A-Za-z0-9_]*)\}/
    $& eq q($$) ? q($) : defined $ENV{$1} ? $ENV{$1} : die "$ARGV: \${$1} is not set\n"/ge' "$1"
}

# apply_ns NAMESPACE: create it if it's missing
apply_ns() {
  kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply --server-side --field-manager=k8s-base -f - >/dev/null
}

# secret_matches NAMESPACE NAME KEY VALUE: the Secret exists and KEY holds VALUE
secret_matches() {
  local have
  have=$(kubectl -n "$1" get secret "$2" -o jsonpath="{.data.${3//./\\.}}" 2>/dev/null | base64 -d 2>/dev/null) || return 1
  [[ $have == "$4" ]]
}
secret_exists() { kubectl -n "$1" get secret "$2" >/dev/null 2>&1; }

# flux_owner KIND NAME [NAMESPACE]: prints the Flux Kustomization (namespace/name)
# that applies the object, from kustomize-controller's labels; 1 if none does
# (or KIND doesn't exist yet). Once Flux owns something the bootstrap installed,
# a step leaves it alone: Flux applies the same files with the same variables
# (cluster-vars), and a changed value applied here would conflict with Flux's
# field manager.
flux_owner() {
  local ns=() owner
  [[ -n ${3:-} ]] && ns=(-n "$3")
  owner=$(kubectl "${ns[@]}" get "$1" "$2" -o json 2>/dev/null | jq -r '.metadata.labels // {}
    | select(has("kustomize.toolkit.fluxcd.io/name"))
    | .["kustomize.toolkit.fluxcd.io/namespace"] + "/" + .["kustomize.toolkit.fluxcd.io/name"]') || return 1
  [[ -n $owner ]] || return 1
  printf '%s\n' "$owner"
}

# wait_until DESC TIMEOUT COMMAND...: poll every 10 s; 1 on timeout
wait_until() {
  local desc=$1 t=$2 i=0
  shift 2
  until "$@" >/dev/null 2>&1; do
    ((i >= t)) && { warn "timed out waiting for $desc"; return 1; }
    sleep 10
    i=$((i + 10))
  done
  return 0
}
