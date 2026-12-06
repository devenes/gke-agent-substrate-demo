#!/usr/bin/env bash
set -euo pipefail

# Renders ActorTemplate manifests and router-client Deployment with exact
# digest-pinned container image references (name@sha256:...).

ENV_FILE="${IMAGES_ENV_FILE:-.env.images}"
SRC_DIR="manifests/substrate/templates"
OUT_DIR="manifests/substrate/rendered"

if [ -f "${ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi

STATEFUL_AGENT_IMAGE_DIGEST="${STATEFUL_AGENT_IMAGE_DIGEST:-}"
TOOL_RUNNER_IMAGE_DIGEST="${TOOL_RUNNER_IMAGE_DIGEST:-}"
ROUTER_CLIENT_IMAGE="${ROUTER_CLIENT_IMAGE:-}"

validate_digest() {
  local var_name="$1"
  local value="$2"
  if [ -z "${value}" ]; then
    echo "ERROR: ${var_name} is empty. Run 'make build-images' or export ${var_name}." >&2
    exit 1
  fi
  if [[ "${value}" != *"@sha256:"* ]]; then
    echo "ERROR: ${var_name} must include a sha256 digest (got: ${value})." >&2
    echo "Agent Substrate rejects ActorTemplate images without @sha256: digests." >&2
    exit 1
  fi
}

validate_digest "STATEFUL_AGENT_IMAGE_DIGEST" "${STATEFUL_AGENT_IMAGE_DIGEST}"
validate_digest "TOOL_RUNNER_IMAGE_DIGEST" "${TOOL_RUNNER_IMAGE_DIGEST}"

if [ -z "${ROUTER_CLIENT_IMAGE}" ]; then
  echo "ERROR: ROUTER_CLIENT_IMAGE is empty. Run 'make build-images' or export ROUTER_CLIENT_IMAGE." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"

for tmpl in "${SRC_DIR}"/*.yaml; do
  base="$(basename "${tmpl}")"
  sed \
    -e "s|\${STATEFUL_AGENT_IMAGE_DIGEST}|${STATEFUL_AGENT_IMAGE_DIGEST}|g" \
    -e "s|\${TOOL_RUNNER_IMAGE_DIGEST}|${TOOL_RUNNER_IMAGE_DIGEST}|g" \
    "${tmpl}" > "${OUT_DIR}/${base}"
  echo "Rendered ${OUT_DIR}/${base}"
done

sed \
  -e "s|\${ROUTER_CLIENT_IMAGE}|${ROUTER_CLIENT_IMAGE}|g" \
  manifests/k8s/base/router-client.yaml > "${OUT_DIR}/router-client-deployment.yaml"
echo "Rendered ${OUT_DIR}/router-client-deployment.yaml"
