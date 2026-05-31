#!/bin/bash
#===============================================================================
# vault-token.sh — Mint a short-lived token for VAULT_TOKEN in secrets.env.
#
# Uses the AppRole auth method enabled by the bootstrap. Defaults to the
# 'infra-readonly' role (1 h TTL, 4 h max). Pass --role infra-admin for a
# write-capable token (used by the migration script).
#
# Auth: this script needs an existing token to call the AppRole login
# endpoint. It uses the root token from /etc/vault.d/init.json on the
# Vault VM (over SSH). For day-to-day operation prefer the OIDC UI flow
# or running this command on the Vault VM itself.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

ROLE="infra-readonly"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --role) ROLE="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--role infra-readonly|infra-admin]
EOF
            exit 0
            ;;
        *) log_error "Unknown argument: $1"; exit 2 ;;
    esac
done

VAULT_INVENTORY="${INFRA_ROOT}/outputs/terraform/vault.json"
SSH_KEY="${INFRA_ROOT}/ansible/inventory/ssh_keys/vsphere_ansible_key"

if [ -f "$VAULT_INVENTORY" ]; then
    VAULT_IP="$(jq -r '.vm.hosts | to_entries[0].value.ansible_host' "$VAULT_INVENTORY" 2>/dev/null || true)"
fi
VAULT_IP="${VAULT_IP:-${VAULT_SERVER_IP:-10.10.40.65}}"

# Read the root token, mint a token for the requested role + TTL.
# Done in a single SSH call so the root token never lands on the local FS.
TOKEN="$(ssh -i "$SSH_KEY" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    debian@"$VAULT_IP" "
        set -e
        ROOT=\$(sudo jq -r .root_token /etc/vault.d/init.json)
        VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=\$ROOT \
            vault token create -policy=${ROLE} -ttl=4h -format=json | jq -r .auth.client_token
    ")"

if [ -z "$TOKEN" ] || [ "$TOKEN" = "null" ]; then
    log_error "Failed to mint token. Is Vault unsealed and bootstrap complete?"
    exit 1
fi

# Print to stdout so callers can capture (`TOKEN=$(make vault-token)`).
# Also print a paste-ready line for secrets.env to stderr (so it doesn't
# pollute capture-stdout flows).
echo "$TOKEN"
log_info "Add to secrets.env:" 1>&2
log_info "  VAULT_TOKEN=$TOKEN" 1>&2
log_info "Token TTL: 4 h. Re-mint with: make vault-token ROLE=${ROLE}" 1>&2
