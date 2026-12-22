# CNIs

One directory per CNI the bootstrap can install. The cluster's env file chooses one with `CNI=<name>`, and the bootstrap's `cni` step runs `cni/<name>/install.sh`. Only `cilium` is built.

## Contract for `cni/<name>/install.sh`

**What it gets.** It runs with bash, from any directory, with these exported:
- `MODE`: `dry-run` or `confirm`. Test it with `confirm` from `bootstrap/lib.sh`.
- `KUBECONFIG`, for kubectl and helm.
- `K8S_BASE_ROOT`.
- Every variable from the cluster's env file.

It sources `bootstrap/lib.sh` for `need`, `subst`, `wait_until`, `log` and `die`.

**What it must do:**
- **Check its inputs first.** Declare the variables it reads with `need`. If it can't do what the env file asks, refuse: for example, a CNI that can't replace kube-proxy when `KUBE_PROXY_REPLACEMENT` is `true`.
- **Respect dry-run.** With `MODE=dry-run`, change nothing. Validate against the cluster where possible (`kubectl apply --dry-run=server`, `helm … --dry-run=server`) and say what it would do. A dry run of a new cluster runs before the `gateway-api` step has applied anything, so a missing prerequisite is a note in a dry run and an error with `--confirm`.
- **Be idempotent.** Rerunning it on an installed cluster upgrades or leaves things alone, and never reinstalls from scratch.
- **Install so Flux can adopt.** Use the same release name, namespace and values as the Flux HelmRelease. `infrastructure/controllers/<name>/` holds the values file and a `kustomization.yaml` that Flux applies: the HelmRelease, its chart source, and the values as a ConfigMap. Flux then adopts the release instead of fighting it. Cluster-specific config such as pools and policies goes under `infrastructure/configs/<name>/`, also applied from those files, with a `kustomization.yaml` for Flux.
- **Leave what Flux owns alone.** Once Flux has applied the HelmRelease (`flux_owner` in `bootstrap/lib.sh`), skip the Helm install; the same goes for the configs. Still wait for the network.
- **Finish only when the network works.** On `confirm`, return only when every node is `Ready`, and exit non-zero otherwise.

**On the RKE2 side** (lab-infra), the nodes run `cni: none`. Kube-proxy is disabled when `KUBE_PROXY_REPLACEMENT` is `true`. containerd uses the standard `/opt/cni/bin` and `/etc/cni/net.d`, the same paths RKE2's own CNI charts use.

## cilium

`cilium/install.sh` installs the upstream chart, `https://helm.cilium.io` at `CNI_VERSION`, as release `cilium` in `kube-system`. The values are in `infrastructure/controllers/cilium/values.yaml`:
- kube-proxy replacement, talking to `localhost:6443` on each node;
- `devices` limited to `NODE_INTERFACE`;
- native routing of `POD_CIDR`, with direct node routes and eBPF masquerade;
- L2 announcements;
- Gateway API.

For Flux, `infrastructure/controllers/cilium/` has the HelmRelease (chart repo `https://helm.cilium.io`, `CNI_VERSION`) and the `cilium-values` ConfigMap made from `values.yaml`.

After the install it applies the LB IPAM pool (`LB_POOL_START`–`LB_POOL_END`) and the L2 announcement policy (`^NODE_INTERFACE$`) from `infrastructure/configs/cilium/`. Then it waits for every node to be Ready.

Reads: `CNI_VERSION CLUSTER_NAME KUBE_PROXY_REPLACEMENT POD_CIDR NODE_INTERFACE LB_POOL_START LB_POOL_END`.
