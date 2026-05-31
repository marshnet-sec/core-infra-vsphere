#!/bin/bash
#===============================================================================
# setup.sh — Environment setup and validation
# Validates prerequisites, sets file permissions, checks SSH keys.
# Run this once before your first deploy, and whenever you add new SSH keys.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

init_log "setup" "env"

log_header "Infrastructure Environment Setup"

# ── vsphere.env — must exist before any deploy ────────────────────────────────
VSPHERE_ENV="${INFRA_ROOT}/vsphere.env"
VSPHERE_EXAMPLE="${INFRA_ROOT}/vsphere.env.example"

if [ ! -f "$VSPHERE_ENV" ]; then
    if [ -f "$VSPHERE_EXAMPLE" ]; then
        cp "$VSPHERE_EXAMPLE" "$VSPHERE_ENV"
        log_warn "vsphere.env was missing — created from vsphere.env.example."
        log_warn "Edit $VSPHERE_ENV with your vSphere connection details, then re-run setup."
        log_warn "Fields to fill in: VSPHERE_SERVER, VSPHERE_USER, VSPHERE_DATACENTER, VSPHERE_DATASTORE, VSPHERE_CLUSTER, VSPHERE_NETWORK"
        exit 1
    else
        log_error "vsphere.env not found and vsphere.env.example is also missing."
        log_error "Create $VSPHERE_ENV. See vsphere.env.example in the repo root for the required fields."
        exit 1
    fi
elif grep -q "your-" "$VSPHERE_ENV" 2>/dev/null; then
    log_warn "vsphere.env still contains placeholder values — edit it before deploying:"
    log_warn "  $VSPHERE_ENV"
else
    log_info "vsphere.env: OK"
fi

# ── infra.env — infrastructure IPs ────────────────────────────────────────────
INFRA_ENV="${INFRA_ROOT}/infra.env"
if [ ! -f "$INFRA_ENV" ]; then
    log_error "infra.env not found at $INFRA_ENV"
    log_error "This file defines infrastructure IPs (TRUENAS_IP, BACKUP_SERVER_IP, etc.)."
    log_error "It should be tracked in git — check if you need to pull latest changes."
    exit 1
else
    log_info "infra.env: OK"
fi

# ── secrets.env — credentials and passwords ──────────────────────────────────
SECRETS_ENV="${INFRA_ROOT}/secrets.env"
SECRETS_EXAMPLE="${INFRA_ROOT}/secrets.env.example"

if [ ! -f "$SECRETS_ENV" ]; then
    if [ -f "$SECRETS_EXAMPLE" ]; then
        cp "$SECRETS_EXAMPLE" "$SECRETS_ENV"
        log_warn "secrets.env was missing — created from secrets.env.example."
        log_warn "Edit $SECRETS_ENV with your real credentials, then re-run setup."
        log_warn "Fields to fill in: MINIO_ROOT_PASSWORD, RESTIC_PASSWORD,"
        log_warn "  plus per-stack credentials as you enable each stack."
        exit 1
    else
        log_error "secrets.env not found and secrets.env.example is also missing."
        log_error "Create $SECRETS_ENV — see secrets.env.example in the repo root."
        exit 1
    fi
else
    # Check for empty required fields
    MISSING_SECRETS=""
    for var in MINIO_ROOT_PASSWORD RESTIC_PASSWORD; do
        val=$(grep "^${var}=" "$SECRETS_ENV" 2>/dev/null | cut -d= -f2-)
        if [ -z "$val" ]; then
            MISSING_SECRETS="${MISSING_SECRETS}  - ${var}\n"
        fi
    done
    if [ -n "$MISSING_SECRETS" ]; then
        log_warn "secrets.env has empty required fields:"
        echo -e "$MISSING_SECRETS"
        log_warn "Edit $SECRETS_ENV before deploying."
    else
        log_info "secrets.env: OK"
    fi
fi

# ── Prerequisites ──────────────────────────────────────────────────────────────
check_prereqs

# Print tool versions
log_info "Terraform: $(terraform version -json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["terraform_version"])' 2>/dev/null || terraform version | head -1)"
log_info "Ansible:   $(ansible-playbook --version | head -1)"
log_info "Python3:   $(python3 --version)"
log_info "jq:        $(jq --version)"

# ── Directory structure ────────────────────────────────────────────────────────
log_info "Ensuring output directories exist..."
for stack in provisioner backup dev gitlab keycloak nextcloud unifi vaultwarden; do
    mkdir -p "${INFRA_ROOT}/outputs/states/${stack}/backups"
done
mkdir -p "${INFRA_ROOT}/outputs/logs"
mkdir -p "${INFRA_ROOT}/outputs/terraform"
log_info "Output directories: OK"

# ── Ansible inventory script ───────────────────────────────────────────────────
INV_SCRIPT="${INFRA_ROOT}/ansible/inventory/ansible_inventory.py"
if [ -f "$INV_SCRIPT" ]; then
    chmod +x "$INV_SCRIPT"
    log_info "ansible_inventory.py: executable"
else
    log_warn "ansible_inventory.py not found at $INV_SCRIPT"
fi

# ── SSH key directory ──────────────────────────────────────────────────────────
SSH_KEY_DIR="${INFRA_ROOT}/ansible/inventory/ssh_keys"
mkdir -p "$SSH_KEY_DIR"
chmod 700 "$SSH_KEY_DIR"
log_info "SSH key directory: $SSH_KEY_DIR (mode 700)"

# ── Offer to copy SSH keys from Packer output if none exist yet ───────────
if [ ! -f "$SSH_KEY_DIR/vsphere_ansible_key" ] && [ ! -f "$SSH_KEY_DIR/vsphere_ansible_key.pub" ]; then
    OUTPUT_SSH_DIR="${INFRA_ROOT}/outputs/ssh_keys"
    LATEST_ID_FILE="${OUTPUT_SSH_DIR}/latest_state_id.txt"

    if [ -f "$LATEST_ID_FILE" ]; then
        LATEST_ID=$(cat "$LATEST_ID_FILE")
        # Find the private key matching the latest state ID
        CANDIDATE_PRIV=$(find "$OUTPUT_SSH_DIR" -maxdepth 1 -name "*-id_${LATEST_ID}" -type f 2>/dev/null | head -1)
        CANDIDATE_PUB="${CANDIDATE_PRIV}.pub"

        if [ -n "$CANDIDATE_PRIV" ] && [ -f "$CANDIDATE_PRIV" ] && [ -f "$CANDIDATE_PUB" ]; then
            log_info "Found SSH keys from Packer output (state: ${LATEST_ID:0:8}...):"
            log_info "  Private: $(basename "$CANDIDATE_PRIV")"
            log_info "  Public:  $(basename "$CANDIDATE_PUB")"
            echo ""
            read -rp "  Copy these keys to ansible/inventory/ssh_keys as vsphere_ansible_key? [y/N] " answer
            if [[ "$answer" =~ ^[Yy]$ ]]; then
                cp "$CANDIDATE_PRIV" "$SSH_KEY_DIR/vsphere_ansible_key"
                cp "$CANDIDATE_PUB"  "$SSH_KEY_DIR/vsphere_ansible_key.pub"
                chmod 600 "$SSH_KEY_DIR/vsphere_ansible_key"
                chmod 644 "$SSH_KEY_DIR/vsphere_ansible_key.pub"
                log_info "SSH keys copied and permissions set."
            else
                log_warn "Skipped — you can copy them manually later."
            fi
        fi
    fi
fi

# Check for actual keys and verify permissions
if check_ssh_keys; then
    log_info "SSH keys: present and permissions verified"
else
    if [ -f "$SSH_KEY_DIR/vsphere_ansible_key" ]; then
        log_error "SSH keys exist but permissions are incorrect — see errors above."
    else
        log_warn "SSH keys not found. To add them:"
        log_warn "  Copy your Ansible private key → $SSH_KEY_DIR/vsphere_ansible_key"
        log_warn "  Copy your Ansible public key  → $SSH_KEY_DIR/vsphere_ansible_key.pub"
        log_warn "  These are generated by: make packer-build PROFILE=debian13"
    fi
fi

# ── Versions summary ───────────────────────────────────────────────────────────
log_header "Pinned Tool Versions (from versions.env)"
VERSIONS_FILE="${INFRA_ROOT}/versions.env"
if [ -f "$VERSIONS_FILE" ]; then
    grep -v '^#' "$VERSIONS_FILE" | grep -v '^$' | while IFS='=' read -r key value; do
        log_info "  ${key}=${value}"
    done
fi

log_header "Infrastructure IPs (from infra.env)"
if [ -f "$INFRA_ENV" ]; then
    grep -v '^#' "$INFRA_ENV" | grep -v '^$' | while IFS='=' read -r key value; do
        log_info "  ${key}=${value}"
    done
fi

log_header "Credentials (from secrets.env)"
if [ -f "$SECRETS_ENV" ]; then
    grep -v '^#' "$SECRETS_ENV" | grep -v '^$' | while IFS='=' read -r key value; do
        if [ -n "$value" ]; then
            log_info "  ${key}=****"
        else
            log_warn "  ${key}=(empty)"
        fi
    done
fi

log_header "Setup Complete"
log_info "You can now run: make plan STACK=dev"
log_info "Or for a full deploy: make deploy STACK=dev"
log_info "Log: $LOG_FILE"
