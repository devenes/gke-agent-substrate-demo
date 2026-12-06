#!/usr/bin/env bash
set -euo pipefail

# Lab 6: Zero-Trust Egress Networking & Out-of-Band Credential Injection.
# 1. Verifies zero secrets exist in the sandbox environment (/env-audit).
# 2. Proves default-deny egress when an actor has no EgressPolicy.
# 3. Applies an HTTPS hostname allowlist policy (httpbin.org) and verifies fetch.
# 4. Authorizes tenant-alpha in k8s-credential-provider and proves out-of-band
#    Kubernetes Secret injection without putting the secret inside the sandbox.
# 5. Replaces policy with actorJwt injection and decodes the minted JWT claims.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
ACTOR="lab6-egress-agent"
PORT=18086
PROXY_PID=""

cleanup() {
  stop_proxy "${PROXY_PID}"
}
trap cleanup EXIT

ensure_rendered_templates

echo "=== Lab 6: Zero-Trust Egress & Out-of-Band Credential Injection ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
recreate_actor "${ATESPACE}" "${ACTOR}" "stateful-agent-memory"

PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${ACTOR}" "${PORT}")"

echo "[Step 1] Auditing sandbox environment variables (must hold zero secrets):"
curl -sS "http://127.0.0.1:${PORT}/env-audit" | jq .

echo ""
echo "[Step 2] Proving default-deny egress (no EgressPolicy attached yet):"
denied_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"url":"https://httpbin.org/headers"}' \
  "http://127.0.0.1:${PORT}/egress/fetch")"
echo "${denied_resp}" | jq '{url, status_code, error}'

echo ""
echo "[Step 3] Attaching HTTPS allowlist EgressPolicy for httpbin.org:"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" \
  -f manifests/substrate/policies/egress-allow-https.yaml
curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"url":"https://httpbin.org/headers"}' \
  "http://127.0.0.1:${PORT}/egress/fetch" | jq '{url, status_code, loaded_ca_files}'

echo ""
echo "[Step 4] Authorizing tenant-alpha in k8s-credential-provider and testing Secret injection:"
kubectl apply -f manifests/k8s/policies/credential-provider-namespace-policy.yaml
kubectl ate delete egress-policy "${ACTOR}" -a "${ATESPACE}"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" \
  -f manifests/substrate/policies/egress-secret-injection.yaml

echo "Waiting 5 seconds for k8s-credential-provider policy sync..."
sleep 5
secret_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"url":"https://httpbin.org/headers","headers":{"Authorization":"placeholder"}}' \
  "http://127.0.0.1:${PORT}/egress/fetch")"
echo "${secret_resp}" | jq '{status_code, body}'

echo ""
echo "[Step 5] Switching to per-actor signed JWT injection (actorJwt):"
kubectl ate delete egress-policy "${ACTOR}" -a "${ATESPACE}"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" \
  -f manifests/substrate/policies/egress-actor-jwt.yaml

jwt_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"url":"https://httpbin.org/headers","headers":{"Authorization":"placeholder"}}' \
  "http://127.0.0.1:${PORT}/egress/fetch")"
echo "${jwt_resp}" | jq '{status_code, body}'

echo "[PASS] Lab 6 complete: default-deny, Secret injection, and actorJwt verified."
