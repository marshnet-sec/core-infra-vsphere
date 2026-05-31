#!/bin/bash
# scripts/lib/terraform.sh — Terraform operations
# Requires: common.sh sourced first (for INFRA_ROOT, log_* functions)

TF_STACKS_DIR="${INFRA_ROOT}/terraform/stacks"

# Run terraform in the correct stack directory
tf_dir() {
    local stack="$1"
    echo "${TF_STACKS_DIR}/${stack}"
}

tf_init() {
    local stack="$1"
    local dir
    dir=$(tf_dir "$stack")

    # Only use -reconfigure when a prior .terraform/ cache exists. On a fresh
    # init (no cache) -reconfigure makes Terraform treat any existing workspace
    # state as a backend migration and prompts for confirmation, which breaks
    # automation — especially after `make restore-states-remote`.
    # -force-copy auto-accepts the "migrate workspaces to local" prompt that
    # Terraform shows on a first init when workspace state already exists on
    # disk (e.g. after `make restore-states-remote`). Local→local is a no-op
    # copy, so this is safe.
    if [ -d "${dir}/.terraform" ]; then
        log_info "[$stack] Terraform init (reconfigure)..."
        terraform -chdir="$dir" init -reconfigure -force-copy
    else
        log_info "[$stack] Terraform init..."
        terraform -chdir="$dir" init -force-copy
    fi
}

tf_workspace() {
    local stack="$1"
    local env="$2"
    local dir
    dir=$(tf_dir "$stack")

    log_info "[$stack] Selecting workspace: $env"
    if terraform -chdir="$dir" workspace list | grep -q "^\*\? *${env}$"; then
        terraform -chdir="$dir" workspace select "$env"
    else
        terraform -chdir="$dir" workspace new "$env"
    fi
}

tf_workspace_verify() {
    local stack="$1"
    local env="$2"
    local dir
    dir=$(tf_dir "$stack")

    if ! terraform -chdir="$dir" workspace list | grep -q "^\*\? *${env}$"; then
        log_error "[$stack] Workspace '$env' does not exist. Has this stack been deployed?"
        return 1
    fi

    terraform -chdir="$dir" workspace select "$env"
}

tf_plan() {
    local stack="$1"
    local env="$2"
    local dir
    dir=$(tf_dir "$stack")

    log_info "[$stack] Terraform plan..."
    terraform -chdir="$dir" plan \
        -var-file="environments/local.tfvars" \
        -var-file="environments/${env}.tfvars"
}

tf_apply() {
    local stack="$1"
    local env="$2"
    local dir
    dir=$(tf_dir "$stack")

    log_info "[$stack] Terraform apply..."
    terraform -chdir="$dir" apply \
        -var-file="environments/local.tfvars" \
        -var-file="environments/${env}.tfvars" \
        -auto-approve
}

tf_destroy() {
    local stack="$1"
    local env="$2"
    local dir
    dir=$(tf_dir "$stack")

    log_danger "[$stack] Terraform destroy..."
    terraform -chdir="$dir" destroy \
        -var-file="environments/local.tfvars" \
        -var-file="environments/${env}.tfvars" \
        -auto-approve
}

tf_output_json() {
    local stack="$1"
    local dir
    dir=$(tf_dir "$stack")
    terraform -chdir="$dir" output -json ansible_inventory
}

# Copy the workspace state file to outputs/states/<stack>/terraform.tfstate
# so that backup-states-remote.sh and backup_state() can find it.
sync_state() {
    local stack="$1"
    local env="${2:-production}"
    local src="${TF_STACKS_DIR}/${stack}/terraform.tfstate.d/${env}/terraform.tfstate"
    local dst="${INFRA_ROOT}/outputs/states/${stack}/terraform.tfstate"

    mkdir -p "$(dirname "$dst")"

    if [ ! -f "$src" ]; then
        log_warn "[$stack] No workspace state found at $src — skipping sync."
        return 0
    fi

    cp "$src" "$dst"
    log_info "[$stack] State synced to $dst"
}

# ── Best-effort remote state backup to MinIO ──────────────────────────────────
# Attempts to upload the state file to MinIO. Skips silently if MinIO is
# unreachable (e.g. backup stack not yet deployed). Never fails the deploy.
MINIO_BACKUP_ALIAS="${MINIO_ALIAS:-backup}"
MINIO_BACKUP_ENDPOINT="${MINIO_ENDPOINT:-http://${BACKUP_SERVER_IP:-10.10.40.30}:9000}"
MINIO_BACKUP_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_BACKUP_BUCKET="terraform-states"
MINIO_BACKUP_MC_IMAGE="${MINIO_MC_IMAGE:-quay.io/minio/mc:latest}"

# ── Ensure local state exists; offer to restore from MinIO if missing ────────
# Call before tf_init/plan/apply/destroy. If both the canonical copy and the
# workspace state file are missing but a remote state exists in MinIO, prompt
# the user to download it so the operation can proceed.
ensure_local_state() {
    local stack="$1"
    local env="${2:-production}"
    local canonical="${INFRA_ROOT}/outputs/states/${stack}/terraform.tfstate"
    local workspace="${TF_STACKS_DIR}/${stack}/terraform.tfstate.d/${env}/terraform.tfstate"

    if [ -s "$canonical" ] || [ -s "$workspace" ]; then
        return 0
    fi

    # No local state. Check if a remote copy exists.
    if [ -z "${MINIO_ROOT_PASSWORD:-}" ]; then
        log_info "[$stack] No local state found. Set MINIO_ROOT_PASSWORD or run:"
        log_info "           make restore-states-remote STACK=${stack} ENV=${env}"
        log_info "         to restore from MinIO before this operation (if needed)."
        return 0
    fi

    local mc_host="http://${MINIO_BACKUP_USER}:${MINIO_ROOT_PASSWORD}@${MINIO_BACKUP_ENDPOINT#http://}"
    local remote_key="${MINIO_BACKUP_ALIAS}/${MINIO_BACKUP_BUCKET}/${stack}/terraform.tfstate"

    if ! docker run --rm --network host \
        -e MC_HOST_${MINIO_BACKUP_ALIAS}="$mc_host" \
        "$MINIO_BACKUP_MC_IMAGE" stat "$remote_key" &>/dev/null; then
        log_info "[$stack] No local or remote state found — proceeding as fresh deploy."
        return 0
    fi

    log_warn "[$stack] No local Terraform state found, but a remote copy exists in MinIO."
    if [ "${RESTORE_STATE_AUTO:-}" = "1" ]; then
        local answer="yes"
        log_info "[$stack] RESTORE_STATE_AUTO=1 — restoring automatically."
    else
        read -rp "  Download remote state from MinIO for '${stack}'? (yes/NO): " answer
    fi

    if [[ ! "$answer" =~ ^[yY][eE][sS]$ ]]; then
        log_warn "[$stack] Continuing WITHOUT remote state. Any existing infra will NOT be tracked."
        return 0
    fi

    "${INFRA_ROOT}/scripts/restore-states-remote.sh" \
        --stack "$stack" --env "$env" --force
}

try_remote_state_backup() {
    local stack="$1"
    local state_file="${INFRA_ROOT}/outputs/states/${stack}/terraform.tfstate"

    if [ ! -s "$state_file" ]; then
        return 0
    fi

    # Need a password — skip if not available (non-interactive)
    if [ -z "${MINIO_ROOT_PASSWORD:-}" ]; then
        log_info "[$stack] Skipping remote state backup (MINIO_ROOT_PASSWORD not set)."
        return 0
    fi

    local mc_host="http://${MINIO_BACKUP_USER}:${MINIO_ROOT_PASSWORD}@${MINIO_BACKUP_ENDPOINT#http://}"

    # Check if MinIO is reachable (timeout after 5 seconds)
    if ! docker run --rm --network host \
        -e MC_HOST_${MINIO_BACKUP_ALIAS}="$mc_host" \
        "$MINIO_BACKUP_MC_IMAGE" admin info "$MINIO_BACKUP_ALIAS" \
        &>/dev/null; then
        log_info "[$stack] MinIO not reachable — skipping remote state backup."
        return 0
    fi

    log_info "[$stack] Uploading state to MinIO..."
    if docker run --rm --network host \
        -e MC_HOST_${MINIO_BACKUP_ALIAS}="$mc_host" \
        -v "${state_file}:/tmp/upload_file:ro" \
        "$MINIO_BACKUP_MC_IMAGE" cp /tmp/upload_file \
            "${MINIO_BACKUP_ALIAS}/${MINIO_BACKUP_BUCKET}/${stack}/terraform.tfstate" \
        &>/dev/null; then
        log_info "[$stack] State backed up to MinIO."
    else
        log_warn "[$stack] Remote state backup failed — continuing."
    fi
}
