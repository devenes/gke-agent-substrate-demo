#!/usr/bin/env bash
set -euo pipefail

# Lab 8: Sandbox Class Comparison (gVisor vs Cloud Hypervisor microVM).
# Deploys the exact same stateful-agent image on both sandbox classes, compares
# /proc/version kernel output, and verifies RAM + rootfs + volume state survives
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
wait_for_workerpool "workshop-gvisor" 1
wait_for_workerpool "workshop-microvm" 1 120

ensure_atespace "${ATESPACE}"
ensure_template "${ATESPACE}" "stateful-agent-memory" "manifests/substrate/rendered/stateful-agent-memory.yaml"
ensure_template "${ATESPACE}" "stateful-agent-microvm" "manifests/substrate/rendered/stateful-agent-microvm.yaml"

recreate_actor "${ATESPACE}" "lab8-gvisor" "stateful-agent-memory"
recreate_actor "${ATESPACE}" "lab8-microvm" "stateful-agent-microvm"

echo ""
echo "[Step 3] Inspecting kernel and runtime inside gVisor sandbox:"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-gvisor" 18090)"
gvisor_health="$(curl -sS "http://127.0.0.1:18090/healthz")"
echo "${gvisor_health}" | jq '{actor: .actor.name, kernel_version}'
gvisor_kernel="$(echo "${gvisor_health}" | jq -r '.kernel_version')"
stop_proxy "${PROXY_PID}"
PROXY_PID=""

echo ""
echo "[Step 4] Inspecting kernel and testing full-state suspend/resume inside Cloud Hypervisor microVM:"
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-microvm" 18091 80 150)"
microvm_health="$(curl -sS "http://127.0.0.1:18091/healthz")"
echo "${microvm_health}" | jq '{actor: .actor.name, kernel_version}'
microvm_kernel="$(echo "${microvm_health}" | jq -r '.kernel_version')"

if [ -z "${gvisor_kernel}" ] || [ -z "${microvm_kernel}" ] || [ "${gvisor_kernel}" = "${microvm_kernel}" ]; then
  echo "[FAIL] Expected distinct kernel_version strings between gVisor and microVM." >&2
  exit 1
fi

curl -sS -X POST -d '{"note":"microvm-step-1"}' "http://127.0.0.1:18091/step" | jq '{memory_count, rootfs_count, volume_count}'
stop_proxy "${PROXY_PID}"
PROXY_PID=""

kubectl ate suspend actor lab8-microvm -a "${ATESPACE}" --mode=sync
PROXY_PID="$(start_actor_proxy "${ATESPACE}" "lab8-microvm" 18091 80 150)"
resp="$(curl -sS -X POST -d '{"note":"microvm-step-2"}' "http://127.0.0.1:18091/step")"
echo "${resp}" | jq '{actor: .actor.name, memory_count, rootfs_count, volume_count}'

assert_eq "microVM memory_count" "$(echo "${resp}" | jq -r '.memory_count')" "2"
assert_eq "microVM rootfs_count" "$(echo "${resp}" | jq -r '.rootfs_count')" "2"
assert_eq "microVM volume_count" "$(echo "${resp}" | jq -r '.volume_count')" "2"

stop_proxy "${PROXY_PID}"
PROXY_PID=""
kubectl ate suspend actor lab8-gvisor -a "${ATESPACE}" >/dev/null
kubectl ate suspend actor lab8-microvm -a "${ATESPACE}" >/dev/null
echo "[PASS] Lab 8 verified: distinct kernels confirmed and guest RAM + rootfs + virtio-fs survived microVM suspend/resume."
