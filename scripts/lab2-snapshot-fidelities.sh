#!/usr/bin/env bash
set -euo pipefail

# Lab 2: Snapshot Fidelity Modes (MEMORY vs ROOTFS vs VOLUMES).
# Sends 2 requests, suspends synchronously, sends a 3rd request, and compares
# which state layers survive under each fidelity setting.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
PROXY_PID=""

cleanup() {
  stop_proxy "${PROXY_PID}"
}
trap cleanup EXIT

ensure_rendered_templates

run_fidelity_case() {
  local mode="$1"
  local template="$2"
  local actor="$3"
  local port="$4"
  local want_mem="$5"
  local want_rfs="$6"
  local want_vol="$7"

  echo ""
  echo "--- Testing fidelity: ${mode} (template: ${template}) ---"
  ensure_template "${ATESPACE}" "${template}" "manifests/substrate/rendered/${template}.yaml"
  recreate_actor "${ATESPACE}" "${actor}" "${template}"

  PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${actor}" "${port}")"
  curl -sS -X POST -d '{"note":"step-1"}' "http://127.0.0.1:${port}/step" >/dev/null
  curl -sS -X POST -d '{"note":"step-2"}' "http://127.0.0.1:${port}/step" >/dev/null
  stop_proxy "${PROXY_PID}"
  PROXY_PID=""

  kubectl ate suspend actor "${actor}" -a "${ATESPACE}" --mode=sync

  PROXY_PID="$(start_actor_proxy "${ATESPACE}" "${actor}" "${port}")"
  local resp mem rfs vol
  resp="$(curl -sS -X POST -d '{"note":"after-suspend"}' "http://127.0.0.1:${port}/step")"
  stop_proxy "${PROXY_PID}"
  PROXY_PID=""

  mem="$(echo "${resp}" | jq -r '.memory_count')"
  rfs="$(echo "${resp}" | jq -r '.rootfs_count')"
  vol="$(echo "${resp}" | jq -r '.volume_count')"
  echo "  After resume -> memory=${mem}, rootfs=${rfs}, volume=${vol} (expected: ${want_mem}, ${want_rfs}, ${want_vol})"

  if [ "${mem}" != "${want_mem}" ] || [ "${rfs}" != "${want_rfs}" ] || [ "${vol}" != "${want_vol}" ]; then
    echo "[FAIL] Fidelity ${mode} mismatch." >&2
    exit 1
  fi
  kubectl ate suspend actor "${actor}" -a "${ATESPACE}" >/dev/null
  echo "  [PASS] ${mode} fidelity matches expected state preservation."
}

echo "=== Lab 2: Snapshot Fidelity Modes (MEMORY vs ROOTFS vs VOLUMES) ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
wait_for_workerpool "workshop-gvisor" 1
ensure_atespace "${ATESPACE}"

run_fidelity_case "MEMORY" "stateful-agent-memory" "lab2-memory" 18082 3 3 3
run_fidelity_case "ROOTFS" "stateful-agent-rootfs" "lab2-rootfs" 18083 1 3 3
run_fidelity_case "VOLUMES" "stateful-agent-volumes" "lab2-volumes" 18084 1 1 3

echo ""
echo "[PASS] Lab 2 verified all three snapshot fidelity modes."
