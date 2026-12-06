#!/usr/bin/env bash
set -euo pipefail

# Lab 8: Sandbox Class Comparison (gVisor vs Cloud Hypervisor microVM).
# Deploys the exact same stateful-agent image on both sandbox classes, compares
# /proc/version kernel output, and verifies RAM + volume state survives
# suspend and resume on microVM.

# shellcheck source=scripts/lab-common.sh
source "$(dirname "$0")/lab-common.sh"

ATESPACE="tenant-alpha"
PROXY_PID=""

cleanup() {
  stop_proxy "${PROXY_PID}"
}
trap cleanup EXIT

ensure_rendered_templates

echo "=== Lab 8: Sandbox Classes Comparison (gVisor vs Cloud Hypervisor microVM) ==="
echo "[Step 1] Checking cluster nodes advertising ate.dev/kvm:"
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.capacity.ate\.dev/kvm}{"\n"}{end}'

echo ""
echo "[Step 2] Applying gVisor and microVM WorkerPools:"
kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
kubectl apply -f manifests/k8s/workerpools/pool-microvm.yaml

ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
ensure_template "${ATESPACE}" "stateful-agent-microvm" "manifests/substrate/rendered/stateful-agent-microvm.yaml"

recreate_actor "${ATESPACE}" "lab8-gvisor" "stateful-agent-memory"
recreate_actor "${ATESPACE}" "lab8-microvm" "stateful-agent-microvm"

echo ""
echo "[Step 3] Inspecting kernel and runtime inside gVisor sandbox:"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-gvisor" 18090)"
curl -sS "http://127.0.0.1:18090/healthz" | jq '{actor: .actor.name, kernel_version}'
stop_proxy "${PROXY_PID}"
PROXY_PID=""

echo ""
echo "[Step 4] Inspecting kernel and testing full-state suspend/resume inside Cloud Hypervisor microVM:"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-microvm" 18091)"
curl -sS "http://127.0.0.1:18091/healthz" | jq '{actor: .actor.name, kernel_version}'
curl -sS -X POST -d '{"note":"microvm-step-1"}' "http://127.0.0.1:18091/step" | jq '{memory_count, rootfs_count, volume_count}'
stop_proxy "${PROXY_PID}"
PROXY_PID=""

kubectl ate suspend actor lab8-microvm -a "${ATESPACE}" --mode=sync
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-microvm" 18091)"
resp="$(curl -sS -X POST -d '{"note":"microvm-step-2"}' "http://127.0.0.1:18091/step")"
echo "${resp}" | jq '{actor: .actor.name, memory_count, rootfs_count, volume_count}'

mem="$(echo "${resp}" | jq -r '.memory_count')"
vol="$(echo "${resp}" | jq -r '.volume_count')"
if [ "${mem}" = "2" ] && [ "${vol}" = "2" ]; then
  echo "[PASS] Lab 8 verified: guest RAM and virtio-fs volume state survived microVM suspend/resume."
else
  echo "[FAIL] Expected memory_count=2 and volume_count=2 on microVM, got mem=${mem}, vol=${vol}." >&2
  exit 1
fi
