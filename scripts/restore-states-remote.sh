#!/bin/bash
# scripts/restore-states-remote.sh
# Downloads Terraform state file(s) from MinIO on the Backup-Server.
#
# Usage:
#   make restore-states-remote                  # interactive — choose stack
#   ./scripts/restore-states-remote.sh --stack dev
#   ./scripts/restore-states-remote.sh --stack all
#   ./scripts/restore-states-remote.sh --stack dev --env production
#   ./scripts/restore-states-remote.sh --stack dev --snapshot 20260419-120000
#
# Writes the state to BOTH:
#   outputs/states/<stack>/terraform.tfstate                                  (canonical copy)
#   terraform/stacks/<stack>/terraform.tfstate.d/<env>/terraform.tfstate      (workspace state)
#
# By default refuses to overwrite an existing local state file unless --force.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ── Configuration ──────────────────────────────────────────────────────────────
MINIO_ALIAS="${MINIO_ALIAS:-backup}"
MINIO_ENDPOINT="${MINIO_ENDPOINT:-http://${BACKUP_SERVER_IP:-10.10.40.30}:9000}"
MINIO_USER="${MINIO_ROOT_USER:-minioadmin}"
BUCKET="terraform-states"
MC_IMAGE="${MINIO_MC_IMAGE:-quay.io/minio/mc:latest}"

STACK=""
ENV="production"
SNAPSHOT=""
FORCE=false
LIST_ONLY=false

usage() {
    cat <<EOF
Usage: $0 --stack <stack|all> [--env <env>] [--snapshot <timestamp>] [--force] [--list]

Options:
  --stack <name>        Stack to restore (or "all")
  --env <env>           Workspace/environment name (default: production)
  --snapshot <ts>       Restore a timestamped snapshot instead of latest
                        (format: YYYYMMDD-HHMMSS — use --list to see available)
  --force               Overwrite existing local state without prompting
  --list                List available remote states / snapshots and exit
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stack)    STACK="$2"; shift 2 ;;
        --env)      ENV="$2"; shift 2 ;;
        --snapshot) SNAPSHOT="$2"; shift 2 ;;
        --force)    FORCE=true; shift ;;
        --list)     LIST_ONLY=true; shift ;;
        -h|--help)  usage; exit 0 ;;
        *) log_error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

# ── Require password ───────────────────────────────────────────────────────────
if [ -z "${MINIO_ROOT_PASSWORD:-}" ]; then
    log_info "MinIO Authentication"
    read -rsp "  Enter MinIO root password: " MINIO_ROOT_PASSWORD; echo
    if [ -z "$MINIO_ROOT_PASSWORD" ]; then
        log_error "Password cannot be empty."
        exit 1
    fi
fi

MC_HOST_VAL="http://${MINIO_USER}:${MINIO_ROOT_PASSWORD}@${MINIO_ENDPOINT#http://}"

mc() {
    docker run --rm --network host \
        -e MC_HOST_${MINIO_ALIAS}="$MC_HOST_VAL" \
        "$MC_IMAGE" "$@"
}

# Download a remote object to a local file via a volume-mounted directory.
# Run the container as the invoking user so downloaded files are not root-owned.
mc_download() {
    local src="$1"         # e.g. backup/terraform-states/dev/terraform.tfstate
    local dest="$2"        # absolute local path
    local dest_dir
    dest_dir=$(dirname "$dest")
    local dest_base
    dest_base=$(basename "$dest")

    mkdir -p "$dest_dir"
    docker run --rm --network host \
        --user "$(id -u):$(id -g)" \
        -e MC_HOST_${MINIO_ALIAS}="$MC_HOST_VAL" \
        -v "${dest_dir}:/tmp/download_dir" \
        "$MC_IMAGE" cp "$src" "/tmp/download_dir/${dest_base}"
}

# ── Verify MinIO is reachable ──────────────────────────────────────────────────
log_header "Terraform State ← MinIO Restore"
log_info "MinIO endpoint: $MINIO_ENDPOINT"

if ! mc admin info "$MINIO_ALIAS" &>/dev/null; then
    log_error "Cannot reach MinIO at $MINIO_ENDPOINT"
    log_error "Ensure the Backup-Server is running and reachable."
    exit 1
fi

# ── List mode ─────────────────────────────────────────────────────────────────
if $LIST_ONLY; then
    if [ -n "$STACK" ] && [ "$STACK" != "all" ]; then
        log_info "Snapshots for stack '$STACK':"
        mc ls "${MINIO_ALIAS}/${BUCKET}/${STACK}/snapshots/" 2>/dev/null || log_warn "No snapshots found."
        echo ""
        log_info "Latest state:"
        mc ls "${MINIO_ALIAS}/${BUCKET}/${STACK}/terraform.tfstate" 2>/dev/null || log_warn "No latest state found."
    else
        log_info "Stacks with remote state:"
        mc ls "${MINIO_ALIAS}/${BUCKET}/" 2>/dev/null || log_warn "Bucket empty or missing."
    fi
    exit 0
fi

if [ -z "$STACK" ]; then
    log_error "--stack is required."
    usage
    exit 1
fi

# ── Resolve stacks ─────────────────────────────────────────────────────────────
if [ "$STACK" = "all" ]; then
    # Only stacks that actually exist remotely
    STACKS=()
    while IFS= read -r line; do
        name=$(echo "$line" | awk '{print $NF}' | tr -d '/')
        [ -n "$name" ] && STACKS+=("$name")
    done < <(mc ls "${MINIO_ALIAS}/${BUCKET}/" 2>/dev/null)
    if [ ${#STACKS[@]} -eq 0 ]; then
        log_warn "No remote states found in bucket '${BUCKET}'."
        exit 0
    fi
else
    validate_stack "$STACK" "false" "true" || exit 1
    STACKS=( "$STACK" )
fi

# ── Restore each stack ────────────────────────────────────────────────────────
restored=0
skipped=0

for stack in "${STACKS[@]}"; do
    log_header "Restoring: $stack (env: $ENV)"

    if [ -n "$SNAPSHOT" ]; then
        remote_key="${MINIO_ALIAS}/${BUCKET}/${stack}/snapshots/terraform.tfstate.${SNAPSHOT}"
    else
        remote_key="${MINIO_ALIAS}/${BUCKET}/${stack}/terraform.tfstate"
    fi

    # Verify the remote object exists
    if ! mc stat "$remote_key" &>/dev/null; then
        log_error "[$stack] Remote state not found: $remote_key"
        (( skipped++ )) || true
        continue
    fi

    canonical="${INFRA_ROOT}/outputs/states/${stack}/terraform.tfstate"
    workspace="${INFRA_ROOT}/terraform/stacks/${stack}/terraform.tfstate.d/${ENV}/terraform.tfstate"

    # Guard against overwriting existing local state
    for existing in "$canonical" "$workspace"; do
        if [ -s "$existing" ] && ! $FORCE; then
            log_warn "[$stack] Local state already exists: $existing"
            read -rp "  Overwrite? (yes/NO): " answer
            if [[ ! "$answer" =~ ^[yY][eE][sS]$ ]]; then
                log_info "[$stack] Skipped."
                (( skipped++ )) || true
                continue 2
            fi
            # Take a safety backup before overwriting
            cp "$existing" "${existing}.pre-restore.$(date +%Y%m%d-%H%M%S)"
            log_info "[$stack] Pre-restore backup saved next to existing state."
        fi
    done

    log_info "[$stack] Downloading from: $remote_key"
    mc_download "$remote_key" "$canonical"
    mc_download "$remote_key" "$workspace"

    # A stale .terraform backend cache will make `terraform init` prompt to
    # migrate workspaces, which aborts the whole flow. Offer to clear it.
    tf_cache="${INFRA_ROOT}/terraform/stacks/${stack}/.terraform"
    if [ -d "$tf_cache" ]; then
        log_warn "[$stack] A .terraform/ cache exists at: $tf_cache"
        log_warn "[$stack] Leaving it in place will cause 'terraform init' to prompt for"
        log_warn "[$stack] workspace migration. Clearing it is safe — init re-creates it."
        if $FORCE; then
            cache_answer="yes"
            log_info "[$stack] --force set — clearing cache automatically."
        else
            read -rp "  Clear .terraform/ cache for '${stack}'? (yes/NO): " cache_answer
        fi
        if [[ "$cache_answer" =~ ^[yY][eE][sS]$ ]]; then
            rm -rf "$tf_cache" "${INFRA_ROOT}/terraform/stacks/${stack}/.terraform.lock.hcl"
            log_info "[$stack] Cleared .terraform cache."
        else
            log_warn "[$stack] Cache kept. If 'terraform init' prompts to migrate workspaces,"
            log_warn "[$stack] abort with Ctrl+C, delete ${tf_cache}, then retry init."
        fi
    fi

    log_info "[$stack] Restored → $canonical"
    log_info "[$stack] Restored → $workspace"
    log_warn "[$stack] Run 'terraform -chdir=terraform/stacks/${stack} init' before plan/apply/destroy."
    (( restored++ )) || true
done

log_info "Done. Restored: $restored stack(s), skipped: $skipped."
