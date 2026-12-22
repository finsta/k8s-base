# k8s-base

What a new Kubernetes cluster needs before Flux can run it: the Gateway API CRDs, the CNI, and later the SOPS age secret and Flux itself. It runs once from the laptop against a cluster whose nodes are up but NotReady, because they have no CNI yet.

Nothing here knows how the cluster was built. Its only input is an **env file**: the cluster's variables as shell assignments, plus a kubeconfig. For the homelab, `lab-infra` renders the env file from its inventory (`build/cluster/cluster.env`) and pins this repo by commit (`cluster.base.ref`).

The same files serve the bootstrap first and Flux afterwards:
- **Values and configs.** The Cilium values and configs are written with `${VAR}` placeholders. The bootstrap fills them from the env file. Under Flux, `postBuild.substituteFrom` fills them from a `cluster-vars` ConfigMap holding the same variables.
- **Adoption.** The Flux repo adds this repo as a second `GitRepository` at the same ref (`K8S_BASE_REF`) and points one Flux Kustomization at each of these paths, so nothing is defined twice:

  | Path | Adopts |
  |---|---|
  | `crds/gateway-api/<GATEWAY_API_VERSION>` | the Gateway API CRDs (no substitution) |
  | `infrastructure/controllers/<CNI>` | the CNI's Helm release, through a HelmRelease with `values.yaml` as its values |
  | `infrastructure/configs/<CNI>` | the LB IPAM pool and L2 announcement policy |
  | `flux` | Flux itself: the `flux-operator` release, through a HelmRelease, and the `FluxInstance` with its sync |

  All but the CRDs substitute from `cluster-vars`. For the homelab these Kustomizations are in wtflux, `clusters/lab/k8s-base.yaml`.
- **Handover.** Once a Flux Kustomization applies an object (it carries kustomize-controller's labels), the step that made it leaves it alone and says so. Flux applies the same files with the same variables, and a changed value applied by the bootstrap would conflict with Flux's field manager. So after adoption, a version or value change goes: edit the env file's source, rerun the bootstrap, which updates `cluster-vars`, and Flux follows. The `cluster-vars` ConfigMap, `sops-age` and the deploy-key Secret never go in git and always stay with the bootstrap.

## Usage

```bash
bootstrap/bootstrap.sh --env ~/lab-infra/build/cluster/cluster.env \
                       --kubeconfig ~/lab-infra/build/cluster/kubeconfig            # dry run
bootstrap/bootstrap.sh --env … --kubeconfig … --confirm cni                         # one step
bootstrap/bootstrap.sh --env … --kubeconfig … \
  --age-key <(sops -d --extract '["private_key"]' ~/lab-infra/secrets/cluster-age.sops.yaml) \
  --git-key <(sops -d --extract '["private_key"]' ~/lab-infra/secrets/flux-git-key.sops.yaml) \
  --confirm                                                                         # all steps
```

The two keys are read once, at the start, so process substitutions work and the keys never touch disk. Each key is handed only to the step that uses it. Once their Secrets exist, reruns don't need the keys.

It needs kubectl, helm (4.x), jq, yq (mikefarah v4) and perl.

## Steps

| Step | Does | Reads |
|---|---|---|
| `gateway-api` | Applies the vendored Gateway API CRDs server-side and waits until they're established. Refuses to downgrade, even once Flux owns them. | `GATEWAY_API_VERSION`, `GATEWAY_API_CHANNEL` |
| `cni` | Runs `cni/$CNI/install.sh` (contract in [cni/README.md](cni/README.md)). Done when every node is Ready. | `CNI`, plus whatever that CNI needs |
| `sops` | Creates the `flux-system/sops-age` Secret (`age.agekey`) from `--age-key`. Leaves an identical key alone. Never replaces a different key, because that would break decryption; delete the Secret by hand to rotate. | `--age-key` |
| `flux` | Applies the `flux-system/cluster-vars` ConfigMap, with every variable in the env file and labelled `reconcile.fluxcd.io/watch: Enabled`, so Flux reacts to a change at once. Installs the Flux Operator (Helm release `flux-operator`). Applies the `FluxInstance` from `flux/flux-instance.yaml`, whose sync Kustomization decrypts with `sops-age` and substitutes from `cluster-vars`. With `FLUX_REPO` set, it also creates the `flux-system/flux-system` deploy-key Secret, using the host keys pinned in `flux/known_hosts`, and syncs `FLUX_REPO` at `FLUX_BRANCH`, `FLUX_PATH` (`flux/sync.yaml`). It waits for the FluxInstance to be Ready. With a sync, that includes the sync Kustomization, so `FLUX_PATH` must exist on `FLUX_BRANCH`, pushed. When it isn't Ready, the step says whether the fetch or the path failed. | `FLUX_OPERATOR_VERSION`, `FLUX_VERSION`, `FLUX_REPO`, `FLUX_BRANCH`, `FLUX_PATH`, `--git-key` |

Each step is idempotent, and leaves whatever Flux has adopted alone (Handover, above). `--dry-run`, the default, runs server-side dry runs and changes nothing.

## Layout

```
bootstrap/                bootstrap.sh, lib.sh (helpers, ${VAR} substitution), steps/NN-<name>.sh
cni/<name>/install.sh     one per CNI; only cilium is built
crds/gateway-api/<ver>/   vendored release CRDs + SHA256SUMS + kustomization.yaml (vendor.sh adds a version)
flux/                     flux-instance.yaml (the FluxInstance), sync.yaml (its sync of the Flux repo),
                          operator.yaml (HelmRelease for the operator), kustomization.yaml (for Flux),
                          known_hosts (pinned Git host keys)
infrastructure/
  controllers/cilium/     values.yaml: Helm values for the bootstrap and the Flux HelmRelease;
                          helmrelease.yaml, kustomization.yaml (for Flux)
  configs/cilium/         LB IPAM pool, L2 announcement policy
```

## Versions

Versions come from the env file, not from this repo, apart from the vendored Gateway API files:

| Variable | Now | Notes |
|---|---|---|
| `CNI_VERSION` | 1.20.6 | Cilium 1.20 is tested up to Kubernetes 1.36. RKE2 v1.37.4 bundles 1.20.5. Move to 1.21 at its GA. |
| `GATEWAY_API_VERSION` | v1.6.3 (standard) | What Cilium 1.20 requires. The standard channel includes TLSRoute. |

To move Gateway API: run `crds/gateway-api/vendor.sh <version>`, commit, then change the variable.

## Flux

- **One instance.** The Flux Operator only reconciles a `FluxInstance` named `flux` in its own namespace (`flux-system`). Its sync objects, a GitRepository and a Kustomization, are both named `flux-system`.
- **Git host keys are pinned, never scanned.** `flux/known_hosts` holds github.com's ed25519 key, checked against GitHub's published fingerprint `SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU`. To sync from another host, add its key there first.
- **`FLUX_REPO` must be an `ssh://` URL.** Flux doesn't take scp-style `git@host:path`.
- **The sync Kustomization substitutes `cluster-vars` across everything under `FLUX_PATH`.** That includes Kustomization objects defined there, and the substitution happens before they're applied. A child Kustomization that needs the variables itself sets its own `postBuild.substituteFrom`.
- **Flux manages itself** once the Flux repo applies `flux/` (see Adoption). The FluxInstance and the operator's HelmRelease carry `kustomize.toolkit.fluxcd.io/prune: disabled`, and the Cilium HelmRelease does too, so moving one between paths in git never uninstalls it.
- **kustomize-controller runs with `--override-manager=k8s-base`** (a patch in the FluxInstance). Objects the bootstrap applied keep its field manager until Flux applies them; then kustomize-controller drops it, so Flux alone owns every field and a field removed in git is removed in the cluster. helm-controller adopts the Helm releases by upgrading them to the next revision. They were installed by the Helm 4 CLI with server-side apply, and helm-controller's upgrades follow that and force conflicts with other field managers. The CLI's field manager (`helm`) stays on every object, though, and Helm has no flag to rename it. So once a release's HelmRelease is Ready, the `cni` and `flux` steps remove the `helm` entries from its objects' managedFields (`drop_helm_cli_manager` in `bootstrap/lib.sh`). That needs a bootstrap run *after* the adoption: on a new cluster, run the bootstrap twice.
- **Adoption restarts the Cilium agents and the operator once.** Cilium's chart defaults `k8s.apiServerURLs` to null, and its DaemonSet checks `hasKey`: the CLI keeps the null key and renders an empty `--k8s-api-server-urls=`, but helm-controller drops it. The operator's chart comes from an OCIRepository, so its version gains the digest (`0.65.0+<digest>`) and the `helm.sh/chart` label changes. Both are harmless.
- **The operator's chart is pulled with an empty Docker config.** It's public, and a Docker Desktop credential helper in `~/.docker/config.json` breaks OCI pulls when Docker isn't running.

## Variable syntax

`${NAME}` is replaced with the variable's value, and an unset variable is an error. `$$` is a literal `$`. Flux's `postBuild` substitution reads the same syntax, but replaces an unset variable with an empty string. Don't write `${...}` in a comment in these files, because it gets substituted too.
