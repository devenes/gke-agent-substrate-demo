#!/usr/bin/env bash
set -euo pipefail

# Lab 4: Multi-Template Shared WorkerPool & Cross-Atespace Isolation.
# Runs stateful-agent (tenant-alpha) and tool-runner (tenant-beta) on the exact
# same shared WorkerPool while proving each actor reads its own actorMetadata.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

PROXY_ALPHA_PID=""
PROXY_BETA_PID=""

cleanup() {
  stop_proxy "${PROXY_ALPHA_PID}"
  stop_proxy "${PROXY_BETA_PID}"
}
trap cleanup EXIT

ensure_rendered_templates

echo "=== Lab 4: Multi-Template Shared WorkerPool & Cross-Atespace Isolation ==="
kubectl apply -f manifests/k8s/workerpools/pool-shared.yaml
wait_for_workerpool "workshop-shared" 1
ensure_atespace "tenant-alpha"
ensure_atespace "tenant-beta"

ensure_template "tenant-alpha" "stateful-agent-shared" "manifests/substrate/rendered/stateful-agent-shared.yaml"
ensure_template "tenant-beta" "tool-runner-shared" "manifests/substrate/rendered/tool-runner-shared.yaml"

recreate_actor "tenant-alpha" "lab4-alpha-agent" "stateful-agent-shared"
recreate_actor "tenant-beta" "lab4-beta-tools" "tool-runner-shared"

echo "[Step 1] Calling tenant-alpha/lab4-alpha-agent (stateful-agent binary):"
PROXY_ALPHA_PID="$(start_actor_proxy "tenant-alpha" "lab4-alpha-agent" 18085)"
alpha_resp="$(curl -sS -X POST -d '{"note":"alpha-shared-pool"}' "http://127.0.0.1:18085/step")"
echo "${alpha_resp}" | jq .

echo ""
echo "[Step 2] Calling tenant-beta/lab4-beta-tools (tool-runner binary) on the SAME WorkerPool:"
PROXY_BETA_PID="$(start_actor_proxy "tenant-beta" "lab4-beta-tools" 18086)"
beta_resp="$(curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"tool":"word_count","input":"two different binaries sharing one warm worker pool"}' \
  "http://127.0.0.1:18086/run")"
echo "${beta_resp}" | jq .

echo ""
echo "[Step 3] Verifying both actors share workshop-shared workers while preserving distinct atespaces:"
kubectl ate get workers -l workload=workshop-shared
kubectl ate get actors -A

alpha_space="$(echo "${alpha_resp}" | jq -r '.actor.atespace')"
beta_space="$(echo "${beta_resp}" | jq -r '.actor.atespace')"
if [ "${alpha_space}" = "tenant-alpha" ] && [ "${beta_space}" = "tenant-beta" ]; then
  stop_proxy "${PROXY_ALPHA_PID}"
  stop_proxy "${PROXY_BETA_PID}"
  PROXY_ALPHA_PID=""
  PROXY_BETA_PID=""
  kubectl ate suspend actor "lab4-alpha-agent" -a "tenant-alpha" >/dev/null
  kubectl ate suspend actor "lab4-beta-tools" -a "tenant-beta" >/dev/null
  echo "[PASS] Lab 4 verified: distinct binaries and atespaces safely share workshop-shared."
else
  echo "[FAIL] Unexpected actorMetadata atespaces: alpha=${alpha_space}, beta=${beta_space}" >&2
  exit 1
fi
