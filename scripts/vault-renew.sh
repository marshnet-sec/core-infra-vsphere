#!/bin/bash
#===============================================================================
# vault-renew.sh — Renew the VAULT_TOKEN in secrets.env.
#
# Vault tokens are renewable up to their explicit_max_ttl. This script:
#   1. Reads VAULT_TOKEN from secrets.env (or current shell).
#   2. Calls `vault token renew` to extend its TTL.
#   3. Prints the new TTL + max remaining time so the operator knows when
#      the next renew (or rotate) is due.
#
# Idempotent: running twice in a row is fine — Vault either grants more
# TTL (if there's headroom against max_ttl) or returns the current TTL.
#
# Use cases:
#   - Manual `make vault-renew` before any longer-running task.
#   - Cron/systemd timer for unattended renewal (see "Cron" below).
#
# Note: this only extends the token's TTL. Once `creation_ttl` *is*
# `explicit_max_ttl`, no further renewal is possible — at that point you
# must mint a fresh token via `make vault-token` AND paste the new value
# into secrets.env. For long-lived unattended use, prefer AppRole login
# (see Future Work §4 — wired up properly when GitLab CI runners land).
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

# Source secrets.env if VAULT_TOKEN isn't already in env. Also source it
# unconditionally if we plan to write back (we do — see step 3).
if [ -f "${INFRA_ROOT}/secrets.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${INFRA_ROOT}/secrets.env"
    set +a
fi

VAULT_ADDR="${VAULT_ADDR:-https://vault.int.example.com}"
VAULT_TOKEN="${VAULT_TOKEN:-}"
export VAULT_ADDR VAULT_TOKEN

if [ -z "$VAULT_TOKEN" ]; then
    log_error "VAULT_TOKEN is empty in secrets.env (and current shell)."
    log_error "Mint one with: make vault-token ROLE=infra-readonly"
    exit 1
fi

if ! command -v vault >/dev/null 2>&1; then
    log_warn "vault CLI not found — installing..."
    "${SCRIPT_DIR}/install-vault-cli.sh"
fi

# ── Renew ─────────────────────────────────────────────────────────────────────
log_info "Renewing VAULT_TOKEN at ${VAULT_ADDR}..."
RESPONSE="$(vault token renew -format=json)" || {
    log_error "Renewal failed. Most likely causes:"
    log_error "  - Token already hit explicit_max_ttl → mint a fresh one:"
    log_error "      make vault-token ROLE=infra-readonly"
    log_error "  - Token revoked → check Vault audit log."
    exit 1
}

NEW_TTL="$(echo "$RESPONSE" | jq -r '.auth.lease_duration')"
RENEWABLE="$(echo "$RESPONSE" | jq -r '.auth.renewable')"

# Convert seconds → human-friendly. 86400=day, 3600=hour.
fmt_ttl() {
    local s="$1"
    if   [ "$s" -ge 86400 ]; then printf '%d days (%d h)' "$((s / 86400))" "$((s / 3600))"
    elif [ "$s" -ge 3600 ];  then printf '%d hours' "$((s / 3600))"
    else                          printf '%d minutes' "$((s / 60))"
    fi
}

log_info "Renewed. New TTL: $(fmt_ttl "$NEW_TTL"). Renewable: ${RENEWABLE}"

# Look up the token to report explicit_max_ttl headroom (the renew API
# doesn't return creation_ttl directly).
LOOKUP="$(vault token lookup -format=json)"
EXPIRE_TIME="$(echo "$LOOKUP" | jq -r '.data.expire_time')"
EXPLICIT_MAX="$(echo "$LOOKUP" | jq -r '.data.explicit_max_ttl // 0')"

log_info "Expires at: ${EXPIRE_TIME}"
if [ "$EXPLICIT_MAX" != "0" ]; then
    log_info "explicit_max_ttl: $(fmt_ttl "$EXPLICIT_MAX") — once reached, mint a new token."
fi
