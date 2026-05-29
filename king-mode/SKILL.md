---
name: king-mode
description: Build, harden, and operate production-grade Kubernetes dev/test clusters with vCluster — including vind (vCluster in Docker, the KinD alternative). Use this skill whenever the user wants to spin up, automate, verify, snapshot, expose, or tear down virtual Kubernetes clusters on Linux; mentions vcluster, vind, "vCluster in Docker", k3s/kind/minikube host backends, or asks to "make it production grade / ultra pro max / king mode". Also use when enhancing or extending the bundled vcluster-deploy.sh automation utility, generating CI workflows (setup-vind / GitHub Actions) for vClusters, or writing values.yaml for multi-node Docker-driver clusters. Trigger on phrases like "spin up a cluster", "vcluster automation", "deploy vind", "snapshot my cluster", "expose the cluster API", "king mode the script".
license: MIT
---

# King Mode — production-grade vCluster & vind automation

This skill packages a battle-tested, single-file Bash utility (`scripts/vcluster-deploy.sh`)
that takes a Linux machine from zero to a verified, running virtual Kubernetes
cluster and prints every connection detail. It supports five backends and the full
**vind** (vCluster in Docker) feature set.

## When to reach for this skill

- "Spin up a Kubernetes cluster for dev/testing" → run the utility.
- "Make it production grade / king mode / ultra pro max" → the utility already is;
  extend it following the conventions below.
- Anything mentioning **vind** / **vCluster in Docker** → use `--backend vind`.
- CI needs ephemeral clusters → point them at `loft-sh/setup-vind` or generate a
  GitHub Actions job that calls this script with `--vind --json`.

## What is vind (and why it's a backend here)

`vind` is **vCluster run via its Docker driver** — a KinD alternative that runs
Kubernetes clusters as Docker containers. It is not a separate binary: it is
`vcluster create <name> --driver docker` after `vcluster use driver docker`.

Requirements: **Docker running** + **vcluster CLI ≥ 0.34.0**.

vind's differentiators over KinD (reflected in the utility's behavior):
- **Sleep/Wake** — `vcluster pause` / `vcluster resume` (resume in ~3s) instead of delete+recreate.
- **Automatic LoadBalancers** out of the box — so `--expose` does NOT patch a NodePort for vind.
- **Snapshots/Restore** to OCI registries, S3, or local files (`vcluster snapshot create` / `vcluster restore`).
- **Pull-through image cache** via the local Docker daemon.
- **In-place K8s upgrades** (no cluster recreation).
- **Built-in Platform UI** at https://localhost:10443 — but it must be started
  **before** cluster creation or the cluster won't sync to the dashboard.
- **External nodes / hybrid** — join cloud instances via the built-in Tailscale VPN.

## The decision tree

```
What does the user want to run on?
├── Just Docker, fast, KinD-style, with sleep/snapshot → --backend vind   (needs Docker + vcluster ≥0.34)
├── A lightweight host k8s on the box                  → --backend k3s     (default; installs k3s)
├── Docker-based host k8s (classic)                    → --backend kind    (needs Docker)
├── A VM-based host k8s                                → --backend minikube
└── An existing reachable cluster (KUBECONFIG set)     → --backend existing
```

If unsure, run `scripts/vcluster-deploy.sh --doctor` first — it diagnoses the host
for the chosen backend without changing anything.

## How to run it

```bash
chmod +x scripts/vcluster-deploy.sh

# Always diagnose first
scripts/vcluster-deploy.sh --doctor

# vind: vCluster in Docker, verified
scripts/vcluster-deploy.sh --vind --name dev --smoke-test

# vind with the Platform UI + a two-node cluster
scripts/vcluster-deploy.sh --vind --platform-ui --vind-nodes worker-1,worker-2

# vind snapshot / restore (reproducible environments)
scripts/vcluster-deploy.sh --vind --snapshot oci://ghcr.io/you/snap:v1
scripts/vcluster-deploy.sh --vind --restore  oci://ghcr.io/you/snap:v1

# Classic host-k8s backend
sudo scripts/vcluster-deploy.sh --backend k3s --expose --smoke-test

# CI-friendly machine-readable output
scripts/vcluster-deploy.sh --vind --json | jq .

# Preview without touching anything
scripts/vcluster-deploy.sh --vind --dry-run -v

# Tear down
scripts/vcluster-deploy.sh --vind --cleanup -y
sudo scripts/vcluster-deploy.sh --backend k3s --cleanup --cleanup-host -y
```

## Operating modes (read-only / safe)

- `--doctor` — diagnose host readiness for the selected backend, then exit.
- `--self-test` — validate the script's own internals (no system changes), then exit.
- `--dry-run` — print every planned action; combine with `-v` for command echoes.
- `--json` — emit only a machine-readable summary on stdout (dry-run noise goes to stderr).

## vind-specific flags

| Flag | Meaning |
|------|---------|
| `--vind` | shorthand for `--backend vind` |
| `--vind-values FILE` | a `values.yaml` (ports, volumes, CNI/CSI, extra docker args) |
| `--vind-nodes a,b,c` | auto-generate a multi-node `values.yaml` |
| `--platform-ui` | `vcluster platform start` **before** create; UI at https://localhost:10443 |
| `--snapshot REF` | after create, `vcluster snapshot create` to `oci://` / `s3://` / `container://` |
| `--restore REF` | create by restoring from a snapshot ref |

## Sample vind values.yaml (multi-node + ports + volume)

See `scripts/vind-values.example.yaml`. Key shape:

```yaml
experimental:
  docker:
    network: "my-net"
    nodes:
      - name: worker-1
      - name: worker-2
    ports:
      - "8080:80"
    volumes:
      - "/host/path:/container/path"
    args:
      - "--cap-add=SYS_ADMIN"
```

## Extending the utility — KING-MODE conventions

When the user asks to enhance the script, preserve these invariants (they are what
make it "king mode"). Verify after every change with
`bash -n` and `shellcheck -S warning`, plus `--self-test` and a `--dry-run`.

1. **Strict mode**: keep `set -Eeuo pipefail` and the `ERR`/`EXIT` traps with the
   line-numbered stack trace. Never weaken error handling to "make something pass".
2. **Idempotent + resumable**: every create/install path must no-op if the resource
   already exists. Re-running must never corrupt state. A lockfile guards concurrency.
3. **Dry-run honored everywhere**: all side-effecting commands go through `run`;
   never call `docker`/`vcluster`/`kubectl` mutations directly in a new code path.
   In `--json` mode, dry-run echoes must go to **stderr** to keep stdout pure JSON.
4. **Backend isolation**: host-k8s backends (k3s/kind/minikube/existing) create
   vCluster *inside a namespace via Helm*; **vind has no host k8s and no namespace**
   — branch on `[[ "$VC_BACKEND" == "vind" ]]` in create/wait/export/expose/cleanup.
5. **Verify, don't assume**: after create, poll real readiness (pods or `vcluster list`),
   then health-check (node Ready + kube-system Available). Add a `--smoke-test` style
   probe for any new capability rather than trusting exit codes alone.
6. **Surface everything**: the final summary must print kubeconfig path, API endpoint,
   auth token/key, and copy-paste commands. New features add a labeled summary line
   and a JSON field — keep the two in sync.
7. **Version guards**: features with minimum tool versions (vind needs vcluster ≥0.34)
   must check with `ver_ge` and fail with an actionable upgrade command.
8. **TUI discipline**: color via the `C_*` vars (respect `--no-color`/non-tty),
   spinners around long ops, one concern per `step`. Define colors before any `die`.
9. **Safety**: never download/execute from untrusted input; pin tool versions; verify
   checksums where available; `chmod 600` the kubeconfig; confirm destructive ops
   unless `-y`.

## CI / GitHub Actions

For pipelines, prefer the official action over this script:

```yaml
jobs:
  e2e:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: loft-sh/setup-vind@v1
        with:
          version: v0.34.0
          name: my-cluster
      - run: kubectl get nodes
```

If they want this script in CI instead, call it with `--vind --json -y` and parse
the JSON summary; Docker is preinstalled on `ubuntu-latest` runners.

## Troubleshooting (vind)

- **Cluster not in the UI** → the Platform UI was started *after* create. Start it
  first (`--platform-ui`), or delete+recreate the cluster.
- **`vcluster: command not found` / too old** → `vcluster upgrade --version v0.34.0`.
- **Docker daemon not reachable** → start Docker; ensure the user is in the `docker` group.
- **Logs**: control plane → `docker exec vcluster.cp.<name> journalctl -u vcluster --nopager`;
  node → `docker exec vcluster.node.<name>.<node> journalctl -u kubelet --nopager`.

## References

- vind: https://github.com/loft-sh/vind
- setup-vind action: https://github.com/loft-sh/setup-vind
- vCluster: https://github.com/loft-sh/vcluster
