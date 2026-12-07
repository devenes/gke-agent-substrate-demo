#!/usr/bin/env bash
set -euo pipefail

# Lab 7: OpenFGA AccessPolicy, Snapshot Tags, and Immutable Template Upgrades.
# 1. Applies per-atespace OpenFGA AccessPolicies and tests viewer vs editor vs
#    cross-tenant calls using Kubernetes ServiceAccount tokens.
# 2. Creates a durable Tag from a suspended actor and forks a new actor from it.
# 3. Upgrades a suspended actor from stateful-agent-memory (v1) to
#    stateful-agent-v2 while preserving durableDir data.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

PROXY_PID=""
TOKEN_DIR="$(mktemp -d)"

cleanup() {
  stop_proxy "${PROXY_PID}"
  rm -rf "${TOKEN_DIR}"
}
trap cleanup EXIT

ensure_rendered_templates

echo "=== Lab 7: OpenFGA Authorization, Snapshot Tags & Template Upgrade ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
wait_for_workerpool "workshop-gvisor" 1
ensure_atespace "tenant-alpha"
ensure_atespace "tenant-beta"
ensure_template "tenant-alpha" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
ensure_template "tenant-alpha" "stateful-agent-v2" "manifests/substrate/rendered/stateful-agent-v2.yaml"

echo "[Step 1] Creating OpenFGA AccessPolicies for tenant-alpha and tenant-beta:"
kubectl ate delete access-policy -a tenant-alpha >/dev/null 2>&1 || true
kubectl ate delete access-policy -a tenant-beta >/dev/null 2>&1 || true
kubectl ate create access-policy -a tenant-alpha -f manifests/substrate/policies/access-policy-tenant-alpha.yaml
kubectl ate create access-policy -a tenant-beta -f manifests/substrate/policies/access-policy-tenant-beta.yaml

echo "[Step 2] Minting short-lived ServiceAccount tokens (audience: api.ate-system.svc):"
kubectl -n ate-workshop-identities create token tenant-alpha-viewer --audience=api.ate-system.svc > "${TOKEN_DIR}/alpha-viewer.token"
kubectl -n ate-workshop-identities create token tenant-alpha-editor --audience=api.ate-system.svc > "${TOKEN_DIR}/alpha-editor.token"

echo "  -> Checking tenant-alpha-viewer can list actors in tenant-alpha (expected: ALLOWED):"
kubectl ate --token-file "${TOKEN_DIR}/alpha-viewer.token" get actors -a tenant-alpha

echo "  -> Checking tenant-alpha-viewer cannot create actors in tenant-alpha (expected: PermissionDenied):"
if kubectl ate --token-file "${TOKEN_DIR}/alpha-viewer.token" create actor denied-actor -a tenant-alpha --template stateful-agent-memory 2>&1; then
  echo "[FAIL] Viewer was unexpectedly allowed to create an actor." >&2
  exit 1
else
  echo "  [PASS] Viewer write was rejected as expected."
fi

echo "  -> Checking tenant-alpha-editor cannot read tenant-beta (expected: PermissionDenied):"
if kubectl ate --token-file "${TOKEN_DIR}/alpha-editor.token" get actors -a tenant-beta 2>&1; then
  echo "[FAIL] tenant-alpha-editor unexpectedly accessed tenant-beta." >&2
  exit 1
else
  echo "  [PASS] Cross-tenant read was rejected as expected."
fi

echo ""
echo "[Step 3] Creating a stateful actor, writing state, suspending, and creating a snapshot Tag:"
recreate_actor "tenant-alpha" "lab7-origin" "stateful-agent-memory"
PROXY_PID="$(start_actor_proxy "tenant-alpha" "lab7-origin" 18087)"
curl -sS -X POST -d '{"note":"checkpoint-before-tag"}' "http://127.0.0.1:18087/step" | jq .
stop_proxy "${PROXY_PID}"
PROXY_PID=""

kubectl ate suspend actor lab7-origin -a tenant-alpha --mode=sync
kubectl ate delete tag lab7-golden-v1 -a tenant-alpha >/dev/null 2>&1 || true
kubectl ate create tag lab7-golden-v1 -a tenant-alpha --actor lab7-origin --scope published
kubectl ate get tags -a tenant-alpha

echo ""
echo "[Step 4] Forking a new actor (lab7-fork) directly from tag lab7-golden-v1:"
kubectl ate delete actor lab7-fork -a tenant-alpha >/dev/null 2>&1 || true
kubectl ate create actor lab7-fork -a tenant-alpha --template stateful-agent-memory --tag lab7-golden-v1
PROXY_PID="$(start_actor_proxy "tenant-alpha" "lab7-fork" 18088)"
fork_state="$(curl -sS "http://127.0.0.1:18088/state")"
echo "${fork_state}" | jq '{actor, memory_count, rootfs_count, volume_count, volume_notes}'
stop_proxy "${PROXY_PID}"
PROXY_PID=""

assert_eq "Forked actor live metadata name" "$(echo "${fork_state}" | jq -r '.actor.name')" "lab7-fork"
assert_eq "Forked actor memory_count" "$(echo "${fork_state}" | jq -r '.memory_count')" "1"
assert_eq "Forked actor rootfs_count" "$(echo "${fork_state}" | jq -r '.rootfs_count')" "1"
assert_eq "Forked actor volume_count" "$(echo "${fork_state}" | jq -r '.volume_count')" "1"

echo ""
echo "[Step 5] Upgrading suspended lab7-origin to immutable template stateful-agent-v2:"
kubectl ate update actor lab7-origin -a tenant-alpha --template stateful-agent-v2
PROXY_PID="$(start_actor_proxy "tenant-alpha" "lab7-origin" 18089)"
v2_audit="$(curl -sS "http://127.0.0.1:18089/env-audit")"
v2_state="$(curl -sS "http://127.0.0.1:18089/state")"
echo "${v2_audit}" | jq '{actor, safe_env_vars}'
echo "${v2_state}" | jq '{memory_count, rootfs_count, volume_count, volume_notes}'

assert_eq "Upgraded actor AGENT_ROLE" "$(echo "${v2_audit}" | jq -r '.safe_env_vars.AGENT_ROLE')" "workshop-v2-upgraded"
assert_eq "Upgraded actor preserved volume_count" "$(echo "${v2_state}" | jq -r '.volume_count')" "1"
note_kept="$(echo "${v2_state}" | jq -r '(.volume_notes // []) | index("checkpoint-before-tag") != null')"
assert_eq "Upgraded actor preserved durableDir note" "${note_kept}" "true"

stop_proxy "${PROXY_PID}"
PROXY_PID=""
kubectl ate suspend actor lab7-origin -a tenant-alpha >/dev/null
kubectl ate suspend actor lab7-fork -a tenant-alpha >/dev/null
echo "[PASS] Lab 7 verified: OpenFGA AccessPolicy, Snapshot Tag fork, and v2 upgrade succeeded."
