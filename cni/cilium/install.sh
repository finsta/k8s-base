#!/usr/bin/env bash
# CNI: Cilium (run by bootstrap step cni; contract in cni/README.md).
#
# Helm-installs the cilium chart at CNI_VERSION as release cilium in kube-system,
# the release a Flux HelmRelease adopts later, with the values in
# infrastructure/controllers/cilium/values.yaml (the cluster's variables filled
# in). Waits for the agents and operator, then applies the LB IPAM pool and L2
# announcement policy (infrastructure/configs/cilium) and waits for every node to
# be Ready.
#
# Once Flux owns them (the HelmRelease in infrastructure/controllers/cilium, and
# the configs), each is left to Flux, which gets CNI_VERSION and the rest from
# cluster-vars. REPO, RELEASE and NAMESPACE must match helmrelease.yaml. Once
# helm-controller runs the release, the Helm CLI's field manager is dropped from
# its objects (drop_helm_cli_manager in bootstrap/lib.sh).
set -euo pipefail
source "$(dirname "$0")/../../bootstrap/lib.sh"
need CNI_VERSION CLUSTER_NAME KUBE_PROXY_REPLACEMENT POD_CIDR NODE_INTERFACE LB_POOL_START LB_POOL_END

REPO=https://helm.cilium.io
RELEASE=cilium NAMESPACE=kube-system
values_src=$K8S_BASE_ROOT/infrastructure/controllers/cilium/values.yaml
configs=$K8S_BASE_ROOT/infrastructure/configs/cilium

# Cilium's Gateway API controller watches the Gateway API CRDs from its start.
# A dry run of a new cluster gets here before the gateway-api step made them.
if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  confirm && die "no Gateway API CRDs: run the gateway-api step first"
  log "  no Gateway API CRDs yet (the gateway-api step installs them first)"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
subst "$values_src" >"$tmp/values.yaml"
# configs in their own directory: kubectl apply -f DIR takes them all (-f takes one path)
mkdir "$tmp/configs"
for f in "$configs"/*.yaml; do
  [[ ${f##*/} == kustomization.yaml ]] && continue
  subst "$f" >"$tmp/configs/${f##*/}"
done

have=$(helm -n "$NAMESPACE" list --filter "^$RELEASE\$" -o json | jq -r '.[0].chart // empty')
log "  installed: ${have:-none}; want cilium-$CNI_VERSION"
helm_args=(upgrade --install "$RELEASE" cilium --repo "$REPO" --version "$CNI_VERSION"
           --namespace "$NAMESPACE" --values "$tmp/values.yaml")
rel_owner=$(flux_owner helmreleases.helm.toolkit.fluxcd.io "$RELEASE" "$NAMESPACE") || rel_owner=""
# the configs move to Flux together (one Kustomization): the pool stands for both
cfg_owner=$(flux_owner ciliumloadbalancerippools.cilium.io "$(yq '.metadata.name' "$configs/lb-pool.yaml")") || cfg_owner=""
[[ -z $rel_owner ]] || log "  release managed by Flux (Kustomization $rel_owner): left alone"
[[ -z $cfg_owner ]] || log "  LB IPAM pool and L2 policy managed by Flux (Kustomization $cfg_owner): left alone"

if ! confirm; then
  if [[ -z $rel_owner ]]; then
    helm "${helm_args[@]}" --dry-run=server >/dev/null
    log "  would: helm upgrade --install $RELEASE (cilium $CNI_VERSION; server-side dry run OK) with:"
    grep -v -e '^ *#' -e '^ *$' "$tmp/values.yaml" | sed 's/^/    /'
  else
    drop_helm_cli_manager "$RELEASE" "$NAMESPACE"
  fi
  if [[ -z $cfg_owner ]]; then
    if kubectl get crd ciliumloadbalancerippools.cilium.io >/dev/null 2>&1; then
      kubectl apply --server-side --field-manager=k8s-base --dry-run=server -f "$tmp/configs" >/dev/null
      log "  would: apply the LB IPAM pool and L2 policy (server-side dry run OK)"
    else
      log "  would: apply the LB IPAM pool ($LB_POOL_START-$LB_POOL_END) and L2 policy ($NODE_INTERFACE) once Cilium's CRDs exist"
    fi
  fi
  exit 0
fi

if [[ -z $rel_owner ]]; then
  log "  + helm upgrade --install $RELEASE cilium $CNI_VERSION"
  helm "${helm_args[@]}" --wait --timeout 15m
else
  drop_helm_cli_manager "$RELEASE" "$NAMESPACE"
fi
kubectl -n "$NAMESPACE" rollout status ds/cilium --timeout=10m
kubectl -n "$NAMESPACE" rollout status deploy/cilium-operator --timeout=10m

if [[ -z $cfg_owner ]]; then
  # The operator registers Cilium's CRDs after it starts.
  for crd in ciliumloadbalancerippools.cilium.io ciliuml2announcementpolicies.cilium.io; do
    wait_until "CRD $crd" 300 kubectl get crd "$crd" || die "Cilium didn't register $crd"
    kubectl wait --for=condition=Established --timeout=60s "crd/$crd"
  done
  log "  + apply the LB IPAM pool and L2 announcement policy"
  kubectl apply --server-side --field-manager=k8s-base -f "$tmp/configs"
fi

log "  waiting for every node to be Ready (up to 10 min)"
kubectl wait --for=condition=Ready node --all --timeout=10m
kubectl get nodes -o wide
