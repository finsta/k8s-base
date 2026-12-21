#!/usr/bin/env bash
# Step cni: hand over to cni/$CNI/install.sh (the contract is in cni/README.md).
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
need CNI

installer=$K8S_BASE_ROOT/cni/$CNI/install.sh
[[ -f $installer ]] || die "CNI $CNI isn't built (cni/ has: $(cd "$K8S_BASE_ROOT/cni" && ls -d */ | tr -d / | xargs))"
log "  CNI: $CNI ${CNI_VERSION:-}"
exec bash "$installer"
