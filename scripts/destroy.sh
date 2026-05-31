#!/bin/bash
#===============================================================================
# destroy.sh — Unified destroy script
# Usage:
#   destroy.sh --stack <stack> [--env <env>]
#
# Does NOT support --stack all for safety.
# Each stack must be destroyed individually with explicit confirmation.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/terraform.sh"
source "${SCRIPT_DIR}/lib/ansible.sh"

# ── Argument parsing ───────────────────────────────────────────────────────────
STACK=""
ENV="production"

usage() {
    cat << EOF
Usage: $0 --stack <stack> [--env <env>]

Options:
  --stack <name>   Stack to destroy: provisioner, dev, gitlab, keycloak,
                                     nextcloud, unifi, vault, vaultwarden,
                                     backup, monitoring
                   NOTE: 'all' is NOT supported — destroy one stack at a time.
  --env <env>      Environment name (default: production)
  -h, --help       Show this help

Examples:
  $0 --stack dev
  $0 --stack nextcloud --env production
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stack) STACK="$2"; shift 2 ;;
        --env)   ENV="$2";   shift 2 ;;
        -h|--help) usage; exit 0     ;;
        *) log_error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

if [ -z "$STACK" ]; then
    log_error "--stack is required."
    usage
    exit 1
fi

if [ "$STACK" = "all" ]; then
    log_error "'--stack all' is not supported for destroy. Destroy stacks individually."
    exit 1
fi

validate_stack "$STACK" "false" "true"   # allow provisioner, no 'all'

# ── Initialise log ─────────────────────────────────────────────────────────────
init_log "destroy" "$STACK"

# ── Trap ───────────────────────────────────────────────────────────────────────
trap cleanup_vsphere_password EXIT
trap 'log_error "An error occurred on line $LINENO"; cleanup_vsphere_password; exit 1' ERR

# ── Validate environment files ────────────────────────────────────────────────
STACK_DIR="${INFRA_ROOT}/terraform/stacks/${STACK}"
for f in "environments/local.tfvars" "environments/${ENV}.tfvars"; do
    if [ ! -f "${STACK_DIR}/${f}" ]; then
        log_error "Missing: ${STACK_DIR}/${f}"
        exit 1
    fi
done

# ── Ensure local state exists; offer to restore from MinIO if missing ────────
ensure_local_state "$STACK" "$ENV"

# ── Check Terraform is initialised ────────────────────────────────────────────
if [ ! -d "${STACK_DIR}/.terraform" ]; then
    # Re-initialise transparently if state was just restored but .terraform is absent
    if [ -s "${STACK_DIR}/terraform.tfstate.d/${ENV}/terraform.tfstate" ]; then
        log_info "Terraform not initialised for '$STACK' — running init to proceed with destroy."
        tf_init "$STACK"
    else
        log_error "Terraform not initialised for stack '$STACK'."
        log_error "Has this stack been deployed? Run 'make deploy STACK=${STACK}' first,"
        log_error "or restore from MinIO: make restore-states-remote STACK=${STACK}"
        exit 1
    fi
fi

# ── Double confirmation ────────────────────────────────────────────────────────
log_header "DESTRUCTION WARNING"
log_danger "This will permanently destroy the '$STACK' stack in the '$ENV' environment!"
log_danger "This action CANNOT be undone."
echo ""
read -rp "  Type the stack name '${STACK}' to confirm: " typed_stack
if [ "$typed_stack" != "$STACK" ]; then
    log_info "Destruction cancelled — stack name mismatch."
    exit 0
fi
echo ""
read -rp "  Are you absolutely sure? (yes/NO): " confirmation
if [[ ! "$confirmation" =~ ^[yY][eE][sS]$ ]]; then
    log_info "Destruction cancelled."
    exit 0
fi

# ── Prerequisites & credentials ───────────────────────────────────────────────
check_prereqs
backup_state "$STACK"
prompt_vsphere_password

# ── Select workspace ──────────────────────────────────────────────────────────
tf_workspace_verify "$STACK" "$ENV"

# ── Destroy ───────────────────────────────────────────────────────────────────
log_header "Destroying: ${STACK} | Env: ${ENV}"
tf_destroy "$STACK" "$ENV"

# ── Cleanup generated files ────────────────────────────────────────────────────
remove_inventory "$STACK"
log_info "Removing .terraform cache for '$STACK'..."
rm -rf "${STACK_DIR}/.terraform" "${STACK_DIR}/.terraform.lock.hcl"

log_header "Destruction complete: $STACK"
log_info "State backup retained in: ${INFRA_ROOT}/outputs/states/${STACK}/backups/"
log_info "Log: $LOG_FILE"
