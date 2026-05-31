#!/bin/bash
#===============================================================================
# vault-export-env.sh — Pull secrets from Vault and emit `export FOO=bar`.
#
# Companion to vault-migrate-secrets.sh. The migration script writes secrets
# to canonical Vault paths; THIS script reads them back and prints shell
# `export` statements that match the variable names existing playbooks
# already consume via lookup('env', ...) in group_vars/all/main.yml.
#
# Usage:
#   eval $(make vault-export)         # populate current shell from Vault
#   make ansible STACK=<name>         # playbooks read the same env vars,
#                                       no role refactor required
#
# This is the migration bridge: existing roles do not need to be rewritten
# to use the community.hashi_vault Ansible collection. Once the operator
# is comfortable that Vault is the source of truth, individual roles can
# (optionally) be refactored to direct lookups, and the matching keys can
# be deleted from secrets.env.
#
# Security note: stdout contains plaintext secrets — pipe to eval, do not
# tee to a log. The script never writes to disk.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load addr/token from secrets.env if not already in env.
if [ -z "${VAULT_TOKEN:-}" ] && [ -f "${INFRA_ROOT}/secrets.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${INFRA_ROOT}/secrets.env"
    set +a
fi

VAULT_ADDR="${VAULT_ADDR:-https://vault.int.example.com}"
VAULT_TOKEN="${VAULT_TOKEN:-}"
export VAULT_ADDR VAULT_TOKEN

if [ -z "$VAULT_TOKEN" ]; then
    echo "echo 'ERROR: VAULT_TOKEN is empty — set it in secrets.env or your shell' >&2; false"
    exit 0   # exit 0 so eval still runs the printed echo+false
fi

# Output of THIS script gets eval'd by the caller, so any installer chatter
# would land in their shell as commands. Redirect installer noise to stderr.
if ! command -v vault >/dev/null 2>&1; then
    "${SCRIPT_DIR}/install-vault-cli.sh" >&2
fi

# kv get → JSON → flatten as VAR=value lines under a given prefix
emit() {
    local path="$1"        # e.g. infra/minio
    local prefix="$2"      # e.g. MINIO_
    local data
    data="$(vault kv get -format=json "secret/${path}" 2>/dev/null || true)"
    if [ -z "$data" ] || [ "$(echo "$data" | jq -r '.data.data')" = "null" ]; then
        return 0
    fi
    echo "$data" | jq -r --arg p "$prefix" '
        .data.data | to_entries[] |
        "export \($p + (.key | ascii_upcase))=\(.value | tojson)"
    '
}

# Variable names below MUST match the keys already consumed in
# ansible/inventory/group_vars/all/main.yml — that is the contract that
# lets existing playbooks pick them up via lookup("env", ...).
emit "infra/minio"        "MINIO_ROOT_"
emit "infra/restic"       "RESTIC_"
emit "infra/truenas"      "TRUENAS_API_"   # writes TRUENAS_API_API_KEY — see remap below
emit "infra/cloudflare"   "CLOUDFLARE_"

emit "stacks/monitoring"  "WAZUH_"         # also GRAFANA_/ALERTMANAGER_
emit "stacks/gitlab"      "GITLAB_"
emit "stacks/nextcloud"   "NEXTCLOUD_"
emit "stacks/keycloak"    "KEYCLOAK_"
emit "stacks/vault"       "KEYCLOAK_CLIENT_SECRET_"
emit "stacks/vaultwarden" "VAULTWARDEN_"

# A handful of keys don't fit a single-prefix mapping. Rather than over-
# engineer the loop above, emit fix-ups here so the resulting `export`
# block matches secrets.env one-for-one.
cat <<'EOF'
# ── Fix-ups: split-prefix keys that the loop above can't generate cleanly.
# All values come from the kv get above; this block just renames them.
[ -n "${MINIO_ROOT_ROOT_USER:-}" ] && export MINIO_ROOT_USER="$MINIO_ROOT_ROOT_USER"
[ -n "${MINIO_ROOT_ROOT_PASSWORD:-}" ] && export MINIO_ROOT_PASSWORD="$MINIO_ROOT_ROOT_PASSWORD"
[ -n "${RESTIC_PASSWORD:-}" ] || export RESTIC_PASSWORD="${RESTIC_PASSWORD:-}"
[ -n "${TRUENAS_API_API_KEY:-}" ] && export TRUENAS_API_KEY="$TRUENAS_API_API_KEY"
[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || export CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
EOF
