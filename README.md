# k3s-hardening

> **Public copy.** A sanitized copy of a private working repository from my home lab. Addresses use
> the reserved 198.18.0.0/15 range and names use `lab.example.com`. Secrets were never in the
> repository. Write-up: [rfmcybersecure.com/k3s-hardening](https://rfmcybersecure.com/k3s-hardening.html).

Phase 5 of the homelab: securing a small Kubernetes cluster and measuring it
before and after. A k3d cluster on a laptop gets admission control (Kyverno),
runtime detection (Falco, with events in the lab's Loki) and secrets from Vault,
and is scanned with kube-bench (CIS) and Trivy at the start and at the end.

## The cluster

```sh
k3d cluster create lab --servers 1 --agents 2 \
  --k3s-arg "--secrets-encryption@server:0" \
  --k3s-arg "--kube-apiserver-arg=service-account-extend-token-expiration=false@server:0" --wait
```

The second flag fixes kube-bench 1.2.30. This cluster was created without it
and got it later through [`k3s/90-cis-1.2.30.yaml`](k3s/90-cis-1.2.30.yaml), a
k3s config drop-in that [`scripts/apply-k3s-config.sh`](scripts/apply-k3s-config.sh)
copies onto the server node before restarting it.

| Part | Version |
|---|---|
| k3d / k3s | v5.9.0 / v1.35.5+k3s1 (1 server, 2 agents) |
| Kyverno (chart, and kyverno-policies chart) | 1.20.0 (3.10.0) |
| Falco (chart) | 0.45.2 (9.2.2), falcosidekick 2.35.1 |
| Vault (chart) | 2.2.2 (0.35.0), dev mode |
| kube-bench | v0.17.0, benchmark `k3s-cis-1.11` |
| Trivy | 0.77.0 |

Secrets are encrypted at rest from the first boot (`k3s secrets-encrypt status`:
Enabled).

## Results

| | Before | After |
|---|---|---|
| kube-bench, server | 54 pass, **4 fail**, 60 warn, 14 info | 55 pass, **3 fail** (1.2.30 fixed) |
| kube-bench, agents | 17 pass, 0 fail, 3 warn, 5 info | unchanged |
| Pod admission | anything is admitted | 20 policies enforced (18 Pod Security restricted + 2 own) |
| Privileged pod (`kubectl run --privileged`) | runs | **rejected** |
| Root container with default settings (passes baseline) | runs | **rejected** |
| Image without a tag, or `:latest` | runs | **rejected** |
| Pod without requests and a memory limit | runs | **rejected** (outside `kube-system`) |
| Shell in a container, reading `/etc/shadow` | unseen | Falco events in Loki within seconds |
| Secrets for apps | Kubernetes Secrets | Vault, injected into an in-memory volume |
| Trivy, k3s's own components (Infra) | 10 C / 793 H / 579 M vulns | unchanged |
| Trivy, workloads | 0 | 169 H / 140 M vulns; 14 H / 26 M misconfigurations |
| Trivy, RBAC | 23 C / 17 H / 48 M | 28 C / 19 H / 56 M |

Full output in [`results/`](results/).

### Reading the numbers

- **kube-bench barely moved, as expected.** This phase controls what runs in
  the cluster; kube-bench checks how k3s itself is configured. The four
  "before" failures are node and API-server settings:
  - **1.1.9, 1.1.10**: the CNI config file's mode and owner (k3s writes
    flannel's config itself).
  - **1.2.26** `--etcd-cafile`: not applicable, this k3s stores its state in
    SQLite (kine), not etcd.
  - **1.2.30** `--service-account-extend-token-expiration`: **fixed.** k3s
    leaves it on, so the API server stretches pods' 1-hour tokens to a year
    for older clients. Now off: a mounted token lasts 1 hour (checked in
    falcosidekick's pod) and the kubelet refreshes it.
- **Trivy's counts went up because the security tools are workloads too.**
  Kyverno, Falco, falcosidekick, Vault and the demo app bring their own image
  vulnerabilities and, by design, broad permissions: an admission controller
  and the Vault injector need cluster-wide rights, which is where the 5 new
  Critical RBAC findings come from. The k3s components (Traefik, CoreDNS,
  metrics-server, local-path-provisioner) are unchanged; those images come with
  k3s and get fixed by upgrading it.
- **The restricted profile cleared the demo app.** Under the baseline alone,
  Trivy flagged it for running as root, a writable root filesystem, privilege
  escalation, no seccomp profile and an auto-mounted API token. With restricted
  enforced and the app fixed, one Medium finding is left: images from Docker
  Hub aren't on Trivy's list of trusted registries. Moving from baseline to
  restricted cut the workloads' misconfigurations from 18 High / 36 Medium to
  14 High / 26 Medium; the rest sit in Falco and the charts' own defaults.

## How it's built

### Admission control: Kyverno

- [`helm/kyverno-values.yaml`](helm/kyverno-values.yaml): turns on policy
  exceptions, honoured **only in the `kyverno` namespace**, so a workload can't
  exempt itself.
- [`helm/kyverno-policies-values.yaml`](helm/kyverno-policies-values.yaml): the
  Pod Security **restricted** profile on Enforce: the 12 baseline policies plus
  6 stricter ones (non-root, no privilege escalation, all capabilities dropped,
  `RuntimeDefault` seccomp, safe volume types only).
- [`policies/disallow-latest-tag.yaml`](policies/disallow-latest-tag.yaml):
  every image needs a tag other than `latest`, or a digest. Cluster-wide; all of
  k3s's own images already comply.
- [`policies/require-requests-limits.yaml`](policies/require-requests-limits.yaml):
  CPU and memory requests and a memory limit (no CPU limit, which throttles
  even on an idle node). Leaves out `kube-system`: k3s reapplies its bundled
  manifests, so changes there wouldn't last.

Each policy ran in Audit first, against the running cluster, before Enforce.
To meet restricted, falcosidekick, Vault, the Vault injector and the demo app
now run as non-root with all capabilities dropped and `RuntimeDefault` seccomp
(set in their Helm values and manifest).

### Exceptions

Every exception names the exact policies it lifts. The workload ones match on
namespace **and** label; a pod elsewhere that copies the label is still
rejected (tested). The five restricted ones lifted for kube-bench and Falco:
capabilities-strict, privilege escalation, run as non-root, strict seccomp,
volume types.

| Exception | For | Policies lifted | Why |
|---|---|---|---|
| [`svclb-exception`](policies/svclb-exception.yaml) | k3s ServiceLB, `kube-system` | capabilities, host ports, sysctls | exposes LoadBalancer services on the node's ports with `NET_ADMIN` and IP forwarding |
| [`kube-bench-exception`](policies/kube-bench-exception.yaml) | kube-bench Jobs, `kube-bench` | host namespaces, host paths, and 5 restricted ones | audits the node's processes and files, as root |
| [`falco-exception`](policies/falco-exception.yaml) | Falco DaemonSet, `falco` | capabilities, host paths, AppArmor, and 5 restricted ones | eBPF needs 4 capabilities and read-only host mounts, as root; Falco's docs require AppArmor unconfined |
| [`kube-system-exception`](policies/kube-system-exception.yaml) | everything in `kube-system` | the 6 restricted-only policies | k3s's bundled components meet baseline but not restricted, and k3s reapplies them; the baseline still applies |

Trivy's node-collector would need the same kind of exception; it's turned off
instead ([`scripts/trivy.sh`](scripts/trivy.sh)), since kube-bench covers those
CIS node checks.

### Runtime detection: Falco

[`helm/falco-values.yaml`](helm/falco-values.yaml): modern eBPF in
**least-privilege mode** (capabilities `BPF`, `PERFMON`, `SYS_RESOURCE`,
`SYS_PTRACE` instead of a privileged container), container lookups only through
k3s's containerd socket, and falcosidekick sending to Loki on the monitoring
host through Caddy (`https://loki.lab.example.com`) with a 24-hour client
certificate from the lab CA, `falco.lab.example.com`, as its only
credential (Secret `falco-loki-tls`; Caddy accepts a push only from a listed
name). [`scripts/falco-cert.sh`](scripts/falco-cert.sh) issues a fresh one when
it is missing or has less than 8 hours left and restarts falcosidekick; a user
timer on the laptop ([`scripts/systemd/`](scripts/systemd/)) runs it every two
hours and does nothing while the cluster is stopped. Until Dec 22 falcosidekick
pushed with a password instead. It
also sends every event to the Wazuh manager as JSON over syslog (TCP 514, open
to the admin laptop only), where homelab-iac's Falco decoder and rules 100300–100307 raise an alert for the copy that names the pod
and feed the "Lab: Kubernetes runtime (Falco)" dashboard.

In Grafana: `{source_app="falco", k8s_pod_name!=""}`. Labels include `rule`,
`priority`, `k8s_ns_name`, `k8s_pod_name`, `hostname` and `cluster="k3d-lab"`.

**k3d quirk:** the three nodes are containers sharing the laptop's kernel, so
each Falco sees every system call and every event arrives three times. Only the
copy from the pod's own node can name the pod; `k8s_pod_name!=""` keeps that
one. A real multi-node cluster doesn't have this.

### Secrets: Vault

- [`helm/vault-values.yaml`](helm/vault-values.yaml): dev mode (in memory,
  unsealed) plus the agent injector. The install passes a random root token
  (`openssl rand`), never the chart's default `root`, and it isn't stored here.
- [`scripts/vault-setup.sh`](scripts/vault-setup.sh): Kubernetes sign-in, the
  [`demo-read`](vault/demo-read.hcl) policy (read `secret/lab/demo`, nothing
  else) and the `demo-app` role (service account `demo-app` in `demo` only,
  15-minute tokens). Generates the demo password inside Vault's pod. **Rerun
  after `vault-0` restarts**: dev mode keeps nothing.
- [`vault/demo-app.yaml`](vault/demo-app.yaml): the injector's init container
  writes the secret to `/vault/secrets/demo` on a tmpfs; no Kubernetes Secret
  is ever created. The app runs as `nobody` with no Kubernetes API token
  mounted, and the file is readable only by it (`0400`). It signs in with a **Vault-only token** (projected, audience
  `vault`, 10 minutes): the role refuses the pod's normal API token, so a token
  stolen for one can't be used on the other.

Tested: a different service account is refused (403), and the demo app's
Vault token can't read other paths.

### Scans

- [`scripts/kube-bench.sh before|after`](scripts/kube-bench.sh) runs kube-bench
  as Jobs on the server and an agent, in a `kube-bench` namespace it deletes
  afterwards. k3d nodes have no systemd journal, where kube-bench looks for
  k3s's flags, so the script copies the flags from the node's log into a file
  and [`kube-bench/cfg/`](kube-bench/cfg/) reads that instead (see its README).
  Out of the box it reported 23 false failures.
- [`scripts/trivy.sh before|after`](scripts/trivy.sh): `trivy k8s` summary
  without the node-collector.

## Rebuilding

```sh
k3d cluster create lab --servers 1 --agents 2 --k3s-arg "--secrets-encryption@server:0" \
  --k3s-arg "--kube-apiserver-arg=service-account-extend-token-expiration=false@server:0" --wait
scripts/kube-bench.sh before && scripts/trivy.sh before

helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo add falcosecurity https://falcosecurity.github.io/charts
helm repo add hashicorp https://helm.releases.hashicorp.com
helm install kyverno kyverno/kyverno -n kyverno --create-namespace --version 3.10.0 -f helm/kyverno-values.yaml --wait
kubectl apply -f policies/                          # exceptions and own policies
helm install kyverno-policies kyverno/kyverno-policies -n kyverno --version 3.10.0 -f helm/kyverno-policies-values.yaml
# falcosidekick's Loki client certificate (lab CA, 24 hours; key made here)
kubectl create namespace falco
scripts/falco-cert.sh
helm install falco falcosecurity/falco -n falco --create-namespace --version 9.2.2 -f helm/falco-values.yaml --wait
helm install vault hashicorp/vault -n vault --create-namespace --version 0.35.0 \
  -f helm/vault-values.yaml --set server.dev.devRootToken="$(openssl rand -hex 24)" --wait
scripts/vault-setup.sh && kubectl apply -f vault/demo-app.yaml
# Upgrading Vault later: add --force-conflicts (the injector rewrites its own
# webhook certificate, which Helm's server-side apply otherwise refuses), then
# delete vault-0 (its StatefulSet only updates on delete) and rerun vault-setup.sh.
# After `k3d cluster start lab`: scripts/falco-cert.sh (a stopped cluster's
# certificate has usually expired; the timer would catch it within two hours).
# The renewal timer, once per laptop:
#   cp scripts/systemd/falco-cert.* ~/.config/systemd/user/
#   systemctl --user daemon-reload && systemctl --user enable --now falco-cert.timer

scripts/kube-bench.sh after && scripts/trivy.sh after
```

`scripts/kube-bench.sh` needs Docker access (it copies files into the k3d nodes).

## Next

Falco's Warning-and-above events alert through Grafana to ntfy (homelab-iac
pull request #24). The remaining kube-bench failures are 1.1.9 and 1.1.10
(the flannel config file's mode and owner, which k3s writes itself) and 1.2.26
(etcd, not used here).
