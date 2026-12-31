#!/usr/bin/env bash
# Trivy summary of the k3d "lab" cluster: image vulnerabilities, misconfigurations,
# secrets and RBAC. Usage: scripts/trivy.sh before|after
# --disable-node-collector: Trivy's node checks run as a privileged Job, which the
# Kyverno policies reject, and kube-bench already covers the same CIS node checks.
set -euo pipefail
label=${1:?usage: $0 before|after}
cd "$(dirname "$0")/.."
trivy k8s --report summary --disable-node-collector --timeout 15m \
  > "results/trivy-${label}.txt" 2> >(grep -v ' p/s' >&2)
echo "results/trivy-${label}.txt: $(grep -c '│' "results/trivy-${label}.txt") table rows"
