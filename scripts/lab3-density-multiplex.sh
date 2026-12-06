#!/usr/bin/env bash
set -euo pipefail

# Lab 3: High-Density Multiplexing & Oversubscription.
# Creates 12 actors backed by a 2-pod WorkerPool, invokes them through the
# in-cluster mTLS router-client, suspends idle actors, and shows that zero
# Kubernetes Pods are created or deleted during actor churn.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
ACTOR_COUNT="${ACTOR_COUNT:-12}"
PREFIX="lab3-agent"

ensure_rendered_templates

echo "=== Lab 3: High-Density Multiplexing (${ACTOR_COUNT} Actors on 2 Worker Pods) ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"

echo "[Step 1] Recording worker pod count before creating ${ACTOR_COUNT} actors:"
kubectl -n ate-workshop-pools get pods -l ate.dev/workerpool=workshop-gvisor || kubectl -n ate-workshop-pools get pods

echo "[Step 2] Creating ${ACTOR_COUNT} stateful actors (all start SUSPENDED, consuming 0 CPU):"
for i in $(seq -w 1 "${ACTOR_COUNT}"); do
  name="${PREFIX}-${i}"
  if ! kubectl ate get actor "${name}" -a "${ATESPACE}" >/dev/null 2>&1; then
    kubectl ate create actor "${name}" -a "${ATESPACE}" --template stateful-agent-memory >/dev/null
  fi
done
kubectl ate get actors -a "${ATESPACE}"

echo ""
echo "[Step 3] Driving sequential requests across all ${ACTOR_COUNT} actors via router-client:"
client_pod="$(kubectl -n ate-workshop-client get pods -l app=router-client -o jsonpath='{.items[0].metadata.name}')"
kubectl -n ate-workshop-client exec "${client_pod}" -- \
  router-client \
    --mode=multiplex \
    --atespace="${ATESPACE}" \
    --prefix="${PREFIX}" \
    --count="${ACTOR_COUNT}" \
    --path=/step \
    --body='{"note":"lab3-wave-1"}'

echo ""
echo "[Step 4] Inspecting worker capacity usage and suspending half of the actors:"
kubectl ate get workers -l workload=workshop-gvisor
for i in $(seq -w 1 6); do
  kubectl ate suspend actor "${PREFIX}-${i}" -a "${ATESPACE}" >/dev/null
done

echo ""
echo "[Step 5] Verifying worker pod count did not churn:"
kubectl -n ate-workshop-pools get pods
kubectl ate get actors -a "${ATESPACE}"
echo "[PASS] Lab 3 complete: ${ACTOR_COUNT} actors multiplexed across the warm WorkerPool."
