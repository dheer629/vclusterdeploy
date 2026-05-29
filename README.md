# vclusterdeploy 👑

Production-grade, single-file Bash utility that takes a Linux machine from zero to a
**verified, running virtual Kubernetes cluster** with [vCluster](https://github.com/loft-sh/vcluster) —
including **[vind](https://github.com/loft-sh/vind)** (vCluster in Docker, the KinD alternative) —
then prints every connection detail.

## Features

- **Five backends**: `k3s` (default) · `kind` · `minikube` · `existing` · **`vind`** (Docker driver)
- **vind support**: sleep/resume, snapshots (OCI/S3/local), automatic LoadBalancers, Platform UI, multi-node
- Auto distro/arch/privilege detection (Debian, RHEL, Arch, Alpine, SUSE)
- Version-pinned, retried, checksum-verified downloads
- Idempotent + resumable, lockfile-guarded, strict error trap with stack traces
- Post-deploy verification + optional `--smoke-test`
- Color/emoji TUI with spinners, plus `--json` machine-readable output
- `--doctor` (host diagnostics) and `--self-test` (validate the script itself)
- Structured teardown (`--cleanup`, `--cleanup-host`)

## Quick start

```bash
chmod +x vcluster-deploy.sh

# Diagnose the host first (changes nothing)
./vcluster-deploy.sh --doctor

# vind: vCluster in Docker, verified  (needs Docker + vcluster >= 0.34)
./vcluster-deploy.sh --vind --name dev --smoke-test

# vind with Platform UI + a two-node cluster
./vcluster-deploy.sh --vind --platform-ui --vind-nodes worker-1,worker-2

# vind snapshot / restore
./vcluster-deploy.sh --vind --snapshot oci://ghcr.io/you/snap:v1
./vcluster-deploy.sh --vind --restore  oci://ghcr.io/you/snap:v1

# Classic host-k8s backend
sudo ./vcluster-deploy.sh --backend k3s --expose --smoke-test

# CI-friendly
./vcluster-deploy.sh --vind --json -y | jq .

# Preview without touching anything
./vcluster-deploy.sh --vind --dry-run -v

# Tear down
./vcluster-deploy.sh --vind --cleanup -y
```

Run `./vcluster-deploy.sh --help` for the full flag reference.

## The `king-mode/` skill

`king-mode/` is a drop-in skill bundle (SKILL.md + the script + an example
`vind-values.yaml`) describing when and how to use the utility and the conventions
for extending it. Drop the `king-mode/` folder into your skills directory.

## Requirements

- Linux, Bash ≥ 4
- Internet access to pull `kubectl`, `helm`, `vcluster` (and k3s/kind/minikube as needed)
- For `--vind`: Docker running + vCluster CLI ≥ 0.34.0

## License

MIT
