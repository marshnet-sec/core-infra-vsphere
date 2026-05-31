#!/bin/bash
# scripts/backup-states-remote.sh
# Uploads all local Terraform state files to MinIO on the Backup-Server.
#
# Usage:
#   make backup-states-remote
#   MINIO_ROOT_PASSWORD=mypass ./scripts/backup-states-remote.sh
#
# Discovery:  Scans outputs/states/*/terraform.tfstate — any deployed stack is
#             picked up automatically, including future stacks added later.
#
# Idempotent: Safe to re-run at any time. Latest state overwrites previous.
#             A timestamped snapshot is also stored for point-in-time recovery.
#             Snapshots older than SNAPSHOT_RETENTION_DAYS are pruned.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ── Configuration ──────────────────────────────────────────────────────────────
MINIO_ALIAS="${MINIO_ALIAS:-backup}"
MINIO_ENDPOINT="${MINIO_ENDPOINT:-http://${BACKUP_SERVER_IP:-10.10.40.30}:9000}"
MINIO_USER="${MINIO_ROOT_USER:-minioadmin}"
BUCKET="terraform-states"
SNAPSHOT_RETENTION_DAYS="${SNAPSHOT_RETENTION_DAYS:-30}"
MC_IMAGE="${MINIO_MC_IMAGE:-quay.io/minio/mc:latest}"

# ── Require password ───────────────────────────────────────────────────────────
if [ -z "${MINIO_ROOT_PASSWORD:-}" ]; then
    log_info "MinIO Authentication"
    read -rsp "  Enter MinIO root password: " MINIO_ROOT_PASSWORD; echo
    if [ -z "$MINIO_ROOT_PASSWORD" ]; then
        log_error "Password cannot be empty."
        exit 1
    fi
fi

# ── Helper: run mc via Docker ──────────────────────────────────────────────────
# The mc image has ENTRYPOINT ["mc"], so we pass subcommands directly (not "mc cmd").
mc() {
    docker run --rm --network host \
        -e MC_HOST_${MINIO_ALIAS}="http://${MINIO_USER}:${MINIO_ROOT_PASSWORD}@${MINIO_ENDPOINT#http://}" \
        "$MC_IMAGE" "$@"
}

# Upload a local file to MinIO via a volume mount so mc cp can access it.
mc_upload() {
    local src="$1"
    local dest="$2"
    docker run --rm --network host \
        -e MC_HOST_${MINIO_ALIAS}="http://${MINIO_USER}:${MINIO_ROOT_PASSWORD}@${MINIO_ENDPOINT#http://}" \
        -v "${src}:/tmp/upload_file:ro" \
        "$MC_IMAGE" cp /tmp/upload_file "$dest"
}

# ── Verify MinIO is reachable ──────────────────────────────────────────────────
log_header "Terraform State → MinIO Backup"
log_info "MinIO endpoint: $MINIO_ENDPOINT"

if ! mc admin info "$MINIO_ALIAS" &>/dev/null; then
    log_error "Cannot reach MinIO at $MINIO_ENDPOINT"
    log_error "Ensure the backup stack is deployed: make deploy-backup"
    exit 1
fi

# ── Ensure bucket exists ───────────────────────────────────────────────────────
mc mb --ignore-existing "${MINIO_ALIAS}/${BUCKET}" || true

# ── Discover and upload state files ───────────────────────────────────────────
STATES_DIR="${INFRA_ROOT}/outputs/states"
uploaded=0
skipped=0

shopt -s nullglob
for state_file in "${STATES_DIR}"/*/terraform.tfstate; do
    stack=$(basename "$(dirname "$state_file")")

    if [ ! -s "$state_file" ]; then
        log_warn "Skipping empty state file: $state_file"
        (( skipped++ )) || true
        continue
    fi

    log_info "Uploading state: $stack"

    # Latest copy (always overwritten — acts as current state)
    mc_upload "$state_file" "${MINIO_ALIAS}/${BUCKET}/${stack}/terraform.tfstate"

    # Timestamped snapshot for point-in-time recovery
    snapshot_key="${MINIO_ALIAS}/${BUCKET}/${stack}/snapshots/terraform.tfstate.$(date +%Y%m%d-%H%M%S)"
    mc_upload "$state_file" "$snapshot_key"

    # Prune snapshots older than SNAPSHOT_RETENTION_DAYS
    log_info "  Pruning snapshots older than ${SNAPSHOT_RETENTION_DAYS} days for $stack..."
    mc find "${MINIO_ALIAS}/${BUCKET}/${stack}/snapshots/" \
        --older-than "${SNAPSHOT_RETENTION_DAYS}d" \
        --name "terraform.tfstate.*" | \
    while read -r old_key; do
        mc rm "$old_key" && log_info "  Pruned: $old_key"
    done

    (( uploaded++ )) || true
done
shopt -u nullglob

log_info "Done. Uploaded: $uploaded stack(s), skipped: $skipped."
log_info "View states at: ${MINIO_ENDPOINT} → bucket: ${BUCKET}"
