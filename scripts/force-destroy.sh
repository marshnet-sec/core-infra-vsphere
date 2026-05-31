#!/bin/bash
#===============================================================================
# force-destroy.sh — Nuke a stack AND its external artifacts.
#
# Standard 'destroy' only removes the VM + local Terraform state. This command
# additionally wipes everything the stack left behind in other systems:
#   - Wazuh agent registration on Monitoring-Server
#   - MinIO bucket (Restic snapshots) on Backup-Server        [opt-in]
#   - Rclone NFS mirror on TrueNAS                             [opt-in]
#   - Remote Terraform state copy in MinIO                     [opt-in]
#   - Caddy certificates on Provisioner
#   - Local Terraform state + dynamic inventory JSON
#   - SSH known_hosts entries for the stack IPs
#
# See README ("Force destroy") for the full artifact map per stack.
#
# Usage:
#   force-destroy.sh --stack <stack> [--env <env>] [options]
#
# Options (additive; default is the conservative cleanup set):
#   --wipe-backups       Also purge the MinIO bucket + rclone NFS mirror
#   --wipe-remote-state  Also delete the remote Terraform state copy
#   --keep-vm            Skip the Terraform destroy step (clean artifacts only)
#   --yes                Skip interactive confirmation (non-interactive runs)
#
# Example:
#   ./force-destroy.sh --stack dev --wipe-backups
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/terraform.sh"
source "${SCRIPT_DIR}/lib/ansible.sh"
source "${SCRIPT_DIR}/lib/cleanup.sh"

# ── Argument parsing ───────────────────────────────────────────────────────────
STACK=""
ENV="production"
WIPE_BACKUPS=false
WIPE_REMOTE_STATE=false
KEEP_VM=false
ASSUME_YES=false

usage() {
    cat <<EOF
Usage: $0 --stack <stack> [--env <env>] [options]

Purges a stack and all of its external artifacts. Runs the standard Terraform
destroy, then chases down:
  - Wazuh agent on the Monitoring-Server
  - Caddy certs for this stack's subdomains on the Provisioner
  - Local Terraform state, workspace, dynamic inventory
  - SSH known_hosts entries

Options:
  --stack <name>       Stack to force-destroy (required)
  --env <env>          Environment (default: production)
  --wipe-backups       Also purge MinIO bucket 'stack-<name>' AND the rclone
                       NFS mirror on TrueNAS. Destroys Restic snapshots.
  --wipe-remote-state  Also delete the remote Terraform state copy from the
                       'terraform-states' MinIO bucket.
  --keep-vm            Skip 'terraform destroy' — only scrub external artifacts.
                       Useful when the VM is already gone but artifacts remain.
  --yes                Skip interactive confirmation prompts.
  -h, --help           Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stack)              STACK="$2";        shift 2 ;;
        --env)                ENV="$2";          shift 2 ;;
        --wipe-backups)       WIPE_BACKUPS=true; shift   ;;
        --wipe-remote-state)  WIPE_REMOTE_STATE=true; shift ;;
        --keep-vm)            KEEP_VM=true;      shift   ;;
        --yes)                ASSUME_YES=true;   shift   ;;
        -h|--help)            usage; exit 0             ;;
        *) log_error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

if [ -z "$STACK" ]; then
    log_error "--stack is required."
    usage
    exit 1
fi

if [ "$STACK" = "all" ]; then
    log_error "--stack all is not supported. Destroy stacks individually."
    exit 1
fi

validate_stack "$STACK" "false" "true"
assert_not_self_destruct "$STACK"

init_log "force-destroy" "$STACK"

# Load IPs + credentials for artifact cleanup. secrets.env is optional; if
# absent we warn and skip the cleanups that need it.
# shellcheck disable=SC1090,SC1091
[ -f "${INFRA_ROOT}/infra.env" ]    && source "${INFRA_ROOT}/infra.env"
# shellcheck disable=SC1090,SC1091
[ -f "${INFRA_ROOT}/secrets.env" ]  && source "${INFRA_ROOT}/secrets.env"

# Provisioner IP isn't in infra.env — derive from tfvars.
PROVISIONER_SERVER_IP="${PROVISIONER_SERVER_IP:-10.10.40.5}"

# ── Capture target IPs + VM names BEFORE we destroy the VM ────────────────────
TARGET_IPS=()
TARGET_VM_NAMES=()
if ips=$(stack_ips "$STACK" 2>/dev/null); then
    while IFS= read -r ip; do [ -n "$ip" ] && TARGET_IPS+=("$ip"); done <<<"$ips"
fi
if names=$(stack_vm_names "$STACK" 2>/dev/null); then
    while IFS= read -r n; do [ -n "$n" ] && TARGET_VM_NAMES+=("$n"); done <<<"$names"
fi

# Stack-specific extras. Caddy route subdomains for the stack being destroyed,
# so Caddy certs can be purged on the Provisioner. Domains are hard-coded here
# to keep this script self-contained; cross-check with
# ansible/inventory/group_vars/stack_provisioner/main.yml:caddy_services if
# you add a new stack or change the base domain.
CADDY_BASE_DOMAIN="${CLOUDFLARE_DOMAIN:-int.example.com}"
declare -a CADDY_DOMAINS=()
case "$STACK" in
    unifi)      CADDY_DOMAINS=( "unifi.${CADDY_BASE_DOMAIN}" ) ;;
    gitlab)     CADDY_DOMAINS=( "gitlab.${CADDY_BASE_DOMAIN}" ) ;;
    nextcloud)  CADDY_DOMAINS=( "nextcloud.${CADDY_BASE_DOMAIN}" ) ;;
    vaultwarden) CADDY_DOMAINS=( "vaultwarden.${CADDY_BASE_DOMAIN}" ) ;;
    backup)     CADDY_DOMAINS=( "minio.${CADDY_BASE_DOMAIN}" ) ;;
    monitoring) CADDY_DOMAINS=(
                    "grafana.${CADDY_BASE_DOMAIN}"
                    "prometheus.${CADDY_BASE_DOMAIN}"
                    "alertmanager.${CADDY_BASE_DOMAIN}"
                    "wazuh.${CADDY_BASE_DOMAIN}"
                ) ;;
esac

# ── Pre-flight summary ────────────────────────────────────────────────────────
log_header "FORCE DESTROY: ${STACK} (env=${ENV})"
log_danger "This will run in order:"

if ! $KEEP_VM; then
    echo "    1. terraform destroy              → vSphere VM(s) removed"
else
    echo "    1. (skipped — --keep-vm)          → Terraform destroy NOT run"
fi
echo "    2. Wazuh agent de-registration    → Monitoring-Server API call"
echo "    3. Caddy cert cleanup             → Provisioner (${#CADDY_DOMAINS[@]} domain(s))"
echo "    4. Local Terraform state          → outputs/states/${STACK}/"
echo "    5. SSH known_hosts purge          → ${#TARGET_IPS[@]} IP(s)"

$WIPE_BACKUPS      && echo "    6. MinIO bucket stack-${STACK}    → Restic snapshots DELETED"
$WIPE_BACKUPS      && echo "    7. Rclone NFS mirror              → TrueNAS copy DELETED"
$WIPE_REMOTE_STATE && echo "    8. Remote Terraform state copy    → MinIO terraform-states/"

case "$STACK" in
    backup)
        echo ""
        log_danger "⚠  Destroying 'backup' will take down MinIO — other stacks' Restic repos"
        log_danger "    become unreachable until you redeploy. Their next backup run will fail."
        ;;
    monitoring)
        echo ""
        log_danger "⚠  Destroying 'monitoring' takes down Wazuh + Prometheus + Grafana."
        log_danger "    Other VMs' Wazuh agents will buffer events to disk until it returns."
        ;;
esac

echo ""
log_info "Targets discovered from outputs/terraform/${STACK}.json:"
if [ "${#TARGET_VM_NAMES[@]}" -eq 0 ]; then
    log_warn "  (no inventory file — VM may already be gone)"
else
    for i in "${!TARGET_VM_NAMES[@]}"; do
        echo "    - ${TARGET_VM_NAMES[$i]} (${TARGET_IPS[$i]:-unknown-ip})"
    done
fi
echo ""

# ── Confirmation ──────────────────────────────────────────────────────────────
if ! $ASSUME_YES; then
    read -rp "  Type the stack name '${STACK}' to confirm: " typed
    [ "$typed" != "$STACK" ] && { log_info "Cancelled (stack name mismatch)."; exit 0; }

    read -rp "  Type 'DESTROY' to proceed: " typed
    [ "$typed" != "DESTROY" ] && { log_info "Cancelled."; exit 0; }

    case "$STACK" in
        backup|monitoring|provisioner)
            read -rp "  Type the stack name '${STACK}' ONCE MORE (critical stack): " typed
            [ "$typed" != "$STACK" ] && { log_info "Cancelled."; exit 0; }
            ;;
    esac
fi

trap cleanup_vsphere_password EXIT

# ── 1. Terraform destroy ─────────────────────────────────────────────────────
# Gracefully handle two recoverable states:
#   - .terraform cache missing → run 'terraform init' first
#   - workspace missing        → VM already gone / never deployed; skip destroy
#                                and fall through to artifact cleanup.
if ! $KEEP_VM; then
    log_header "Step 1/N — Terraform destroy"
    STACK_DIR="${INFRA_ROOT}/terraform/stacks/${STACK}"

    if [ ! -d "${STACK_DIR}/.terraform" ]; then
        log_info "Terraform not initialised — running 'terraform init'..."
        tf_init "$STACK"
    fi

    # Check workspace existence silently (tf_workspace_verify logs an error we
    # don't want here — we treat a missing workspace as "nothing to destroy").
    if terraform -chdir="$STACK_DIR" workspace list 2>/dev/null \
        | grep -qE "^\*?\s+${ENV}$"; then
        check_prereqs
        prompt_vsphere_password
        backup_state "$STACK"
        terraform -chdir="$STACK_DIR" workspace select "$ENV" >/dev/null
        tf_destroy "$STACK" "$ENV" \
            || log_warn "Terraform destroy returned non-zero — continuing with artifact cleanup."
        remove_inventory "$STACK"
    else
        log_info "No Terraform workspace '${ENV}' for '${STACK}' — VM already gone."
        log_info "Skipping 'terraform destroy'; will still scrub external artifacts."
        remove_inventory "$STACK"
    fi

    rm -rf "${STACK_DIR}/.terraform" "${STACK_DIR}/.terraform.lock.hcl"
else
    log_header "Step 1/N — Terraform destroy (SKIPPED — --keep-vm)"
fi

# ── 2. Wazuh agent removal ───────────────────────────────────────────────────
log_header "Step 2/N — Wazuh agent de-registration"
if [ "${#TARGET_VM_NAMES[@]}" -eq 0 ]; then
    log_info "No VM names recorded — skipping Wazuh cleanup."
else
    for vm in "${TARGET_VM_NAMES[@]}"; do
        cleanup_wazuh_agent "$vm"
    done
fi

# ── 3. Caddy cert cleanup ────────────────────────────────────────────────────
log_header "Step 3/N — Caddy cert cleanup on Provisioner"
if [ "${#CADDY_DOMAINS[@]}" -eq 0 ]; then
    log_info "No Caddy routes registered for stack '${STACK}' — nothing to clean."
else
    cleanup_caddy_certs "${CADDY_DOMAINS[@]}"
fi

# ── 4. Local Terraform state + inventory ─────────────────────────────────────
log_header "Step 4/N — Local state + inventory scrub"
cleanup_local_state "$STACK"

# ── 5. SSH known_hosts ──────────────────────────────────────────────────────
log_header "Step 5/N — SSH known_hosts purge"
for ip in "${TARGET_IPS[@]}"; do
    cleanup_known_hosts "$ip"
done

# ── 6 & 7. Opt-in: MinIO bucket + NFS mirror ─────────────────────────────────
if $WIPE_BACKUPS; then
    log_header "Step 6 — MinIO bucket 'stack-${STACK}'"
    cleanup_minio_bucket "stack-${STACK}"

    log_header "Step 7 — Rclone NFS mirror"
    cleanup_rclone_mirror "stack-${STACK}"
else
    log_info "Skipping backup purge (pass --wipe-backups to delete Restic snapshots + NFS mirror)."
fi

# ── 8. Opt-in: remote Terraform state copy ───────────────────────────────────
if $WIPE_REMOTE_STATE; then
    log_header "Step 8 — Remote Terraform state copy"
    cleanup_minio_remote_state "$STACK"
else
    log_info "Skipping remote state purge (pass --wipe-remote-state to remove it)."
fi

# ── Stack-specific reminders (non-automatable) ───────────────────────────────
echo ""
log_header "Manual follow-ups"
case "$STACK" in
    unifi)
        log_warn "UniFi: adopted APs now show 'Managed by Other' until you factory-reset"
        log_warn "  each AP (or 'set-inform' over SSH) and re-adopt on the new controller."
        ;;
    monitoring)
        log_warn "Wazuh agents on every other VM will buffer events until Monitoring returns."
        log_warn "  When you redeploy, consider: WAZUH_RESET_INDEXER_DATA=true make deploy-monitoring"
        ;;
    backup)
        log_warn "Every other stack's Restic backup timer will fail until Backup-Server is back."
        log_warn "  Redeploy ASAP: make deploy-backup"
        ;;
esac

if [ "${#CADDY_DOMAINS[@]}" -gt 0 ] && ! $KEEP_VM; then
    log_warn "Caddy routes for this stack still exist in group_vars/stack_provisioner/main.yml."
    log_warn "  If you are NOT redeploying this stack, remove the entries and run:"
    log_warn "    make ansible STACK=provisioner TAGS=caddy"
fi

case "$STACK" in
    dev|gitlab|nextcloud|unifi|vaultwarden)
        log_warn "Prometheus/Blackbox targets for this stack are still in"
        log_warn "  ansible/roles/monitoring_server/defaults/main.yml (stale 'down' alerts)."
        log_warn "  If you are NOT redeploying this stack, remove them and run:"
        log_warn "    make ansible STACK=monitoring TAGS=prometheus"
        ;;
esac

log_header "Force-destroy complete: ${STACK}"
log_info "Log: $LOG_FILE"
