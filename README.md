# k8s-base

What a new Kubernetes cluster needs before Flux can run it: the Gateway API CRDs, the CNI, and later the SOPS age secret and Flux itself. It runs once from the laptop against a cluster whose nodes are up but NotReady, because they have no CNI yet.

Nothing here knows how the cluster was built. Its only input is an **env file**: the cluster's variables as shell assignments, plus a kubeconfig. For the homelab, `lab-infra` renders the env file from its inventory (`build/cluster/cluster.env`) and pins this repo by commit (`cluster.base.ref`).

The same files serve the bootstrap now and Flux later:
- **Values and configs.** The Cilium values and configs are written with `${VAR}` placeholders. The bootstrap fills them from the env file. Under Flux, `postBuild.substituteFrom` fills them from a `cluster-vars` ConfigMap holding the same variables.
- **Adoption.** The phase 4 Flux repo adds this repo as a second `GitRepository` at the same ref. It adopts the Helm release and the CRDs from these same files, so nothing is defined twice.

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
| `gateway-api` | Applies the vendored Gateway API CRDs server-side and waits until they're established. Refuses to downgrade. | `GATEWAY_API_VERSION`, `GATEWAY_API_CHANNEL` |
| `cni` | Runs `cni/$CNI/install.sh` (contract in [cni/README.md](cni/README.md)). Done when every node is Ready. | `CNI`, plus whatever that CNI needs |
| `sops` | Creates the `flux-system/sops-age` Secret (`age.agekey`) from `--age-key`. Leaves an identical key alone. Never replaces a different key, because that would break decryption; delete the Secret by hand to rotate. | `--age-key` |
| `flux` | Applies the `flux-system/cluster-vars` ConfigMap, with every variable in the env file. Installs the Flux Operator (Helm release `flux-operator`). Applies the `FluxInstance` from `flux/flux-instance.yaml`, whose sync Kustomization decrypts with `sops-age` and substitutes from `cluster-vars`. With `FLUX_REPO` set, it also creates the `flux-system/flux-system` deploy-key Secret, using the host keys pinned in `flux/known_hosts`, and syncs `FLUX_REPO` at `FLUX_BRANCH`, `FLUX_PATH`. It waits for the FluxInstance to be Ready. With a sync, that includes the sync Kustomization, so `FLUX_PATH` must exist on `FLUX_BRANCH`, pushed. When it isn't Ready, the step says whether the fetch or the path failed. | `FLUX_OPERATOR_VERSION`, `FLUX_VERSION`, `FLUX_REPO`, `FLUX_BRANCH`, `FLUX_PATH`, `--git-key` |

Each step is idempotent. `--dry-run`, the default, runs server-side dry runs and changes nothing.

## Layout

```
bootstrap/                bootstrap.sh, lib.sh (helpers, ${VAR} substitution), steps/NN-<name>.sh
cni/<name>/install.sh     one per CNI; only cilium is built
crds/gateway-api/<ver>/   vendored release CRDs + SHA256SUMS + kustomization.yaml (vendor.sh adds a version)
flux/                     flux-instance.yaml (the FluxInstance), known_hosts (pinned Git host keys)
infrastructure/
  controllers/cilium/     values.yaml: Helm values for the bootstrap and the Flux HelmRelease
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
- **The operator's chart is pulled with an empty Docker config.** It's public, and a Docker Desktop credential helper in `~/.docker/config.json` breaks OCI pulls when Docker isn't running.

## Variable syntax

`${NAME}` is replaced with the variable's value, and an unset variable is an error. `$$` is a literal `$`. Flux's `postBuild` substitution reads the same syntax. Don't write `${...}` in a comment in these files, because it gets substituted too.
