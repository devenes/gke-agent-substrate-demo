#!/usr/bin/env bash
set -euo pipefail

# Layer 2 installer: bridges Terraform Layer 1 outputs to upstream ate-setup
# (agent-substrate/substrate v1.0.1) using pre-built release images.

SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.1}"
SUBSTRATE_IMAGE_REPO="${SUBSTRATE_IMAGE_REPO:-ghcr.io/agent-substrate/substrate}"
SUBSTRATE_SRC_DIR="${SUBSTRATE_SRC_DIR:-/tmp/agent-substrate-${SUBSTRATE_VERSION}}"
SANDBOX_CLASSES="${SANDBOX_CLASSES:-gvisor,microvm}"
# Bundled PostgreSQL requests a 500Gi PVC, which exceeds the default 500 GB
# regional SSD_TOTAL_GB quota when combined with pd-balanced node boot disks.
# Default to GKE's 'standard' (pd-standard) StorageClass for workshops; override
# with ATE_API_POSTGRES_STORAGE_CLASS=standard-rwo or dynamic-rwo in production.
POSTGRES_STORAGE_CLASS="${ATE_API_POSTGRES_STORAGE_CLASS:-standard}"
ACTION="${1:-install}"

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: required command '$1' not found in PATH." >&2
    exit 1
  fi
}

load_tf_outputs() {
  if [ -z "${BUCKET_NAME:-}" ] || [ -z "${SNAPSHOT_TRANSFER_GSA_NAME:-}" ] || [ -z "${PROJECT_ID:-}" ]; then
    require_cmd terraform
    require_cmd jq
    echo "Loading Layer 1 outputs from terraform/..."
    local tf_json
    tf_json="$(terraform -chdir=terraform output -json)"
    PROJECT_ID="${PROJECT_ID:-$(echo "$tf_json" | jq -r '.project_id.value')}"
    PROJECT_NUMBER="${PROJECT_NUMBER:-$(echo "$tf_json" | jq -r '.project_number.value')}"
    REGION="${REGION:-$(echo "$tf_json" | jq -r '.region.value')}"
    CLUSTER_LOCATION="${CLUSTER_LOCATION:-$(echo "$tf_json" | jq -r '.zone.value')}"
    CLUSTER_NAME="${CLUSTER_NAME:-$(echo "$tf_json" | jq -r '.cluster_name.value')}"
    BUCKET_NAME="${BUCKET_NAME:-$(echo "$tf_json" | jq -r '.snapshot_bucket_name.value')}"
    SNAPSHOT_LOCATION="${SNAPSHOT_LOCATION:-$(echo "$tf_json" | jq -r '.snapshot_location.value')}"
    SNAPSHOT_TRANSFER_GSA_NAME="${SNAPSHOT_TRANSFER_GSA_NAME:-$(echo "$tf_json" | jq -r '.snapshot_transfer_gsa_name.value')}"
  fi

  export PROJECT_ID PROJECT_NUMBER REGION CLUSTER_LOCATION CLUSTER_NAME
  export BUCKET_NAME SNAPSHOT_LOCATION SNAPSHOT_TRANSFER_GSA_NAME
  export ATE_INSTALL_CORDON_SYSTEM_INFRA_COMPONENTS="true"
  export CLOUDSDK_STORAGE_PARALLEL_COMPOSITE_UPLOAD_ENABLED="False"
}

ensure_substrate_checkout() {
  require_cmd git
  require_cmd go
  if [ ! -d "${SUBSTRATE_SRC_DIR}/.git" ]; then
    echo "Cloning agent-substrate/substrate (${SUBSTRATE_VERSION}) into ${SUBSTRATE_SRC_DIR}..."
    git clone --depth 1 --branch "${SUBSTRATE_VERSION}" \
      https://github.com/agent-substrate/substrate.git "${SUBSTRATE_SRC_DIR}"
  else
    echo "Using existing Substrate checkout at ${SUBSTRATE_SRC_DIR}."
  fi
}

main() {
  require_cmd kubectl
  load_tf_outputs
  ensure_substrate_checkout

  local allowed_spiffe_ids
  allowed_spiffe_ids="${ATE_INGRESS_ALLOWED_SPIFFE_IDS:-spiffe://cluster.local/ns/ate-system/sa/atenet-client,spiffe://cluster.local/ns/ate-workshop-client/sa/router-client}"

  case "${ACTION}" in
    install)
      echo "Installing Agent Substrate ${SUBSTRATE_VERSION} onto cluster ${CLUSTER_NAME}..."
      echo "  Snapshot location : ${SNAPSHOT_LOCATION}"
      echo "  Transfer GSA      : ${SNAPSHOT_TRANSFER_GSA_NAME}"
      echo "  Sandbox classes   : ${SANDBOX_CLASSES}"
      echo "  Postgres SC       : ${POSTGRES_STORAGE_CLASS}"
      echo "  Ingress SPIFFE IDs: ${allowed_spiffe_ids}"
      (
        cd "${SUBSTRATE_SRC_DIR}"
        go run ./cmd/ate-setup deploy ate-system \
          --image-repo="${SUBSTRATE_IMAGE_REPO}" \
          --image-tag="${SUBSTRATE_VERSION}" \
          --storage-bucket-name="${BUCKET_NAME}" \
          --snapshot-location="${SNAPSHOT_LOCATION}" \
          --snapshot-transfer-gsa-name="${SNAPSHOT_TRANSFER_GSA_NAME}" \
          --ateapi-postgres-storage-class="${POSTGRES_STORAGE_CLASS}" \
          --cordon-system-infra-components \
          --sandbox-classes="${SANDBOX_CLASSES}" \
          --credential-provider='{"name":"k8s.io"}' \
          --ingress-allowed-spiffe-ids="${allowed_spiffe_ids}"
      )
      echo "Agent Substrate ${SUBSTRATE_VERSION} install complete."
      ;;
    uninstall)
      echo "Removing Agent Substrate control plane (keeping GKE cluster)..."
      (
        cd "${SUBSTRATE_SRC_DIR}"
        go run ./cmd/ate-setup delete ate-system
      )
      echo "Agent Substrate control plane removed."
      ;;
    *)
      echo "Usage: $0 [install|uninstall]" >&2
      exit 1
      ;;
  esac
}

main "$@"
