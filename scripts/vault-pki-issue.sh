#!/bin/bash
#===============================================================================
# vault-pki-issue.sh — Mint a leaf cert from Vault PKI for a given hostname.
#
# Outputs cert.pem / key.pem / chain.pem under outputs/pki/<hostname>/. The
# hostname must match a domain in vault_pki_allowed_domains (default:
# *.int.example.com and *.svc.example.com).
#
# Auth: same shape as vault-token.sh — pulls the root token from
# /etc/vault.d/init.json on the Vault VM over SSH and uses it for the
# single API call. The root token never lands on the local filesystem.
#
# Idempotent: re-running for the same hostname overwrites the previous
# cert (this is intentional — leaves are short-lived; the workflow is
# "re-issue, redistribute" rather than "renew in place").
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

HOSTNAME=""
TTL="168h"   # 7 days — matches vault_pki_default_leaf_ttl
ROLE="internal"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --hostname) HOSTNAME="$2"; shift 2 ;;
        --ttl)      TTL="$2";      shift 2 ;;
        --role)     ROLE="$2";     shift 2 ;;
        -h|--help)
            cat <<EOF
Usage: $0 --hostname <fqdn> [--ttl 168h] [--role internal]

Mint a leaf cert from Vault PKI for the given hostname. Output goes to
  outputs/pki/<hostname>/{cert,key,chain}.pem

Examples:
  $0 --hostname app.svc.example.com
  $0 --hostname loki.int.example.com --ttl 720h
EOF
            exit 0
            ;;
        *) log_error "Unknown argument: $1"; exit 2 ;;
    esac
done

if [ -z "$HOSTNAME" ]; then
    log_error "--hostname is required (e.g. app.int.example.com)"
    exit 2
fi

VAULT_INVENTORY="${INFRA_ROOT}/outputs/terraform/vault.json"
SSH_KEY="${INFRA_ROOT}/ansible/inventory/ssh_keys/vsphere_ansible_key"

if [ -f "$VAULT_INVENTORY" ]; then
    VAULT_IP="$(jq -r '.vm.hosts | to_entries[0].value.ansible_host' "$VAULT_INVENTORY" 2>/dev/null || true)"
fi
VAULT_IP="${VAULT_IP:-${VAULT_SERVER_IP:-10.10.40.65}}"

OUT_DIR="${INFRA_ROOT}/outputs/pki/${HOSTNAME}"
mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

log_info "Minting cert for ${HOSTNAME} (role=${ROLE}, ttl=${TTL}) via ${VAULT_IP}"

# Single SSH round-trip: read root token, issue cert, return JSON. We
# parse on the local side to keep the SSH command minimal.
RESPONSE="$(ssh -i "$SSH_KEY" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    debian@"$VAULT_IP" "
        set -e
        ROOT=\$(sudo jq -r .root_token /etc/vault.d/init.json)
        VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=\$ROOT \
            vault write -format=json pki_int/issue/${ROLE} \
                common_name=${HOSTNAME} \
                alt_names=${HOSTNAME} \
                ttl=${TTL}
    ")"

if [ -z "$RESPONSE" ]; then
    log_error "Empty response from Vault. Is PKI bootstrapped? See docs/runbooks/vault-pki.md."
    exit 1
fi

# Extract PEM blobs. `ca_chain` is an array — concat with newlines for the
# canonical chain.pem layout (intermediate first, root last).
echo "$RESPONSE" | jq -r .data.certificate          > "${OUT_DIR}/cert.pem"
echo "$RESPONSE" | jq -r .data.private_key          > "${OUT_DIR}/key.pem"
echo "$RESPONSE" | jq -r '.data.ca_chain | join("\n")' > "${OUT_DIR}/chain.pem"

chmod 600 "${OUT_DIR}/key.pem"
chmod 644 "${OUT_DIR}/cert.pem" "${OUT_DIR}/chain.pem"

log_info "Cert written to: ${OUT_DIR}/"
log_info "  cert.pem   — leaf certificate"
log_info "  key.pem    — private key (chmod 600)"
log_info "  chain.pem  — intermediate + root chain"
log_info ""
log_info "Expires: $(openssl x509 -in "${OUT_DIR}/cert.pem" -noout -enddate | cut -d= -f2)"
