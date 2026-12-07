#!/usr/bin/env bash
set -euo pipefail

# Lab 3: High-Density Multiplexing & Oversubscription.
# Creates 12 actors backed by a 2-pod WorkerPool (6 active slots total),
# multiplexes them in two waves across the warm workers via the in-cluster
# SPIFFE mTLS router-client, verifies RAM state persists on re-wakeup, and
# proves zero Kubernetes Pods were created or deleted during actor churn.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
ACTOR_COUNT="${ACTOR_COUNT:-12}"
WAVE_SIZE="${WAVE_SIZE:-6}"
PREFIX="lab3-agent"

ensure_rendered_templates

echo "=== Lab 3: High-Density Multiplexing (${ACTOR_COUNT} Actors on 2 Worker Pods) ==="
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
wait_for_workerpool "workshop-gvisor" 2
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"

echo "[Step 1] Recording worker pod count and releasing any leftover running actors in ${ATESPACE}:"
suspend_running_actors "${ATESPACE}"
pods_before="$(kubectl -n ate-workshop-pools get pods -l workload=workshop-gvisor --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [ "${pods_before}" = "0" ]; then
  pods_before="$(kubectl -n ate-workshop-pools get pods --no-headers | grep -c '^workshop-gvisor-' || true)"
fi
kubectl -n ate-workshop-pools get pods
echo "  Initial workshop-gvisor worker pod count: ${pods_before}"

echo ""
echo "[Step 2] Creating ${ACTOR_COUNT} stateful actors (all start SUSPENDED, consuming 0 CPU):"
for ((i = 1; i <= ACTOR_COUNT; i++)); do
  actor_num="$(printf '%02d' "${i}")"
  recreate_actor "${ATESPACE}" "${PREFIX}-${actor_num}" "stateful-agent-memory" >/dev/null
done
kubectl ate get actors -a "${ATESPACE}"

client_pod="$(get_router_client_pod)"

build_actor_csv() {
  local start_idx="$1"
  local end_idx="$2"
  local csv=""
  local idx
  for ((idx = start_idx; idx <= end_idx; idx++)); do
    if [ -n "${csv}" ]; then
      csv="${csv},"
    fi
    csv="${csv}${PREFIX}-$(printf '%02d' "${idx}")"
  done
  echo "${csv}"
}

wave1_end="${WAVE_SIZE}"
if [ "${wave1_end}" -gt "${ACTOR_COUNT}" ]; then
  wave1_end="${ACTOR_COUNT}"
fi
wave1_csv="$(build_actor_csv 1 "${wave1_end}")"

echo ""
echo "[Step 3] Wave 1: Waking actors 01..$(printf '%02d' "${wave1_end}") on the 2 warm worker pods via SPIFFE mTLS:"
kubectl -n ate-workshop-client exec "${client_pod}" -- \
  router-client \
    --mode=multiplex \
    --atespace="${ATESPACE}" \
    --actors="${wave1_csv}" \
    --path=/step \
    --body='{"note":"lab3-wave-1"}'

kubectl ate get workers -l workload=workshop-gvisor

echo ""
echo "[Step 4] Suspending Wave 1 actors (releasing worker capacity back to the warm pool):"
for ((i = 1; i <= wave1_end; i++)); do
  kubectl ate suspend actor "${PREFIX}-$(printf '%02d' "${i}")" -a "${ATESPACE}" --mode=sync >/dev/null
done

if [ "${ACTOR_COUNT}" -gt "${wave1_end}" ]; then
  wave2_start=$((wave1_end + 1))
  wave2_csv="$(build_actor_csv "${wave2_start}" "${ACTOR_COUNT}")"

  echo ""
  echo "[Step 5] Wave 2: Waking actors $(printf '%02d' "${wave2_start}")..$(printf '%02d' "${ACTOR_COUNT}") onto the SAME 2 worker pods:"
  kubectl -n ate-workshop-client exec "${client_pod}" -- \
    router-client \
      --mode=multiplex \
      --atespace="${ATESPACE}" \
      --actors="${wave2_csv}" \
      --path=/step \
      --body='{"note":"lab3-wave-2"}'

  kubectl ate get workers -l workload=workshop-gvisor

  echo ""
  echo "[Step 6] Suspending Wave 2 actors and re-waking Wave 1 to verify RAM state survived multiplexing:"
  for ((i = wave2_start; i <= ACTOR_COUNT; i++)); do
    kubectl ate suspend actor "${PREFIX}-$(printf '%02d' "${i}")" -a "${ATESPACE}" --mode=sync >/dev/null
  done
fi

rewake_json="$(kubectl -n ate-workshop-client exec "${client_pod}" -- \
  router-client \
    --mode=multiplex \
    --atespace="${ATESPACE}" \
    --actors="${wave1_csv}" \
    --path=/step \
    --body='{"note":"lab3-wave-3-rewake"}' \
    --json)"

echo "${rewake_json}" | jq '{mode, total, succeeded, failed, p50_ms, p95_ms, max_ms}'
assert_eq "Wave 1 re-wake failures" "$(echo "${rewake_json}" | jq -r '.failed')" "0"

bad_mem="$(echo "${rewake_json}" | jq -r '[.results[] | (.body | fromjson | .memory_count) | select(. != 2)] | length')"
assert_eq "Wave 1 actors with memory_count != 2 after multiplexing" "${bad_mem}" "0"

echo ""
echo "[Step 7] Verifying zero Kubernetes worker Pod churn:"
pods_after="$(kubectl -n ate-workshop-pools get pods -l workload=workshop-gvisor --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [ "${pods_after}" = "0" ]; then
  pods_after="$(kubectl -n ate-workshop-pools get pods --no-headers | grep -c '^workshop-gvisor-' || true)"
fi
kubectl -n ate-workshop-pools get pods
assert_eq "workshop-gvisor worker pod count unchanged" "${pods_after}" "${pods_before}"

kubectl ate get actors -a "${ATESPACE}"
suspend_running_actors "${ATESPACE}"
echo "[PASS] Lab 3 verified: ${ACTOR_COUNT} actors multiplexed across ${pods_after} steady worker Pods with zero Pod churn."
