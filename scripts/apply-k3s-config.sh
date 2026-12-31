#!/usr/bin/env bash
# Copy k3s/*.yaml into the server node's config.yaml.d and restart the node so
# k3s picks them up. Vault's dev data is lost if vault-0 runs there: the script
# reruns vault-setup.sh. Needs docker and kubectl access.
set -euo pipefail
cd "$(dirname "$0")/.."
node=k3d-lab-server-0
docker exec "$node" mkdir -p /etc/rancher/k3s/config.yaml.d
for f in k3s/*.yaml; do docker cp "$f" "$node:/etc/rancher/k3s/config.yaml.d/$(basename "$f")"; done
docker restart "$node" >/dev/null
until kubectl get --raw /readyz >/dev/null 2>&1; do sleep 3; done
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl wait --for=condition=Ready pod/vault-0 -n vault --timeout=300s
scripts/vault-setup.sh
kubectl delete pod demo-app -n demo --ignore-not-found --wait=true
kubectl apply -f vault/demo-app.yaml
kubectl wait --for=condition=Ready pod/demo-app -n demo --timeout=180s
