#!/usr/bin/env bash
set -euo pipefail

# Workshop pre-flight check verifying GKE Standard 1.37+, node pool isolation,
# Agent Substrate control plane health, SandboxConfigs, and kubectl-ate access.

PASSED=0
FAILED=0

pass() {
  echo "  [PASS] $1"
  PASSED=$((PASSED + 1))
}

fail() {
  echo "  [FAIL] $1"
  FAILED=$((FAILED + 1))
}

echo "================================================================================"
echo " GKE Agent Substrate Workshop: Pre-Flight Environment Check"
echo "================================================================================"

echo ""
echo "1. Local Tooling Check"
for cmd in kubectl jq curl python3; do
  if command -v "${cmd}" >/dev/null 2>&1; then
    pass "${cmd} installed"
  else
    fail "${cmd} missing from PATH"
  fi
done

if command -v kubectl-ate >/dev/null 2>&1; then
  pass "kubectl-ate plugin installed ($(kubectl ate --version 2>/dev/null | head -n 1 || echo 'present'))"
else
  fail "kubectl-ate plugin missing from PATH"
fi

echo ""
echo "2. GKE Cluster Version, Mode & Node Pools Check"
if kubectl get nodes -l cloud.google.com/gke-autopilot=true --no-headers 2>/dev/null | grep -q .; then
  fail "Connected cluster is GKE Autopilot (Agent Substrate requires GKE Standard 1.37+)"
else
  pass "Connected cluster is not GKE Autopilot"
fi

server_minor="$(kubectl version -o json 2>/dev/null | jq -r '.serverVersion.minor // "0"' | tr -dc '0-9')"
if [ -n "${server_minor}" ] && [ "${server_minor}" -ge 37 ]; then
  pass "GKE control plane version is 1.${server_minor} (>= 1.37 required)"
else
  fail "GKE control plane version 1.${server_minor:-unknown} is below 1.37"
fi

if kubectl get nodes -l ate.dev/workloadType=ate-system-infra --no-headers 2>/dev/null | grep -q " Ready "; then
  pass "Isolated ate-system-infra node pool Ready"
else
  fail "ate-system-infra node pool not Ready"
fi

if kubectl get nodes -l ate.dev/workloadType=ate-postgres --no-headers 2>/dev/null | grep -q " Ready "; then
  pass "Isolated ate-postgres node pool Ready"
else
  fail "ate-postgres node pool not Ready"
fi

if kubectl get nodes -l ate.dev/pool-role=worker-gvisor --no-headers 2>/dev/null | grep -q " Ready "; then
  pass "gVisor worker node pool Ready"
else
  fail "ate-workers-gvisor node pool not Ready"
fi

echo ""
echo "3. Agent Substrate Control Plane & Data Plane Check"
for deploy in ate-api-server ate-controller atenet-router atenet-egress k8s-credential-provider ate-idp-server; do
  ready="$(kubectl -n ate-system get deployment "${deploy}" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "")"
  if [ -n "${ready}" ] && [ "${ready}" -ge 1 ]; then
    pass "ate-system/${deploy} available (${ready} replica(s))"
  else
    fail "ate-system/${deploy} not available"
  fi
done

podcert_ready="$(kubectl -n podcertificate-controller-system get deployment podcertificate-controller -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "")"
if [ -n "${podcert_ready}" ] && [ "${podcert_ready}" -ge 1 ]; then
  pass "podcertificate-controller-system/podcertificate-controller available (${podcert_ready} replica(s))"
else
  fail "podcertificate-controller-system/podcertificate-controller not available"
fi

pg_ready="$(kubectl -n ate-system get statefulset postgres -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")"
if [ -n "${pg_ready}" ] && [ "${pg_ready}" -ge 1 ]; then
  pass "ate-system/postgres StatefulSet Ready (${pg_ready} replica(s))"
else
  fail "ate-system/postgres StatefulSet has 0 Ready pods"
fi

atelet_ready="$(kubectl -n ate-system get daemonset atelet -o jsonpath='{.status.numberReady}' 2>/dev/null || echo "0")"
if [ -n "${atelet_ready}" ] && [ "${atelet_ready}" -ge 1 ]; then
  pass "ate-system/atelet DaemonSet Ready (${atelet_ready} node(s))"
else
  fail "ate-system/atelet DaemonSet has 0 Ready pods"
fi

echo ""
echo "4. SandboxConfigs & KVM Capacity Check"
if kubectl get sandboxconfig gvisor-default >/dev/null 2>&1; then
  pass "SandboxConfig gvisor-default present"
else
  fail "SandboxConfig gvisor-default missing"
fi

if kubectl get sandboxconfig microvm >/dev/null 2>&1; then
  kvm_nodes="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.capacity.ate\.dev/kvm}{"\n"}{end}' 2>/dev/null | grep -vc '^$' || true)"
  if [ "${kvm_nodes}" -ge 1 ]; then
    pass "SandboxConfig microvm present and ${kvm_nodes} node(s) advertise ate.dev/kvm"
  else
    fail "SandboxConfig microvm present, but 0 nodes advertise ate.dev/kvm"
  fi
else
  echo "  [INFO] SandboxConfig microvm not installed (Lab 8 optional)"
fi

echo ""
echo "5. Workshop Base Resources & Substrate API Check"
rc_ready="$(kubectl -n ate-workshop-client get deployment router-client -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "")"
if [ -n "${rc_ready}" ] && [ "${rc_ready}" -ge 1 ]; then
  pass "ate-workshop-client/router-client available (${rc_ready} replica(s))"
else
  echo "  [INFO] ate-workshop-client/router-client not ready yet (run 'make render-templates && make base-apply' before Labs 3 and 5)"
fi

if kubectl ate get atespaces >/dev/null 2>&1; then
  pass "kubectl ate connected to ate-api-server"
else
  fail "kubectl ate failed to reach ate-api-server"
fi

echo ""
echo "================================================================================"
echo " Summary: ${PASSED} PASSED, ${FAILED} FAILED"
echo "================================================================================"

if [ "${FAILED}" -gt 0 ]; then
  exit 1
fi
