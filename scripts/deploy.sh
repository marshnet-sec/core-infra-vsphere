#!/bin/bash
#===============================================================================
# deploy.sh — Unified deployment script
# Usage:
#   deploy.sh --stack <stack|all> [--env <env>] [--plan-only] [--ansible-only]
#             [-v|-vv|-vvv|-vvvv]
#
# Examples:
#   deploy.sh --stack dev
#   deploy.sh --stack all
#   deploy.sh --stack dev --plan-only
#   deploy.sh --stack nextcloud --ansible-only
#   deploy.sh --stack dev --ansible-only -vv
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/terraform.sh"
source "${SCRIPT_DIR}/lib/ansible.sh"

# ── Argument parsing ───────────────────────────────────────────────────────────
STACK=""
ENV="production"
PLAN_ONLY=false
ANSIBLE_ONLY=false
VERBOSITY=""

usage() {
    cat << EOF
Usage: $0 --stack <stack|all> [OPTIONS]

Options:
  --stack <name>      Stack to deploy: dev, gitlab, keycloak,
                                       nextcloud, unifi, vaultwarden, all
                      (provisioner, backup, monitoring, vault must use:
                       make deploy-provisioner / deploy-backup / deploy-monitoring /
                       deploy-vault)
  --env <env>         Environment name (default: production)
  --plan-only         Run terraform plan only, do not apply
  --ansible-only      Skip terraform, run Ansible only
  -v|-vv|-vvv|-vvvv   Ansible verbosity level
  -h, --help          Show this help

Examples:
  $0 --stack dev
  $0 --stack all
  $0 --stack dev --plan-only
  $0 --stack nextcloud --ansible-only
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stack)       STACK="$2";        shift 2 ;;
        --env)         ENV="$2";          shift 2 ;;
        --plan-only)   PLAN_ONLY=true;    shift   ;;
        --ansible-only) ANSIBLE_ONLY=true; shift  ;;
        -v|-vv|-vvv|-vvvv) VERBOSITY="$1"; shift   ;;
        -h|--help)     usage; exit 0               ;;
        *) log_error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

if [ -z "$STACK" ]; then
    log_error "--stack is required."
    usage
    exit 1
fi

# provisioner, backup, monitoring, and vault are always explicit;
# exclude from 'all'
case "$STACK" in
    provisioner|backup|monitoring|vault)
        validate_stack "$STACK" "false" "true"  # explicit-only stacks
        ;;
    *)
        validate_stack "$STACK" "true" "false"  # allow_all=true, exclude explicit-only
        ;;
esac

STACKS=( $(resolve_stacks "$STACK") )

# ── Initialise log ─────────────────────────────────────────────────────────────
ACTION="deploy"
$PLAN_ONLY   && ACTION="plan"
$ANSIBLE_ONLY && ACTION="ansible"
init_log "$ACTION" "$STACK"

# ── Trap: clean up vSphere password on exit ────────────────────────────────────
trap 'cleanup_vsphere_password; cleanup_cloudflare_token' EXIT

# ── Pre-flight checks ──────────────────────────────────────────────────────────
check_prereqs
check_ssh_keys

# ── Prompt password once for all stacks ───────────────────────────────────────
if ! $ANSIBLE_ONLY; then
    prompt_vsphere_password
fi

# ── Prompt Cloudflare token for provisioner (Caddy wildcard certs) ───────────
if [ "$STACK" = "provisioner" ] && [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
    prompt_cloudflare_token
fi

# ── Main loop ─────────────────────────────────────────────────────────────────
for stack in "${STACKS[@]}"; do
    log_header "Stack: ${stack} | Env: ${ENV}"

    if $ANSIBLE_ONLY; then
        # Ensure inventory file exists from a prior deploy
        INV_FILE="${INFRA_ROOT}/outputs/terraform/${stack}.json"
        if [ ! -f "$INV_FILE" ]; then
            log_error "[$stack] No inventory file found at $INV_FILE"
            log_error "[$stack] Run a full deploy first to generate the inventory."
            exit 1
        fi
        run_playbook "$stack" "$VERBOSITY"
        continue
    fi

    # If local state is missing, offer to restore from MinIO
    ensure_local_state "$stack" "$ENV"

    # Backup existing state before any Terraform operation
    backup_state "$stack"

    # Terraform init + workspace
    tf_init "$stack"
    tf_workspace "$stack" "$ENV"

    if $PLAN_ONLY; then
        tf_plan "$stack" "$ENV"
        log_info "[$stack] Plan complete. No changes applied."
        continue
    fi

    # Full deploy
    tf_apply "$stack" "$ENV"
    sync_state "$stack" "$ENV"
    try_remote_state_backup "$stack"
    generate_inventory "$stack"
    wait_for_ssh "${INFRA_ROOT}/outputs/terraform/${stack}.json"
    run_playbook "$stack" "$VERBOSITY"

    log_info "[$stack] Deployment complete."
done

log_header "All done!"
log_info "Log: $LOG_FILE"
