#!/usr/bin/env bash
# Vendor a Gateway API release's CRDs (laptop).
#
#   crds/gateway-api/vendor.sh VERSION [CHANNEL...]
#
# Downloads <channel>-install.yaml (default: standard) from the GitHub release
# into crds/gateway-api/VERSION/, records its sha256 in SHA256SUMS and writes the
# kustomization.yaml Flux uses later. Review the diff and commit. The bootstrap
# applies only vendored, checksummed files.
set -euo pipefail
source "$(dirname "$0")/../../bootstrap/lib.sh"
require_cmd curl shasum

case ${1:-} in ""|-h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
version=$1
shift
[[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must look like v1.6.3"
channels=("$@")
((${#channels[@]})) || channels=(standard)

dir=$K8S_BASE_ROOT/crds/gateway-api/$version
mkdir -p "$dir"
for c in "${channels[@]}"; do
  url=https://github.com/kubernetes-sigs/gateway-api/releases/download/$version/$c-install.yaml
  log "downloading $url"
  curl -fsSL --retry 3 -o "$dir/$c-install.yaml.tmp" "$url"
  grep -q "gateway.networking.k8s.io/bundle-version: $version" "$dir/$c-install.yaml.tmp" \
    || { rm -f "$dir/$c-install.yaml.tmp"; die "$url isn't Gateway API $version"; }
  mv "$dir/$c-install.yaml.tmp" "$dir/$c-install.yaml"
done

(cd "$dir" && shasum -a 256 ./*-install.yaml | sed 's| \./| |' >SHA256SUMS)
{
  echo "# Gateway API $version CRDs, vendored by crds/gateway-api/vendor.sh. For Flux later;"
  echo "# the bootstrap applies the <channel>-install.yaml it's given."
  echo "apiVersion: kustomize.config.k8s.io/v1beta1"
  echo "kind: Kustomization"
  echo "resources:"
  for f in "$dir"/*-install.yaml; do echo "  - ${f##*/}"; done
} >"$dir/kustomization.yaml"
log "vendored in $dir:"
sed 's/^/  /' "$dir/SHA256SUMS"
