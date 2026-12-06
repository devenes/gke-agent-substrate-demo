#!/usr/bin/env bash
set -euo pipefail

# Builds and pushes workshop container images to Artifact Registry and writes
# exact sha256 image digests into .env.images (ActorTemplates require digests).

TAG="${IMAGE_TAG:-v1.0.0}"
OUT_FILE="${IMAGES_ENV_FILE:-.env.images}"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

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

ensure_docker_auth() {
  local registry_host
  registry_host="${IMAGE_REGISTRY%%/*}"
  if [ ! -f "${HOME}/.docker/config.json" ] || ! grep -q "${registry_host}" "${HOME}/.docker/config.json" 2>/dev/null; then
    if command -v gcloud >/dev/null 2>&1; then
      echo "Configuring Docker credential helper for ${registry_host}..."
      gcloud auth configure-docker "${registry_host}" --quiet
    else
      echo "WARNING: Docker auth for ${registry_host} not detected and gcloud is missing." >&2
    fi
  fi
}

resolve_repo_digest() {
  local image_prefix="$1"
  local full_tag="$2"
  local digest_ref

  digest_ref="$(docker inspect --format='{{range .RepoDigests}}{{println .}}{{end}}' "${full_tag}" \
    | grep "^${image_prefix}@sha256:" | head -n 1 || true)"

  if [ -z "${digest_ref}" ] && command -v gcloud >/dev/null 2>&1; then
    local digest
    digest="$(gcloud artifacts docker images describe "${full_tag}" --format='value(image_summary.digest)' 2>/dev/null || true)"
    if [[ "${digest}" == sha256:* ]]; then
      digest_ref="${image_prefix}@${digest}"
    fi
  fi

  if [ -z "${digest_ref}" ]; then
    echo "ERROR: could not resolve sha256 digest for ${full_tag}" >&2
    exit 1
  fi
  echo "${digest_ref}"
}

build_and_push_image() {
  local name="$1"
  local dockerfile="$2"
  local image_prefix="${IMAGE_REGISTRY}/${name}"
  local full_tag="${image_prefix}:${TAG}"
  local meta_file="${TMP_DIR}/${name}.metadata.json"

  if docker buildx version >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    echo "Building and pushing ${full_tag} (linux/amd64 via buildx)..." >&2
    docker buildx build \
      --platform linux/amd64 \
      --file "${dockerfile}" \
      --tag "${full_tag}" \
      --push \
      --metadata-file "${meta_file}" \
      . >&2

    local digest
    digest="$(jq -r '."containerimage.digest" // empty' "${meta_file}")"
    if [[ "${digest}" == sha256:* ]]; then
      echo "${image_prefix}@${digest}"
      return 0
    fi
  fi

  echo "Building ${full_tag} (linux/amd64)..." >&2
  docker build --platform linux/amd64 -f "${dockerfile}" -t "${full_tag}" . >&2
  echo "Pushing ${full_tag}..." >&2
  docker push "${full_tag}" >&2
  resolve_repo_digest "${image_prefix}" "${full_tag}"
}

main() {
  require_cmd docker
  resolve_registry
  ensure_docker_auth

  local stateful_digest tool_digest client_digest
  stateful_digest="$(build_and_push_image "stateful-agent" "apps/stateful-agent/Dockerfile")"
  tool_digest="$(build_and_push_image "tool-runner" "apps/tool-runner/Dockerfile")"
  client_digest="$(build_and_push_image "router-client" "apps/router-client/Dockerfile")"

  cat > "${OUT_FILE}" <<EOF
STATEFUL_AGENT_IMAGE_DIGEST=${stateful_digest}
TOOL_RUNNER_IMAGE_DIGEST=${tool_digest}
ROUTER_CLIENT_IMAGE=${client_digest}
EOF

  echo "Wrote digest-pinned image references to ${OUT_FILE}:"
  cat "${OUT_FILE}"
}

main "$@"
