#!/usr/bin/env bash
# Keeps falcosidekick's client certificate for Loki valid: a 24-hour certificate
# for falco.lab.example.com from the lab CA (step-ca on its own VM), which
# Caddy checks on every push. It is the only credential falcosidekick has.
#
# Issues a fresh certificate when the Secret falco-loki-tls is missing or has less
# than 8 hours left (or with --force), then restarts falcosidekick, which reads it
# at start. Does nothing while the cluster is stopped, so the timer
# (scripts/systemd/) can run it every two hours. The key is made here and never
# leaves the laptop and the cluster; the one-time token comes from the CA's admin
# provisioner over SSH, as homelab-iac's alloy role gets one.
set -euo pipefail
umask 077

NAME=falco.lab.example.com
NS=falco
SECRET=falco-loki-tls
CA_URL=https://ca.lab.example.com:9000
CA_HOST=(ssh -i "$HOME/.ssh/homelab_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes
         -o ConnectTimeout=10 sysadmin@198.18.30.25)
CA_EXEC="sudo -n -u step env STEPPATH=/etc/step-ca"   # /etc/step-ca is 0700, the step user's
CONTEXT=k3d-lab

kc() { kubectl --context "$CONTEXT" --request-timeout=10s "$@"; }

if ! kc get namespace "$NS" >/dev/null 2>&1; then
  echo "cluster not running; nothing to do"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ "${1:-}" != --force ] &&
   kc -n "$NS" get secret "$SECRET" -o jsonpath='{.data.client\.crt}' 2>/dev/null |
     base64 -d > "$tmp/current.crt" 2>/dev/null && [ -s "$tmp/current.crt" ] &&
   ! step certificate needs-renewal "$tmp/current.crt" --expires-in 8h >/dev/null 2>&1; then
  echo "certificate valid for more than 8 hours; nothing to do"
  exit 0
fi

"${CA_HOST[@]}" "$CA_EXEC cat /etc/step-ca/certs/root_ca.crt" \
  > "$tmp/root_ca.crt"
token=$("${CA_HOST[@]}" "$CA_EXEC step ca token $NAME \
  --provisioner admin --password-file /etc/step-ca/secrets/password \
  --ca-url https://localhost:9000 --root /etc/step-ca/certs/root_ca.crt --not-after 5m" 2>/dev/null)
step ca certificate "$NAME" "$tmp/client.crt" "$tmp/client.key" --token "$token" \
  --ca-url "$CA_URL" --root "$tmp/root_ca.crt" --force >/dev/null 2>&1
unset token

kc -n "$NS" create secret generic "$SECRET" \
  --from-file=client.crt="$tmp/client.crt" --from-file=client.key="$tmp/client.key" \
  --dry-run=client -o yaml | kc apply -f - >/dev/null
echo "issued, $(openssl x509 -in "$tmp/client.crt" -noout -enddate)"

if kc -n "$NS" get deployment falco-falcosidekick >/dev/null 2>&1; then
  kc -n "$NS" rollout restart deployment falco-falcosidekick >/dev/null
  kc -n "$NS" rollout status deployment falco-falcosidekick --timeout=120s >/dev/null 2>&1
  echo "falcosidekick restarted"
fi
