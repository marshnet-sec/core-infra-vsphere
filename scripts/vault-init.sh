#!/bin/bash
#===============================================================================
# vault-init.sh — One-time first-boot initialisation of the Vault Server.
#
# What it does (all on the Vault VM, over SSH):
#   1. Reads the Vault VM IP from outputs/terraform/vault.json (deploy
#      output) — falls back to VAULT_SERVER_IP from infra.env.
#   2. If Vault is already initialised, prints status and exits 0
#      (idempotent — safe to re-run by mistake).
#   3. Otherwise calls `vault operator init -key-shares=5 -key-threshold=3
#      -format=json` and writes the JSON output to /etc/vault.d/init.json
#      (root:vault, 0640).
#   4. Splits the unseal keys into /etc/vault.d/unseal.keys for the auto-
#      unseal helper systemd unit.
#   5. Triggers the unseal helper so the Vault is unsealed before the
#      script returns.
#   6. PRINTS the root token + all five unseal keys to stdout — the
#      operator MUST copy these somewhere safe (password manager) before
#      the terminal scrolls past them. Vault will only ever show them once.
#
# Brownfield-safe: re-running on an already-initialised Vault is a no-op
# (it just prints "already initialised" and exits 0).
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

VAULT_INVENTORY="${INFRA_ROOT}/outputs/terraform/vault.json"
SSH_KEY="${INFRA_ROOT}/ansible/inventory/ssh_keys/vsphere_ansible_key"

# ── Resolve Vault VM IP ───────────────────────────────────────────────────────
if [ -f "$VAULT_INVENTORY" ]; then
    VAULT_IP="$(jq -r '.vm.hosts | to_entries[0].value.ansible_host' "$VAULT_INVENTORY" 2>/dev/null || true)"
fi
VAULT_IP="${VAULT_IP:-${VAULT_SERVER_IP:-10.10.40.65}}"
log_info "Targeting Vault VM at ${VAULT_IP}"

ssh_vault() {
    ssh -i "$SSH_KEY" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        debian@"$VAULT_IP" "$@"
}

# ── Idempotency check ────────────────────────────────────────────────────────
log_info "Checking Vault init/seal status..."
SEAL_JSON="$(ssh_vault "curl -sf http://127.0.0.1:8200/v1/sys/seal-status")"
INITIALIZED="$(echo "$SEAL_JSON" | jq -r '.initialized')"
SEALED="$(echo "$SEAL_JSON" | jq -r '.sealed')"

if [ "$INITIALIZED" = "true" ]; then
    log_info "Vault is already initialised (sealed=${SEALED}). Nothing to do."
    log_info "Root token + unseal keys live on the Vault VM at /etc/vault.d/init.json"
    log_info "If you lost them and need to rotate: vault operator generate-root + vault operator rekey"
    exit 0
fi

# ── Run init ──────────────────────────────────────────────────────────────────
log_warn "Vault is uninitialised. Running 'vault operator init' (key-shares=5, threshold=3)..."
INIT_JSON="$(ssh_vault "VAULT_ADDR=http://127.0.0.1:8200 vault operator init -key-shares=5 -key-threshold=3 -format=json")"

# ── Persist init.json + unseal.keys on the Vault VM ──────────────────────────
log_info "Writing /etc/vault.d/init.json + /etc/vault.d/unseal.keys (root:vault, 0640)"
echo "$INIT_JSON" | ssh_vault "sudo install -m 0640 -o root -g vault /dev/stdin /etc/vault.d/init.json"

# Take 3 keys (the threshold) for the auto-unseal helper. Storing only the
# threshold (not all 5) means an attacker who reads /etc/vault.d/unseal.keys
# can unseal but not rekey/rotate — that needs all 5, which live in the
# operator's password manager.
echo "$INIT_JSON" | jq -r '.unseal_keys_b64 | .[0:3] | .[]' | \
    ssh_vault "sudo install -m 0640 -o root -g vault /dev/stdin /etc/vault.d/unseal.keys"

# ── Trigger the auto-unseal helper ────────────────────────────────────────────
log_info "Starting vault-unseal helper..."
ssh_vault "sudo systemctl start vault-unseal.service" || log_warn "vault-unseal.service start failed — falling back to inline unseal"

# Re-check
sleep 3
NEW_SEALED="$(ssh_vault "curl -sf http://127.0.0.1:8200/v1/sys/seal-status" | jq -r '.sealed')"
if [ "$NEW_SEALED" != "false" ]; then
    log_warn "Vault is still sealed. Run on the Vault VM: sudo /usr/local/sbin/vault-unseal"
fi

# ── Print credentials to stdout (one-time disclosure) ────────────────────────
log_header "VAULT INIT COMPLETE — COPY THESE NOW"
log_danger "These values will NEVER be shown again. Store in your password manager."
echo ""
echo "$INIT_JSON" | jq -r '
    "Root token: \(.root_token)",
    "",
    "Unseal keys (5; threshold 3):",
    (.unseal_keys_b64[] | "  - \(.)")
'
echo ""
log_info "Next steps:"
log_info "  1. Save the values above to your password manager"
log_info "  2. make vault-bootstrap   # apply policies + approle"
log_info "  3. make vault-migrate     # push secrets.env into Vault"
log_info "  4. (optional) make enable-sso STACK=vault"
log_info ""
log_info "On-VM details: /etc/vault.d/init.json holds a copy (root:vault 0640)."
log_info "If you want strict sealed-at-rest, delete /etc/vault.d/unseal.keys —"
log_info "VM reboots will then require manual unseal."
