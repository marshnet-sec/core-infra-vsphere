#!/bin/bash
#===============================================================================
# install-vault-cli.sh — Install the HashiCorp Vault CLI locally.
#
# Used by vault-migrate-secrets.sh and vault-export-env.sh when the binary
# isn't on PATH. Pins to VAULT_VERSION from versions.env (exported by the
# Makefile) so the operator's CLI matches the deployed server.
#
# Idempotent: re-running on a host that already has the right version is
# a no-op. Different version installed? Replaced.
#
# Falls back to apt-based installation via the HashiCorp APT repo for
# automatic future upgrades — only used if --apt is passed.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Pull VAULT_VERSION from versions.env if not already exported. (The
# Makefile exports it for `make vault-migrate`; this lets the script be
# run standalone too.)
if [ -z "${VAULT_VERSION:-}" ] && [ -f "${INFRA_ROOT}/versions.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${INFRA_ROOT}/versions.env"
    set +a
fi

VAULT_VERSION="${VAULT_VERSION:-1.18.3}"
INSTALL_DIR="/usr/local/bin"

# ── Already installed at the right version? Done. ────────────────────────────
if command -v vault >/dev/null 2>&1; then
    INSTALLED_VERSION="$(vault version 2>/dev/null | head -n1 | awk '{print $2}' | tr -d 'v')"
    if [ "$INSTALLED_VERSION" = "$VAULT_VERSION" ]; then
        echo "vault CLI ${VAULT_VERSION} already installed at $(command -v vault)"
        exit 0
    fi
    echo "vault CLI ${INSTALLED_VERSION} installed; replacing with pinned ${VAULT_VERSION}"
fi

# ── Architecture detection ────────────────────────────────────────────────────
# HashiCorp release archive names: vault_<ver>_<os>_<arch>.zip
case "$(uname -m)" in
    x86_64)  ARCH=amd64  ;;
    aarch64) ARCH=arm64  ;;
    armv7l)  ARCH=arm    ;;
    *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

OS=linux  # we don't run this on macOS in this repo
TARBALL="vault_${VAULT_VERSION}_${OS}_${ARCH}.zip"
URL="https://releases.hashicorp.com/vault/${VAULT_VERSION}/${TARBALL}"

# ── Download + install ────────────────────────────────────────────────────────
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "Downloading ${URL}..."
curl -fsSL -o "${TMPDIR}/${TARBALL}" "$URL"

# unzip is part of the common_packages list on every VM (group_vars/all),
# but install on demand for fresh hosts (e.g. a workstation running this
# directly).
if ! command -v unzip >/dev/null 2>&1; then
    echo "Installing unzip..."
    sudo apt-get update -qq
    sudo apt-get install -y -qq unzip
fi

unzip -q -o "${TMPDIR}/${TARBALL}" -d "$TMPDIR"
sudo install -m 0755 "${TMPDIR}/vault" "${INSTALL_DIR}/vault"

echo "Installed: $(${INSTALL_DIR}/vault version)"
