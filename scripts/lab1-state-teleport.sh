#!/usr/bin/env bash
set -euo pipefail

# Lab 1: Full-State Persistence and Sub-Second Actor Teleport.
# Proves RAM, rootfs, and durableDir state survive suspend and resume cycles
# while systemInfo.actorMetadata injects the live actor identity.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
ACTOR="lab1-agent"
PORT=18081
PROXY_PID=""

cleanup() {
  stop_proxy "${PROXY_PID}"
}
trap cleanup EXIT

ensure_rendered_templates

echo "=== Lab 1: Full-State Persistence & Actor Teleport ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
wait_for_workerpool "workshop-gvisor" 1
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
recreate_actor "${ATESPACE}" "${ACTOR}" "stateful-agent-memory"

echo ""
echo "[Step 1] Inspecting newly created actor (starts SUSPENDED on golden snapshot):"
kubectl ate get actor "${ACTOR}" -a "${ATESPACE}"

echo ""
echo "[Step 2] Starting local proxy and sending 2 stateful requests (wakes actor on demand):"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${ACTOR}" "${PORT}")"
curl -sS -X POST -H "Content-Type: application/json" -d '{"note":"before-suspend-1"}' "http://127.0.0.1:${PORT}/step" | jq .
curl -sS -X POST -H "Content-Type: application/json" -d '{"note":"before-suspend-2"}' "http://127.0.0.1:${PORT}/step" | jq .

echo ""
echo "[Step 3] Checking assigned worker pod while RUNNING:"
kubectl ate get actor "${ACTOR}" -a "${ATESPACE}"

echo ""
echo "[Step 4] Suspending actor synchronously (checkpoints RAM + rootfs + durableDir to GCS):"
stop_proxy "${PROXY_PID}"
PROXY_PID=""
kubectl ate suspend actor "${ACTOR}" -a "${ATESPACE}" --mode=sync
kubectl ate get actor "${ACTOR}" -a "${ATESPACE}"

echo ""
echo "[Step 5] Waking actor on demand with a 3rd request (all 3 counters must equal 3):"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${ACTOR}" "${PORT}")"
resp="$(curl -sS -X POST -H "Content-Type: application/json" -d '{"note":"after-resume-3"}' "http://127.0.0.1:${PORT}/step")"
echo "${resp}" | jq .

mem="$(echo "${resp}" | jq -r '.memory_count')"
rfs="$(echo "${resp}" | jq -r '.rootfs_count')"
vol="$(echo "${resp}" | jq -r '.volume_count')"

if [ "${mem}" = "3" ] && [ "${rfs}" = "3" ] && [ "${vol}" = "3" ]; then
  stop_proxy "${PROXY_PID}"
  PROXY_PID=""
  kubectl ate suspend actor "${ACTOR}" -a "${ATESPACE}" >/dev/null
  echo "[PASS] Lab 1 verified: memory=${mem}, rootfs=${rfs}, volume=${vol} survived suspend and resume."
else
  echo "[FAIL] Expected all counters to equal 3, got memory=${mem}, rootfs=${rfs}, volume=${vol}." >&2
  exit 1
fi
