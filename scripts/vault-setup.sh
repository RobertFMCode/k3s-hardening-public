#!/usr/bin/env bash
# Configure the dev-mode Vault for the demo app. Dev mode keeps nothing, so rerun
# this after the vault-0 pod restarts. The demo secret is generated inside Vault's
# pod and never printed.
set -euo pipefail
cd "$(dirname "$0")/.."
v() { kubectl exec -n vault vault-0 -- "$@"; }
v vault auth enable kubernetes 2>/dev/null || true
# Vault runs in the cluster, so it checks tokens against the API server it runs on.
v sh -c 'vault write auth/kubernetes/config kubernetes_host="https://$KUBERNETES_PORT_443_TCP_ADDR:443"'
kubectl exec -i -n vault vault-0 -- vault policy write demo-read - < vault/demo-read.hcl
v vault write auth/kubernetes/role/demo-app \
  bound_service_account_names=demo-app bound_service_account_namespaces=demo \
  policies=demo-read audience=vault ttl=15m
v sh -c 'vault kv put -mount=secret lab/demo username=demo password="$(head -c 24 /dev/urandom | base64)" >/dev/null'
echo "Vault configured: role demo-app, policy demo-read, secret secret/lab/demo"
