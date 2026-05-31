#!/bin/bash
# scripts/lib/cleanup.sh — Artifact cleanup helpers for force-destroy.sh
# Requires: common.sh sourced first (for INFRA_ROOT, log_* functions, SSH_PRIVATE_KEY)
#
# These helpers run from the Provisioner (or any workstation with the Ansible
# SSH key + network access to Backup-Server / Monitoring-Server). All of them
# are idempotent — re-running after partial failure is safe.

# ── SSH helper ────────────────────────────────────────────────────────────────
# Used to reach Backup-Server, Monitoring-Server, or any VM by IP. The
# StrictHostKeyChecking=no + UserKnownHostsFile=/dev/null mirrors what the
# Ansible inventory script sets per-host.
CLEANUP_SSH_USER="${CLEANUP_SSH_USER:-debian}"

cleanup_ssh() {
    local host="$1"; shift
    ssh -i "$SSH_PRIVATE_KEY" \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=5 \
        -o BatchMode=yes \
        "${CLEANUP_SSH_USER}@${host}" "$@"
}

# ── Discover the VM IP(s) for a stack from the generated Terraform inventory ─
# Echoes one IP per line. Returns non-zero if the inventory JSON is missing.
stack_ips() {
    local stack="$1"
    local inv="${INFRA_ROOT}/outputs/terraform/${stack}.json"
    [ -f "$inv" ] || return 1

    python3 - "$inv" <<'PYEOF'
import json, sys
path = sys.argv[1]
with open(path) as f:
    data = json.load(f)
for service in data.values():
    for host in service.get("hosts", {}).values():
        ip = host.get("ansible_host") or host.get("ip_address")
        if ip:
            print(ip)
PYEOF
}

# Echoes one VM name per line (what Wazuh used as agent_name at enrollment).
stack_vm_names() {
    local stack="$1"
    local inv="${INFRA_ROOT}/outputs/terraform/${stack}.json"
    [ -f "$inv" ] || return 1

    python3 - "$inv" <<'PYEOF'
import json, sys
path = sys.argv[1]
with open(path) as f:
    data = json.load(f)
for service in data.values():
    for name in service.get("hosts", {}).keys():
        print(name)
PYEOF
}

# ── Wazuh agent de-registration ───────────────────────────────────────────────
# Looks up agent IDs by name on the Monitoring-Server's Wazuh API and deletes
# them. The API is reachable on <MONITORING_SERVER_IP>:55000 (see
# monitoring_server/defaults/main.yml: wazuh_api_port). Uses the same
# wazuh-wui user the Ansible role authenticates with.
cleanup_wazuh_agent() {
    local agent_name="$1"
    local api_host="${MONITORING_SERVER_IP:-10.10.40.35}"
    local api_port="${WAZUH_API_PORT:-55000}"
    local api_user="wazuh-wui"
    local api_pass="${WAZUH_API_PASSWORD:-}"

    if [ -z "$api_pass" ]; then
        log_warn "[wazuh] WAZUH_API_PASSWORD not set — cannot de-register '$agent_name'."
        log_warn "[wazuh] Source secrets.env first, or delete the agent manually in the dashboard."
        return 0
    fi

    if ! nc -z -w 3 "$api_host" "$api_port" 2>/dev/null; then
        log_warn "[wazuh] API at ${api_host}:${api_port} unreachable — skipping agent removal."
        return 0
    fi

    # Auth → JWT
    local token
    token=$(curl -sk -u "${api_user}:${api_pass}" -X POST \
        "https://${api_host}:${api_port}/security/user/authenticate?raw=true" || true)
    if [ -z "$token" ] || [ "${#token}" -lt 20 ]; then
        log_warn "[wazuh] Failed to obtain API token — skipping."
        return 0
    fi

    # Resolve agent name → id
    local agent_id
    agent_id=$(curl -sk -H "Authorization: Bearer ${token}" \
        "https://${api_host}:${api_port}/agents?name=${agent_name}" \
        | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    for a in data.get("data", {}).get("affected_items", []):
        if a.get("id") and a.get("id") != "000":
            print(a["id"])
            break
except Exception:
    pass
' || true)

    if [ -z "$agent_id" ]; then
        log_info "[wazuh] No registered agent named '${agent_name}' — nothing to remove."
        return 0
    fi

    log_info "[wazuh] Deleting agent '${agent_name}' (id=${agent_id})..."
    local http_code
    http_code=$(curl -sk -o /dev/null -w "%{http_code}" \
        -H "Authorization: Bearer ${token}" \
        -X DELETE \
        "https://${api_host}:${api_port}/agents?agents_list=${agent_id}&status=all&older_than=0s")
    if [ "$http_code" = "200" ]; then
        log_info "[wazuh] Agent '${agent_name}' removed."
    else
        log_warn "[wazuh] DELETE returned HTTP ${http_code} — check the Wazuh dashboard."
    fi
}

# ── MinIO bucket removal (via mc container on Backup-Server) ─────────────────
# Runs `mc` directly (no inner shell) and feeds auth via the MC_HOST_<alias>
# env var, so there is no shell-quoting risk across the SSH boundary. The
# script is sent via heredoc so the whole thing is one remote shell string
# instead of an arg-split mess.
_minio_run_mc() {
    local backup_ip="$1"; shift
    local user="$1"; shift
    local pass="$1"; shift
    # Remaining args: the mc sub-command (rb / rm / ls ...)

    # Build the MC_HOST URL. We need to URL-encode the password since '@', '/',
    # ':' in the password would break the URL parser. Python does this safely.
    local encoded_pass
    encoded_pass=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$pass")
    local mc_host="http://${user}:${encoded_pass}@localhost:9000"

    cleanup_ssh "$backup_ip" bash -s <<EOF
set -e
sudo docker run --rm --network host \\
    -e MC_HOST_local='${mc_host}' \\
    quay.io/minio/mc:latest $* 2>&1
EOF
}

cleanup_minio_bucket() {
    local bucket="$1"
    local backup_ip="${BACKUP_SERVER_IP:-10.10.40.30}"
    local user="${MINIO_ROOT_USER:-minioadmin}"
    local pass="${MINIO_ROOT_PASSWORD:-}"

    if [ -z "$pass" ]; then
        log_warn "[minio] MINIO_ROOT_PASSWORD not set — cannot remove bucket '$bucket'."
        return 0
    fi

    if ! nc -z -w 3 "$backup_ip" 9000 2>/dev/null; then
        log_warn "[minio] MinIO at ${backup_ip}:9000 unreachable — skipping bucket removal."
        return 0
    fi

    log_info "[minio] Purging bucket '$bucket' on ${backup_ip}..."

    # Two-step: rm all objects (incl. versions), then rb. `mc rb --force`
    # alone won't delete versioned objects.
    local out
    out=$(_minio_run_mc "$backup_ip" "$user" "$pass" \
        rm --recursive --force --dangerous "local/${bucket}" 2>&1) || true
    [ -n "$out" ] && log_info "[minio] $(printf '%s' "$out" | tail -n 3)"

    out=$(_minio_run_mc "$backup_ip" "$user" "$pass" \
        rb --force "local/${bucket}" 2>&1) || true

    if printf '%s' "$out" | grep -q 'Removed'; then
        log_info "[minio] Bucket '${bucket}' removed."
    elif printf '%s' "$out" | grep -qiE 'does not exist|not found'; then
        log_info "[minio] Bucket '${bucket}' already gone."
    else
        log_warn "[minio] Bucket removal may have failed. Output:"
        printf '%s\n' "$out" | sed 's/^/          /'
    fi
}

# Remove this stack's terraform.tfstate object from the terraform-states bucket.
cleanup_minio_remote_state() {
    local stack="$1"
    local backup_ip="${BACKUP_SERVER_IP:-10.10.40.30}"
    local user="${MINIO_ROOT_USER:-minioadmin}"
    local pass="${MINIO_ROOT_PASSWORD:-}"

    if [ -z "$pass" ]; then
        log_warn "[minio] MINIO_ROOT_PASSWORD not set — cannot remove remote state."
        return 0
    fi

    if ! nc -z -w 3 "$backup_ip" 9000 2>/dev/null; then
        return 0
    fi

    log_info "[minio] Removing remote state object for '${stack}'..."
    local out
    out=$(_minio_run_mc "$backup_ip" "$user" "$pass" \
        rm --recursive --force --dangerous "local/terraform-states/${stack}/" 2>&1) || true
    if [ -n "$out" ] && ! printf '%s' "$out" | grep -qiE 'does not exist|not found'; then
        printf '%s\n' "$out" | sed 's/^/          /'
    fi
}

# ── TrueNAS rclone mirror removal (via Backup-Server SSH) ────────────────────
# The Backup-Server has the NFS share from TrueNAS mounted at
# backup_nfs_mount_point (/mnt/nas-backup by default). Each stack bucket
# becomes a top-level directory there after rclone runs.
cleanup_rclone_mirror() {
    local bucket="$1"
    local backup_ip="${BACKUP_SERVER_IP:-10.10.40.30}"
    local mount="${BACKUP_NFS_MOUNT_POINT:-/mnt/nas-backup}"

    if ! cleanup_ssh "$backup_ip" true 2>/dev/null; then
        log_warn "[nfs-mirror] Cannot SSH to Backup-Server (${backup_ip}) — skipping."
        return 0
    fi

    log_info "[nfs-mirror] Removing ${mount}/${bucket}/ on Backup-Server..."
    cleanup_ssh "$backup_ip" sudo rm -rf "${mount:?}/${bucket:?}" \
        || log_warn "[nfs-mirror] rm returned non-zero (may already be gone)."
}

# ── Caddy cert cleanup on Provisioner ────────────────────────────────────────
# Caddy stores Let's Encrypt certs under /root/.local/share/caddy/certificates
# inside the caddy container (bind-mounted from the host at caddy_data_dir).
# We wipe files matching any of the provided domains. Caddy will re-issue on
# next reload if the service returns.
cleanup_caddy_certs() {
    local provisioner_ip="${PROVISIONER_SERVER_IP:-10.10.40.5}"
    local domains=("$@")
    [ "${#domains[@]}" -eq 0 ] && return 0

    if ! cleanup_ssh "$provisioner_ip" true 2>/dev/null; then
        log_warn "[caddy] Cannot SSH to Provisioner (${provisioner_ip}) — skipping cert purge."
        return 0
    fi

    local cert_root="/opt/caddy/data/caddy/certificates"
    for d in "${domains[@]}"; do
        log_info "[caddy] Purging cert material for ${d}..."
        cleanup_ssh "$provisioner_ip" sudo find "$cert_root" -type d -name "*${d}*" -exec rm -rf {} + 2>/dev/null || true
        cleanup_ssh "$provisioner_ip" sudo find "$cert_root" -type f -name "${d}*" -delete 2>/dev/null || true
    done
}

# ── SSH known_hosts purge on Provisioner (cosmetic, prevents warnings) ──────
cleanup_known_hosts() {
    local ip="$1"
    for f in "$HOME/.ssh/known_hosts" /root/.ssh/known_hosts; do
        if [ -w "$f" ]; then
            ssh-keygen -f "$f" -R "$ip" &>/dev/null || true
        fi
    done
    log_info "[ssh] Removed '$ip' from local known_hosts."
}

# ── Local state / log cleanup ────────────────────────────────────────────────
cleanup_local_state() {
    local stack="$1"
    local state_dir="${INFRA_ROOT}/outputs/states/${stack}"
    local inv_file="${INFRA_ROOT}/outputs/terraform/${stack}.json"
    local workspace_dir="${INFRA_ROOT}/terraform/stacks/${stack}/terraform.tfstate.d"

    if [ -d "$state_dir" ]; then
        log_info "[local] Removing ${state_dir}"
        rm -rf "$state_dir"
    fi
    if [ -f "$inv_file" ]; then
        log_info "[local] Removing ${inv_file}"
        rm -f "$inv_file"
    fi
    if [ -d "$workspace_dir" ]; then
        log_info "[local] Removing ${workspace_dir}"
        rm -rf "$workspace_dir"
    fi
}

# ── Self-check: abort if running on the Provisioner and target is provisioner ─
# (Can't destroy the host you're running on.)
assert_not_self_destruct() {
    local stack="$1"
    [ "$stack" = "provisioner" ] || return 0

    local my_ips
    my_ips=$(hostname -I 2>/dev/null || true)
    local prov_ip="${PROVISIONER_SERVER_IP:-10.10.40.5}"
    if [[ " $my_ips " == *" $prov_ip "* ]]; then
        log_error "Refusing to force-destroy the provisioner while running ON the provisioner."
        log_error "Run this command from a workstation instead."
        exit 1
    fi
}
