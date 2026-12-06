#!/usr/bin/env bash
set -euo pipefail

# Lab 5: Request Parking Under WorkerPool Saturation.
# workshop-parking has 2 workers sized to 1 actor each.
# Step 1 occupies both slots with lab5-park-01 and lab5-park-02.
# Step 2 fires concurrent requests to lab5-park-03 and lab5-park-04 (which park in
# atenet-router), then suspends lab5-park-01 and lab5-park-02 after 2 seconds so
# the parked requests succeed with HTTP 200 instead of failing with 503.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"

ensure_rendered_templates

echo "=== Lab 5: Request Parking Under Pool Saturation ==="
kubectl apply -f manifests/k8s/workerpools/pool-parking.yaml
wait_for_workerpool "workshop-parking" 2
ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-parking" "manifests/substrate/rendered/stateful-agent-parking.yaml"

for i in 01 02 03 04; do
  recreate_actor "${ATESPACE}" "lab5-park-${i}" "stateful-agent-parking"
done

client_pod="$(get_router_client_pod)"

echo "[Step 1] Filling both slots in workshop-parking (lab5-park-01 and lab5-park-02):"
kubectl -n ate-workshop-client exec "${client_pod}" -- \
  router-client \
    --mode=parking \
    --concurrency=2 \
    --atespace="${ATESPACE}" \
    --actors="lab5-park-01,lab5-park-02" \
    --path=/step \
    --body='{"note":"occupy-slots"}'

kubectl ate get workers -l workload=workshop-parking

echo ""
echo "[Step 2] Firing concurrent requests to lab5-park-03 and lab5-park-04 while pool is full."
echo "         After 2 seconds, lab5-park-01 and lab5-park-02 suspend to free worker slots."
(
  sleep 2
  echo "  -> Suspending lab5-park-01 and lab5-park-02 to release worker capacity..."
  kubectl ate suspend actor lab5-park-01 -a "${ATESPACE}" >/dev/null
  kubectl ate suspend actor lab5-park-02 -a "${ATESPACE}" >/dev/null
) &
SUSPEND_BG_PID=$!

parking_json="$(kubectl -n ate-workshop-client exec "${client_pod}" -- \
  router-client \
    --mode=parking \
    --concurrency=2 \
    --atespace="${ATESPACE}" \
    --actors="lab5-park-03,lab5-park-04" \
    --path=/step \
    --body='{"note":"parked-and-served"}' \
    --json)"

wait "${SUSPEND_BG_PID}"

echo "${parking_json}" | jq '{mode, total, succeeded, failed, status_codes, p50_ms, p95_ms, max_ms}'
assert_eq "Parked burst succeeded count" "$(echo "${parking_json}" | jq -r '.succeeded')" "2"
assert_eq "Parked burst failed count" "$(echo "${parking_json}" | jq -r '.failed')" "0"

max_ms="$(echo "${parking_json}" | jq -r '.max_ms')"
if [ "${max_ms}" -lt 1500 ]; then
  echo "[FAIL] Expected parked request latency >= 1500ms (proving parking waited for slot release), got ${max_ms}ms." >&2
  exit 1
fi

echo "[PASS] Lab 5 verified: parked requests waited ${max_ms}ms for freed workers and returned HTTP 200."
