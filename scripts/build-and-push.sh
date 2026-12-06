#!/usr/bin/env bash
set -euo pipefail

# Builds and pushes workshop container images to Artifact Registry and writes
# exact sha256 image digests into .env.images (ActorTemplates require digests).

TAG="${IMAGE_TAG:-v1.0.0}"
OUT_FILE="${IMAGES_ENV_FILE:-.env.images}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: required command '$1' not found in PATH." >&2
    exit 1
  fi
}

resolve_registry() {
  if [ -z "${IMAGE_REGISTRY:-}" ]; then
    require_cmd terraform
    IMAGE_REGISTRY="$(terraform -chdir=terraform output -raw artifact_registry_url)"
  fi
  export IMAGE_REGISTRY
}

build_and_push_image() {
  local name="$1"
  local dockerfile="$2"
  local full_tag="${IMAGE_REGISTRY}/${name}:${TAG}"

  echo "Building ${full_tag} (linux/amd64)..."
  docker build --platform linux/amd64 -f "${dockerfile}" -t "${full_tag}" .
  echo "Pushing ${full_tag}..."
  docker push "${full_tag}"

  local digest_ref
  digest_ref="$(docker inspect --format='{{index .RepoDigests 0}}' "${full_tag}")"
  if [ -z "${digest_ref}" ]; then
    echo "ERROR: could not resolve digest for ${full_tag}" >&2
    exit 1
  fi
  echo "${digest_ref}"
}

main() {
  require_cmd docker
  resolve_registry

  local stateful_digest tool_digest client_digest
  stateful_digest="$(build_and_push_image "stateful-agent" "apps/stateful-agent/Dockerfile" | tail -n 1)"
  tool_digest="$(build_and_push_image "tool-runner" "apps/tool-runner/Dockerfile" | tail -n 1)"
  client_digest="$(build_and_push_image "router-client" "apps/router-client/Dockerfile" | tail -n 1)"

  cat > "${OUT_FILE}" <<EOF
STATEFUL_AGENT_IMAGE_DIGEST=${stateful_digest}
TOOL_RUNNER_IMAGE_DIGEST=${tool_digest}
ROUTER_CLIENT_IMAGE=${client_digest}
EOF

  echo "Wrote digest-pinned image references to ${OUT_FILE}:"
  cat "${OUT_FILE}"
}

main "$@"
