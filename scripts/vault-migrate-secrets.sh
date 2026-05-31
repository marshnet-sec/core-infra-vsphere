#!/bin/bash
#===============================================================================
# vault-migrate-secrets.sh — Push secrets.env into Vault.
#
# Brownfield helper. Reads every populated key from secrets.env and writes
# it to its canonical Vault path under secret/. Idempotent: running twice
# in a row is a no-op (kv-v2 versions but we overwrite with identical
# values, so version numbers grow but state is unchanged).
#
# Path layout (kv-v2 → secret/data/<path>):
#   secret/infra/minio                  (MINIO_ROOT_USER, MINIO_ROOT_PASSWORD)
#   secret/infra/restic                 (RESTIC_PASSWORD)
#   secret/infra/truenas                (TRUENAS_API_KEY)
#   secret/infra/cloudflare             (CLOUDFLARE_API_TOKEN if set)
#   secret/stacks/monitoring            (WAZUH_*, GRAFANA_ADMIN_PASSWORD,
#                                        ALERTMANAGER_WEBHOOK_URL)
#   secret/stacks/gitlab                (GITLAB_ROOT_PASSWORD)
#   secret/stacks/nextcloud             (NEXTCLOUD_*)
#   secret/stacks/keycloak              (KEYCLOAK_DB_*, KEYCLOAK_ADMIN_*,
#                                        KEYCLOAK_CLIENT_SECRET_*)
#   secret/stacks/vault                 (KEYCLOAK_CLIENT_SECRET_VAULT)
#
# Auth: requires VAULT_ADDR + VAULT_TOKEN in the calling shell (or in
# secrets.env). On a freshly-initialised Vault the simplest path is to
# use the root token from /etc/vault.d/init.json on the Vault VM:
#   VAULT_TOKEN=$(ssh debian@<VAULT_IP> "sudo jq -r .root_token /etc/vault.d/init.json")
# After migration, mint an infra-readonly token for VAULT_TOKEN in
# secrets.env: `make vault-token ROLE=infra-readonly`
#
# IMPORTANT: this script does NOT delete or rotate any value. The
# legacy plaintext secrets.env is left untouched — operator decides
# when to remove individual keys (typically after `make vault-export`
# is sourced into a shell session and `make ansible STACK=<x>` succeeds
# without falling back to the env vars).
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

# Source secrets.env if it exists so a bare `make vault-migrate` works.
if [ -f "${INFRA_ROOT}/secrets.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${INFRA_ROOT}/secrets.env"
    set +a
fi
if [ -f "${INFRA_ROOT}/infra.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${INFRA_ROOT}/infra.env"
    set +a
fi

VAULT_ADDR="${VAULT_ADDR:-https://vault.int.example.com}"
VAULT_TOKEN="${VAULT_TOKEN:-}"
export VAULT_ADDR VAULT_TOKEN

if [ -z "$VAULT_TOKEN" ]; then
    log_error "VAULT_TOKEN is empty. Set it in secrets.env or your shell."
    log_error "First-time migration uses the root token from /etc/vault.d/init.json on the Vault VM."
    log_error "Mint a long-lived infra-admin token first:"
    log_error "  ssh debian@\${VAULT_SERVER_IP} \"sudo jq -r .root_token /etc/vault.d/init.json\""
    exit 1
fi

if ! command -v vault >/dev/null 2>&1; then
    log_warn "vault CLI not found locally — installing from HashiCorp releases..."
    "${SCRIPT_DIR}/install-vault-cli.sh"
fi

# Sanity: token must reach the API
if ! vault token lookup >/dev/null 2>&1; then
    log_error "VAULT_TOKEN failed to authenticate at ${VAULT_ADDR}."
    log_error "Check token validity (`vault token lookup`) and VAULT_ADDR."
    exit 1
fi

# ── Helper: write a kv-v2 entry only if at least one value is non-empty ─────
write_kv() {
    local path="$1"; shift
    # Remaining args are key=value pairs (skip empty values).
    local -a kv=()
    for pair in "$@"; do
        local k="${pair%%=*}"
        local v="${pair#*=}"
        if [ -n "$v" ]; then
            kv+=("$k=$v")
        fi
    done
    if [ "${#kv[@]}" -eq 0 ]; then
        log_warn "Skip ${path}: every value is empty in secrets.env"
        return 0
    fi
    log_info "Writing secret/${path} (${#kv[@]} keys)"
    vault kv put "secret/${path}" "${kv[@]}" >/dev/null
}

log_header "Migrating secrets.env → Vault at ${VAULT_ADDR}"

# ── Infra-shared ──────────────────────────────────────────────────────────────
write_kv "infra/minio" \
    "root_user=${MINIO_ROOT_USER:-}" \
    "root_password=${MINIO_ROOT_PASSWORD:-}"

write_kv "infra/restic" \
    "password=${RESTIC_PASSWORD:-}"

write_kv "infra/truenas" \
    "api_key=${TRUENAS_API_KEY:-}"

# Optional — Cloudflare DNS-01 token used only by the provisioner role.
if [ -n "${CLOUDFLARE_API_TOKEN:-}" ]; then
    write_kv "infra/cloudflare" "api_token=${CLOUDFLARE_API_TOKEN}"
fi

# ── Per-stack ─────────────────────────────────────────────────────────────────
write_kv "stacks/monitoring" \
    "wazuh_api_password=${WAZUH_API_PASSWORD:-}" \
    "wazuh_indexer_password=${WAZUH_INDEXER_PASSWORD:-}" \
    "grafana_admin_password=${GRAFANA_ADMIN_PASSWORD:-}" \
    "alertmanager_webhook_url=${ALERTMANAGER_WEBHOOK_URL:-}"

write_kv "stacks/gitlab" \
    "root_password=${GITLAB_ROOT_PASSWORD:-}"

write_kv "stacks/nextcloud" \
    "admin_user=${NEXTCLOUD_ADMIN_USER:-}" \
    "admin_password=${NEXTCLOUD_ADMIN_PASSWORD:-}" \
    "db_password=${NEXTCLOUD_DB_PASSWORD:-}"

write_kv "stacks/keycloak" \
    "admin_user=${KEYCLOAK_ADMIN_USER:-}" \
    "admin_password=${KEYCLOAK_ADMIN_PASSWORD:-}" \
    "db_password=${KEYCLOAK_DB_PASSWORD:-}" \
    "client_secret_gitlab=${KEYCLOAK_CLIENT_SECRET_GITLAB:-}" \
    "client_secret_nextcloud=${KEYCLOAK_CLIENT_SECRET_NEXTCLOUD:-}" \
    "client_secret_grafana=${KEYCLOAK_CLIENT_SECRET_GRAFANA:-}" \
    "client_secret_minio=${KEYCLOAK_CLIENT_SECRET_MINIO:-}" \
    "client_secret_oauth2_proxy_prometheus=${KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_PROMETHEUS:-}" \
    "client_secret_oauth2_proxy_alertmanager=${KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_ALERTMANAGER:-}" \
    "client_secret_oauth2_proxy_minio=${KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_MINIO:-}" \
    "client_secret_vaultwarden=${KEYCLOAK_CLIENT_SECRET_VAULTWARDEN:-}"

write_kv "stacks/vault" \
    "client_secret_vault=${KEYCLOAK_CLIENT_SECRET_VAULT:-}"

write_kv "stacks/vaultwarden" \
    "admin_token=${VAULTWARDEN_ADMIN_TOKEN:-}" \
    "smtp_host=${VAULTWARDEN_SMTP_HOST:-}" \
    "smtp_username=${VAULTWARDEN_SMTP_USERNAME:-}" \
    "smtp_password=${VAULTWARDEN_SMTP_PASSWORD:-}" \
    "push_installation_id=${VAULTWARDEN_PUSH_INSTALLATION_ID:-}" \
    "push_installation_key=${VAULTWARDEN_PUSH_INSTALLATION_KEY:-}"

log_header "Migration complete"
log_info "Verify with: vault kv list secret/stacks  &&  vault kv list secret/infra"
log_info "Test consumer flow:"
log_info "  eval \$(make vault-export)         # populate env from Vault"
log_info "  make ansible STACK=dev            # re-run any stack — should succeed"
log_info "Once stable, you can blank entries in secrets.env and rely on Vault."
