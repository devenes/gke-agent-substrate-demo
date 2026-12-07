#!/usr/bin/env bash
set -euo pipefail

# Lab 6: Zero-Trust Egress Networking & Out-of-Band Credential Injection.
# 1. Verifies zero secrets exist in the sandbox environment (/env-audit).
# 2. Proves default-deny egress when an actor has no EgressPolicy.
# 3. Applies an HTTPS hostname allowlist policy and verifies fetch succeeds.
# 4. Authorizes tenant-alpha in k8s-credential-provider and proves out-of-band
#    Kubernetes Secret injection without putting the secret inside the sandbox.
# 5. Replaces policy with actorJwt injection and decodes and verifies JWT claims.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
ACTOR="lab6-egress-agent"
PORT=18086
PROXY_PID=""
EGRESS_TEST_HOST="${EGRESS_TEST_HOST:-httpbin.org}"
EGRESS_TEST_URL="${EGRESS_TEST_URL:-https://${EGRESS_TEST_HOST}/headers}"
EXPECTED_SECRET="Bearer workshop-demo-injected-secret-token"
POLICY_DIR="$(mktemp -d)"

cleanup() {
  stop_proxy "${PROXY_PID}"
  rm -rf "${POLICY_DIR}"
}
trap cleanup EXIT

ensure_rendered_templates

prepare_policy() {
  local src="$1"
  local base dst
  base="$(basename "${src}")"
  dst="${POLICY_DIR}/${base}"
  sed "s|httpbin.org|${EGRESS_TEST_HOST}|g" "${src}" > "${dst}"
  echo "${dst}"
}

echo "=== Lab 6: Zero-Trust Egress & Out-of-Band Credential Injection ==="
echo "  Target echo endpoint: ${EGRESS_TEST_URL}"
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
wait_for_workerpool "workshop-gvisor" 1
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
recreate_actor "${ATESPACE}" "${ACTOR}" "stateful-agent-memory"

PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${ACTOR}" "${PORT}")"

echo "[Step 1] Auditing sandbox environment variables (must hold zero secrets):"
audit_resp="$(curl -sS "http://127.0.0.1:${PORT}/env-audit")"
echo "${audit_resp}" | jq .
assert_eq "zero_secrets_verified" "$(echo "${audit_resp}" | jq -r '.zero_secrets_verified')" "true"
assert_eq "SSL_CERT_DIR" "$(echo "${audit_resp}" | jq -r '.safe_env_vars.SSL_CERT_DIR')" "/run/ate/egress-trust-bundle"

echo ""
echo "[Step 2] Proving default-deny egress (no EgressPolicy attached yet):"
denied_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
  -d "{\"url\":\"${EGRESS_TEST_URL}\"}" \
  "http://127.0.0.1:${PORT}/egress/fetch")"
echo "${denied_resp}" | jq '{url, status_code, error}'
denied_status="$(echo "${denied_resp}" | jq -r '.status_code // 0')"
if [ "${denied_status}" = "200" ]; then
  echo "[FAIL] Outbound HTTPS unexpectedly succeeded with no EgressPolicy attached." >&2
  exit 1
fi
echo "  [PASS] Default-deny blocked outbound HTTPS as expected."

echo ""
echo "[Step 3] Attaching HTTPS allowlist EgressPolicy for ${EGRESS_TEST_HOST}:"
allow_policy="$(prepare_policy manifests/substrate/policies/egress-allow-https.yaml)"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" -f "${allow_policy}"

# Sandbox DNS relay takes up to 5s to observe a new policy and atenet-egress
# caches policy lookups for --egress-policy-cache-ttl (default 10s).
echo "  Polling up to 30s for DNS relay and egress policy cache refresh..."
allow_resp=""
for attempt in $(seq 1 15); do
  allow_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
    -d "{\"url\":\"${EGRESS_TEST_URL}\"}" \
    "http://127.0.0.1:${PORT}/egress/fetch")"
  if [ "$(echo "${allow_resp}" | jq -r '.status_code // 0')" = "200" ]; then
    echo "  Allowlist fetch succeeded on attempt ${attempt}."
    break
  fi
  sleep 2
done
echo "${allow_resp}" | jq '{url, status_code, error, loaded_ca_files}'
assert_eq "Allowlist fetch status_code" "$(echo "${allow_resp}" | jq -r '.status_code // 0')" "200"
ca_count="$(echo "${allow_resp}" | jq -r '.loaded_ca_files | length')"
if [ "${ca_count}" -lt 1 ]; then
  echo "[FAIL] Expected at least one loaded MITM trust bundle CA file." >&2
  exit 1
fi

echo ""
echo "[Step 4] Authorizing tenant-alpha in k8s-credential-provider and testing Secret injection:"
kubectl apply -f manifests/k8s/policies/credential-provider-namespace-policy.yaml
# k8s-credential-provider loads namespace-policy.yaml once at startup (v1.0.1),
# so restart it to activate the updated policy immediately.
kubectl -n ate-system rollout restart deployment/k8s-credential-provider
kubectl -n ate-system rollout status deployment/k8s-credential-provider --timeout=60s

secret_policy="$(prepare_policy manifests/substrate/policies/egress-secret-injection.yaml)"
kubectl ate delete egress-policy "${ACTOR}" -a "${ATESPACE}"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" -f "${secret_policy}"

echo "  Polling up to 35s for egress policy cache refresh and Secret injection..."
secret_verified="false"
secret_resp=""
for attempt in $(seq 1 12); do
  secret_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
    -d "{\"url\":\"${EGRESS_TEST_URL}\",\"headers\":{\"Authorization\":\"placeholder\"}}" \
    "http://127.0.0.1:${PORT}/egress/fetch")"
  echoed_auth="$(echo "${secret_resp}" | jq -r '(.body | fromjson? | .headers.Authorization) // empty')"
  if [ "$(echo "${secret_resp}" | jq -r '.status_code // 0')" = "200" ] && [ "${echoed_auth}" = "${EXPECTED_SECRET}" ]; then
    secret_verified="true"
    echo "  Secret injection succeeded on attempt ${attempt}."
    break
  fi
  sleep 3
done

echo "${secret_resp}" | jq '{status_code, error, body}'
assert_eq "Kubernetes Secret injected into outbound Authorization header" "${secret_verified}" "true"

echo ""
echo "[Step 5] Switching to per-actor signed JWT injection (actorJwt) and decoding claims:"
jwt_policy="$(prepare_policy manifests/substrate/policies/egress-actor-jwt.yaml)"
kubectl ate delete egress-policy "${ACTOR}" -a "${ATESPACE}"
kubectl ate create egress-policy "${ACTOR}" -a "${ATESPACE}" -f "${jwt_policy}"

echo "  Polling up to 30s for egress policy cache refresh to actorJwt..."
jwt_resp=""
jwt_token=""
for attempt in $(seq 1 15); do
  jwt_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
    -d "{\"url\":\"${EGRESS_TEST_URL}\",\"headers\":{\"Authorization\":\"placeholder\"}}" \
    "http://127.0.0.1:${PORT}/egress/fetch")"
  auth_header="$(echo "${jwt_resp}" | jq -r '(.body | fromjson? | .headers.Authorization) // empty')"
  candidate="${auth_header#Bearer }"
  if [ "$(echo "${jwt_resp}" | jq -r '.status_code // 0')" = "200" ] \
    && [ -n "${candidate}" ] \
    && [ "${candidate}" != "${auth_header}" ] \
    && [ "${auth_header}" != "${EXPECTED_SECRET}" ] \
    && [[ "${candidate}" == *.*.* ]]; then
    jwt_token="${candidate}"
    echo "  actorJwt injection succeeded on attempt ${attempt}."
    break
  fi
  sleep 2
done

if [ -z "${jwt_token}" ]; then
  echo "${jwt_resp}" | jq '{status_code, error, body}' >&2
  echo "[FAIL] Timed out waiting for minted Bearer JWT in echoed Authorization header." >&2
  exit 1
fi

jwt_claims="$(python3 -c '
import base64, json, sys
parts = sys.argv[1].split(".")
if len(parts) != 3:
    sys.exit("invalid JWT segment count")
payload = parts[1] + "=" * (-len(parts[1]) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(payload)), indent=2))
' "${jwt_token}")"
echo "  Decoded actorJwt payload claims:"
echo "${jwt_claims}"

assert_eq "actorJwt sub claim" "$(echo "${jwt_claims}" | jq -r '.sub')" "actor/${ATESPACE}/${ACTOR}"
aud_match="$(echo "${jwt_claims}" | jq -r --arg aud "https://${EGRESS_TEST_HOST}" '(.aud // []) | index($aud) != null')"
assert_eq "actorJwt aud contains https://${EGRESS_TEST_HOST}" "${aud_match}" "true"

stop_proxy "${PROXY_PID}"
PROXY_PID=""
kubectl ate suspend actor "${ACTOR}" -a "${ATESPACE}" >/dev/null
echo "[PASS] Lab 6 verified: zero secrets, default-deny, Secret injection, and actorJwt claims."
