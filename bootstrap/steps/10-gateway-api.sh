#!/usr/bin/env bash
# Step gateway-api: the Gateway API CRDs, from the release vendored in
# crds/gateway-api/<GATEWAY_API_VERSION>/<GATEWAY_API_CHANNEL>-install.yaml.
# Applied server-side; Flux takes them over later from the same files. Refuses
# to downgrade, even once Flux owns them: Flux gets GATEWAY_API_VERSION from
# cluster-vars, which the flux step updates after this check.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
need GATEWAY_API_VERSION GATEWAY_API_CHANNEL

dir=$K8S_BASE_ROOT/crds/gateway-api/$GATEWAY_API_VERSION
file=$GATEWAY_API_CHANNEL-install.yaml
[[ -f $dir/$file ]] || die "Gateway API $GATEWAY_API_VERSION ($GATEWAY_API_CHANNEL) isn't vendored: crds/gateway-api/vendor.sh $GATEWAY_API_VERSION $GATEWAY_API_CHANNEL"
(cd "$dir" && grep " $file\$" SHA256SUMS | shasum -a 256 -c --status) || die "$dir/$file doesn't match SHA256SUMS"

have=$(kubectl get crd gateways.gateway.networking.k8s.io \
  -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || true)
log "  installed: ${have:-none}; vendored: $GATEWAY_API_VERSION ($GATEWAY_API_CHANNEL)"
if [[ -n $have && $have != "$GATEWAY_API_VERSION" ]]; then
  newest=$(printf '%s\n' "${have#v}" "${GATEWAY_API_VERSION#v}" | sort -V | tail -1)
  [[ $newest == "${GATEWAY_API_VERSION#v}" ]] || die "the cluster has Gateway API $have, newer than $GATEWAY_API_VERSION: refusing to downgrade"
fi
if owner=$(flux_owner crd gateways.gateway.networking.k8s.io); then
  log "  managed by Flux (Kustomization $owner): left alone"
  exit 0
fi

crds=$(awk '/^kind: CustomResourceDefinition/ {c = 1} c && /^  name:/ {print "crd/" $2; c = 0}' "$dir/$file")

if ! confirm; then
  kubectl apply --server-side --field-manager=k8s-base --dry-run=server -f "$dir/$file" >/dev/null
  log "  would: apply $file ($(wc -w <<<"$crds" | tr -d ' ') CRDs; server-side dry run OK)"
  exit 0
fi
kubectl apply --server-side --field-manager=k8s-base -f "$dir/$file"
# shellcheck disable=SC2086 # one argument per CRD
kubectl wait --for=condition=Established --timeout=60s $crds
log "  Gateway API $GATEWAY_API_VERSION ($GATEWAY_API_CHANNEL) established"
