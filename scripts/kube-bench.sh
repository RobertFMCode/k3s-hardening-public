#!/usr/bin/env bash
# Run kube-bench (k3s-cis-1.11) on the k3d "lab" cluster and save the results.
# Usage: scripts/kube-bench.sh before|after   (needs docker and kubectl access)
set -euo pipefail
label=${1:?usage: $0 before|after}
cd "$(dirname "$0")/.."

# k3d nodes have no journal, so copy k3s's startup flags out of each node's
# container log into the file the adapted benchmark reads.
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
for node in k3d-lab-server-0 k3d-lab-agent-0; do
  docker logs "$node" 2>&1 \
    | grep -E 'Running (kube-apiserver|kube-controller-manager|kube-scheduler|kubelet|kube-proxy|cloud-controller-manager)' \
    > "$tmp" || true
  docker cp "$tmp" "$node:/var/lib/rancher/k3s/k3s-startup.log"
done

# A previous run's namespace may still be terminating.
kubectl wait --for=delete namespace/kube-bench --timeout=120s 2>/dev/null || true
kubectl create namespace kube-bench --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f policies/kube-bench-exception.yaml
kubectl create configmap kube-bench-k3s-cfg -n kube-bench --from-file=kube-bench/cfg \
  --dry-run=client -o yaml | kubectl apply -f -
k="kubectl -n kube-bench"
$k delete job kube-bench-server kube-bench-agent --ignore-not-found
kubectl apply -f kube-bench/job-server.yaml -f kube-bench/job-agent.yaml
$k wait --for=condition=complete job/kube-bench-server job/kube-bench-agent --timeout=300s
$k logs job/kube-bench-server > "results/kube-bench-${label}.txt"
$k logs job/kube-bench-agent > "results/kube-bench-agent-${label}.txt"
for f in "results/kube-bench-${label}.txt" "results/kube-bench-agent-${label}.txt"; do
  echo "$f:"; grep -A4 '^== Summary total ==' "$f" | tail -4
done

# Leave nothing behind, so the Trivy scans see only the cluster itself.
kubectl delete namespace kube-bench --wait=true --timeout=180s
