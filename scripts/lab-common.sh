#!/usr/bin/env bash
# Shared helper functions sourced by workshop lab scripts.

ensure_rendered_templates() {
  if [ ! -d "manifests/substrate/rendered" ]; then
    echo "ERROR: manifests/substrate/rendered/ not found. Run 'make render-templates' first." >&2
    exit 1
  fi
}

ensure_atespace() {
  local name="$1"
  if ! kubectl ate get atespace "${name}" >/dev/null 2>&1; then
    echo "Creating atespace '${name}'..."
    kubectl ate create atespace "${name}"
  else
    echo "Atespace '${name}' already exists."
  fi
}

ensure_template() {
  local atespace="$1"
  local name="$2"
  local file="$3"
  if ! kubectl ate get actor-template "${name}" -a "${atespace}" >/dev/null 2>&1; then
    echo "Creating ActorTemplate '${atespace}/${name}' from ${file}..."
    kubectl ate create actor-template -f "${file}"
  else
    echo "ActorTemplate '${atespace}/${name}' already exists."
  fi
}

recreate_actor() {
  local atespace="$1"
  local actor="$2"
  local template="$3"
  if kubectl ate get actor "${actor}" -a "${atespace}" >/dev/null 2>&1; then
    kubectl ate delete actor "${actor}" -a "${atespace}"
  fi
  echo "Creating actor '${atespace}/${actor}' from template '${template}'..."
  kubectl ate create actor "${actor}" -a "${atespace}" --template "${template}"
}

# Waits until at least min_workers active workers register for the given workload label.
wait_for_workerpool() {
  local workload_label="$1"
  local min_workers="${2:-1}"
  local max_wait="${3:-90}"
  local elapsed=0

  while [ "${elapsed}" -lt "${max_wait}" ]; do
    local active
    active="$(kubectl ate get workers -l "workload=${workload_label}" -o json 2>/dev/null \
      | jq -r '[.workers[]? | select(.status.state == "WORKER_STATE_ACTIVE")] | length' 2>/dev/null || echo "0")"
    if [ -n "${active}" ] && [ "${active}" -ge "${min_workers}" ]; then
      echo "WorkerPool '${workload_label}' ready (${active} active worker(s))."
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done

  echo "ERROR: timed out waiting for ${min_workers} active worker(s) in pool '${workload_label}'." >&2
  kubectl -n ate-workshop-pools get pods >&2 || true
  kubectl ate get workers -l "workload=${workload_label}" >&2 || true
  return 1
}

get_router_client_pod() {
  local pod
  pod="$(kubectl -n ate-workshop-client get pods -l app=router-client \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [ -z "${pod}" ]; then
    echo "ERROR: no Running router-client pod found in ate-workshop-client. Run 'make render-templates && make base-apply'." >&2
    return 1
  fi
  echo "${pod}"
}

assert_eq() {
  local label="$1"
  local got="$2"
  local want="$3"
  if [ "${got}" != "${want}" ]; then
    echo "[FAIL] ${label}: expected '${want}', got '${got}'." >&2
    exit 1
  fi
}

# Suspends any currently RUNNING actors in an atespace in parallel so warm
# worker capacity stays free when labs run sequentially (for example make verify-labs).
suspend_running_actors() {
  local atespace="$1"
  local running
  running="$(kubectl ate get actors -a "${atespace}" -o json 2>/dev/null \
    | jq -r '.actors[]? | select(.status.state == "ACTOR_STATE_RUNNING") | .metadata.name' 2>/dev/null || true)"
  if [ -z "${running}" ]; then
    return 0
  fi
  local pids=()
  while IFS= read -r actor; do
    [ -n "${actor}" ] || continue
    kubectl ate suspend actor "${actor}" -a "${atespace}" >/dev/null 2>&1 &
    pids+=("$!")
  done <<< "${running}"
  for pid in "${pids[@]}"; do
    wait "${pid}" || true
  done
}

# Opens a background kubectl ate proxy actor tunnel and prints its PID.
start_actor_proxy() {
  local atespace="$1"
  local actor="$2"
  local local_port="$3"
  local remote_port="${4:-80}"
  local retries="${5:-45}"
  local log_file="/tmp/ate-proxy-${local_port}-$$.log"

  kubectl ate proxy actor "${actor}" "${local_port}:${remote_port}" -a "${atespace}" >"${log_file}" 2>&1 &
  local pid=$!

  local remaining="${retries}"
  while [ "${remaining}" -gt 0 ]; do
    if ! kill -0 "${pid}" 2>/dev/null; then
      echo "ERROR: kubectl ate proxy exited early. Log:" >&2
      cat "${log_file}" >&2 || true
      rm -f "${log_file}"
      return 1
    fi
    if curl -sS --max-time 2 "http://127.0.0.1:${local_port}/readyz" >/dev/null 2>&1; then
      echo "${pid}"
      return 0
    fi
    remaining=$((remaining - 1))
    sleep 1
  done

  kill "${pid}" 2>/dev/null || true
  echo "ERROR: timed out waiting for proxy on 127.0.0.1:${local_port} after ${retries} attempts. Log:" >&2
  cat "${log_file}" >&2 || true
  rm -f "${log_file}"
  return 1
}

stop_proxy() {
  local pid="${1:-}"
  if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
  fi
  rm -f /tmp/ate-proxy-*-$$.log 2>/dev/null || true
}
