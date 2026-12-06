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

# Opens a background kubectl ate proxy actor tunnel and prints its PID.
start_actor_proxy() {
  local atespace="$1"
  local actor="$2"
  local local_port="$3"
  local remote_port="${4:-80}"

  kubectl ate proxy actor "${actor}" "${local_port}:${remote_port}" -a "${atespace}" >/tmp/ate-proxy-"${local_port}".log 2>&1 &
  local pid=$!

  local retries=30
  while [ "${retries}" -gt 0 ]; do
    if ! kill -0 "${pid}" 2>/dev/null; then
      echo "ERROR: kubectl ate proxy exited early. Log:" >&2
      cat "/tmp/ate-proxy-${local_port}.log" >&2 || true
      return 1
    fi
    if curl -sS --max-time 2 "http://127.0.0.1:${local_port}/readyz" >/dev/null 2>&1; then
      echo "${pid}"
      return 0
    fi
    retries=$((retries - 1))
    sleep 1
  done

  kill "${pid}" 2>/dev/null || true
  echo "ERROR: timed out waiting for proxy on 127.0.0.1:${local_port}" >&2
  return 1
}

stop_proxy() {
  local pid="${1:-}"
  if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
  fi
}
