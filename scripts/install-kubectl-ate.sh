#!/usr/bin/env bash
set -euo pipefail

# Downloads the official kubectl-ate release binary for the current OS/arch,
# verifies its SHA-256 checksum, and installs it into INSTALL_DIR.

SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.1}"
INSTALL_DIR="${INSTALL_DIR:-${HOME}/.local/bin}"

os="$(uname -s | tr '[:upper:]' '[:lower:]')"
arch="$(uname -m)"
case "${arch}" in
  x86_64|amd64) arch="amd64" ;;
  arm64|aarch64) arch="arm64" ;;
  *)
    echo "ERROR: unsupported CPU architecture '${arch}'." >&2
    exit 1
    ;;
esac

case "${os}" in
  darwin|linux) ;;
  *)
    echo "ERROR: unsupported OS '${os}'." >&2
    exit 1
    ;;
esac

asset="kubectl-ate-${os}-${arch}"
base_url="https://github.com/agent-substrate/substrate/releases/download/${SUBSTRATE_VERSION}"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

echo "Downloading ${asset} (${SUBSTRATE_VERSION})..."
curl -fsSL "${base_url}/${asset}" -o "${tmp_dir}/${asset}"
curl -fsSL "${base_url}/${asset}.sha256" -o "${tmp_dir}/${asset}.sha256"

echo "Verifying SHA-256 checksum..."
(
  cd "${tmp_dir}"
  expected="$(awk '{print $1}' "${asset}.sha256")"
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "${asset}" | awk '{print $1}')"
  else
    actual="$(shasum -a 256 "${asset}" | awk '{print $1}')"
  fi
  if [ "${expected}" != "${actual}" ]; then
    echo "ERROR: SHA-256 mismatch for ${asset} (expected ${expected}, got ${actual})." >&2
    exit 1
  fi
)

mkdir -p "${INSTALL_DIR}"
install -m 0755 "${tmp_dir}/${asset}" "${INSTALL_DIR}/kubectl-ate"
echo "Installed ${INSTALL_DIR}/kubectl-ate ($("${INSTALL_DIR}/kubectl-ate" --version 2>/dev/null || echo "${SUBSTRATE_VERSION}"))."

if ! command -v kubectl-ate >/dev/null 2>&1; then
  echo "NOTE: Add '${INSTALL_DIR}' to your PATH to invoke 'kubectl ate'."
fi
