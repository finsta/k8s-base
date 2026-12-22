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

# release_objects RELEASE NAMESPACE: the release's live objects, one compact JSON
# per line, with their managedFields. Objects in the manifest without a namespace
# get the release's (kubectl drops it again for cluster-scoped kinds).
release_objects() {
  helm -n "$2" get manifest "$1" \
    | NS=$2 yq '.metadata.namespace = (.metadata.namespace // strenv(NS))' \
    | kubectl get -f - --ignore-not-found --show-managed-fields -o json \
    | jq -c 'if .kind == "List" then .items[] else . end'
}

# drop_helm_cli_manager RELEASE NAMESPACE: once helm-controller runs a release the
# bootstrap installed (its HelmRelease is Ready), remove the Helm CLI's field
# manager (helm) from the release's objects. The CLI installed with server-side
# apply and still co-owns every field of its render, so a field a later chart
# drops would stay in the cluster. Helm has no flag to name its field manager,
# so this is done after the adoption, on the next run. Only objects that
# helm-controller also applies are touched. Idempotent; honours MODE.
drop_helm_cli_manager() {
  local rel=$1 ns=$2 ready objs stale n o ref i patch nsarg count=0
  ready=$(kubectl -n "$ns" get helmreleases.helm.toolkit.fluxcd.io "$rel" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  if [[ $ready != True ]]; then
    log "  HelmRelease $ns/$rel isn't Ready yet: the Helm CLI's field manager is dropped on a later run"
    return 0
  fi
  objs=$(release_objects "$rel" "$ns") || die "can't list the objects of release $ns/$rel"
  # kind.group/name and namespace of each object the CLI still co-owns
  stale=$(jq -r 'select(any(.metadata.managedFields[]?; .manager == "helm"))
    | select(any(.metadata.managedFields[]?; .manager == "helm-controller"))
    | (.kind + "." + (.apiVersion | if test("/") then split("/")[0] else "" end) | rtrimstr("."))
      + "/" + .metadata.name + " " + (.metadata.namespace // "")' <<<"$objs")
  n=$(jq -r 'select(any(.metadata.managedFields[]?; .manager == "helm"))
    | select(any(.metadata.managedFields[]?; .manager == "helm-controller") | not) | .metadata.name' <<<"$objs" | grep -c . || true)
  ((n == 0)) || warn "$n objects of release $ns/$rel carry the Helm CLI's field manager but not helm-controller's: left alone"
  if [[ -z $stale ]]; then
    log "  release $ns/$rel: no Helm CLI field manager left"
    return 0
  fi
  n=$(grep -c . <<<"$stale")
  if ! confirm; then
    log "  would: drop the Helm CLI's field manager (helm) from $n objects of release $ns/$rel"
    return 0
  fi
  while read -r ref o; do
    nsarg=()
    [[ -z $o ]] || nsarg=(-n "$o")
    # Fresh read per object, and the patch tests resourceVersion: a controller
    # writing in between (status updates) makes it retry instead of losing that
    # write's managedFields entry.
    for i in 1 2 3; do
      patch=$(kubectl "${nsarg[@]}" get "$ref" --show-managed-fields -o json | jq -c '
        [{op: "test", path: "/metadata/resourceVersion", value: .metadata.resourceVersion},
         {op: "replace", path: "/metadata/managedFields", value: [.metadata.managedFields[] | select(.manager != "helm")]}]')
      kubectl "${nsarg[@]}" patch "$ref" --type=json -p "$patch" >/dev/null 2>&1 && { count=$((count + 1)); continue 2; }
    done
    die "can't drop the Helm CLI's field manager from $ref ${o:+in $o} (it kept changing; rerun)"
  done <<<"$stale"
  log "  + dropped the Helm CLI's field manager (helm) from $count objects of release $ns/$rel"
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
