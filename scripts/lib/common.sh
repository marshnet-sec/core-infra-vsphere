#!/bin/bash
# scripts/lib/common.sh — Shared functions used by all infra scripts
# Source this file: source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# ── Colours ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ── Repo root (absolute path of the infra/ directory) ─────────────────────────
INFRA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)"

# ── Logging ────────────────────────────────────────────────────────────────────
log_info() {
    echo -e "${GREEN}[INFO]${NC}  $(date '+%H:%M:%S') $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC}  $(date '+%H:%M:%S') $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%H:%M:%S') $*" >&2
}

log_danger() {
    echo -e "${RED}[DANGER]${NC} $(date '+%H:%M:%S') $*"
}

log_header() {
    echo ""
    echo -e "${BLUE}══════════════════════════════════════════════════${NC}"
    echo -e "${BLUE}  $*${NC}"
    echo -e "${BLUE}══════════════════════════════════════════════════${NC}"
    echo ""
}

# ── Valid stack names ──────────────────────────────────────────────────────────
VALID_STACKS=("provisioner" "dev" "gitlab" "keycloak" "nextcloud" "unifi" "backup" "monitoring" "vault" "vaultwarden")
# Order of DEPLOYABLE_STACKS is meaningful for 'make deploy STACK=all':
# keycloak is placed first so it is up before any consumer stack's OIDC
# wiring is toggled on (see docs/runbooks/sso-rollout.md for the greenfield
# bring-up sequence). On an already-running estate the order is irrelevant
# because consumer OIDC flags default to false until explicitly enabled.
# vaultwarden is included; it depends on Vault PKI for its leaf cert (when
# Caddy is later flipped to Vault ACME for vaultwarden.int.example.com) and
# on Keycloak for SSO, but neither is hard-blocking — both are gated behind
# opt-in toggles and a fresh deploy works without them.
DEPLOYABLE_STACKS=("keycloak" "dev" "gitlab" "nextcloud" "unifi" "vaultwarden")  # excludes provisioner, backup, and monitoring from 'all'

# ── Stack validation ───────────────────────────────────────────────────────────
validate_stack() {
    local stack="$1"
    local allow_all="${2:-false}"   # pass "true" to accept "all"
    local allow_provisioner="${3:-true}"

    if [ "$allow_all" = "true" ] && [ "$stack" = "all" ]; then
        return 0
    fi

    for valid in "${VALID_STACKS[@]}"; do
        if [ "$stack" = "$valid" ]; then
            # provisioner, backup, monitoring, and vault are managed via
            # dedicated make targets (deploy order matters — see README) and
            # excluded from 'all' / generic deploy.
            if [ "$allow_provisioner" = "false" ]; then
                case "$stack" in
                    provisioner|backup|monitoring|vault)
                        log_error "The '$stack' stack must be managed separately."
                        log_error "Use: make deploy-${stack}"
                        return 1
                        ;;
                esac
            fi
            return 0
        fi
    done

    log_error "Unknown stack: '$stack'"
    log_error "Valid stacks: ${VALID_STACKS[*]}"
    log_error "Use 'all' to target all deployable stacks (excludes provisioner, backup, monitoring)."
    return 1
}

# Expand "all" to list of deployable stacks; otherwise return the stack as-is
resolve_stacks() {
    local input="$1"
    if [ "$input" = "all" ]; then
        echo "${DEPLOYABLE_STACKS[@]}"
    else
        echo "$input"
    fi
}

# ── Prerequisite checks ────────────────────────────────────────────────────────
check_prereqs() {
    log_info "Checking prerequisites..."
    local failed=0

    # Simple system tools that can be auto-installed via apt
    declare -A APT_PACKAGES=(
        [jq]="jq"
        [python3]="python3"
        [nc]="netcat-openbsd"
    )

    # Versioned tools — must be installed manually (version-pinned via versions.env)
    local MANUAL_TOOLS=("terraform" "ansible-playbook")

    for cmd in jq python3 nc; do
        if ! command -v "$cmd" &>/dev/null; then
            local pkg="${APT_PACKAGES[$cmd]}"
            log_warn "Required tool not found: $cmd — attempting auto-install (${pkg})..."
            if sudo apt-get install -y "$pkg" &>/dev/null; then
                log_info "Installed: $cmd (${pkg})"
            else
                log_error "Auto-install failed for: $cmd (${pkg})"
                log_error "Run manually: sudo apt-get install -y ${pkg}"
                failed=1
            fi
        fi
    done

    for cmd in "${MANUAL_TOOLS[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            log_error "Required tool not found: $cmd"
            case "$cmd" in
                terraform)
                    log_error "  Install Terraform ${TERRAFORM_VERSION:-1.9.8}: https://developer.hashicorp.com/terraform/install" ;;
                ansible-playbook)
                    log_error "  Install Ansible: pip install ansible==${ANSIBLE_VERSION:-2.20.2}" ;;
            esac
            failed=1
        fi
    done

    if [ "$failed" -eq 1 ]; then
        log_error "Please install missing prerequisites and retry."
        return 1
    fi

    log_info "Prerequisites: OK"
}

# ── SSH key checks ─────────────────────────────────────────────────────────────
SSH_KEY_DIR="${INFRA_ROOT}/ansible/inventory/ssh_keys"
SSH_PRIVATE_KEY="${SSH_KEY_DIR}/vsphere_ansible_key"
SSH_PUBLIC_KEY="${SSH_KEY_DIR}/vsphere_ansible_key.pub"

check_ssh_keys() {
    local missing=0

    if [ ! -f "$SSH_PRIVATE_KEY" ]; then
        log_warn "SSH private key not found: $SSH_PRIVATE_KEY"
        missing=1
    fi

    if [ ! -f "$SSH_PUBLIC_KEY" ]; then
        log_warn "SSH public key not found: $SSH_PUBLIC_KEY"
        missing=1
    fi

    if [ "$missing" -eq 1 ]; then
        log_warn "Copy your Ansible SSH keys to: $SSH_KEY_DIR"
        log_warn "Keys are generated by the Packer build (packer/outputs/ssh_keys/)."
        return 1
    fi

    # Enforce correct permissions
    chmod 700 "$SSH_KEY_DIR"
    chmod 600 "$SSH_PRIVATE_KEY"
    chmod 644 "$SSH_PUBLIC_KEY"

    # Verify permissions actually applied (catches WSL/Windows filesystem issues)
    local actual_perms
    actual_perms=$(stat -c %a "$SSH_PRIVATE_KEY" 2>/dev/null || stat -f %Lp "$SSH_PRIVATE_KEY" 2>/dev/null)
    if [ "$actual_perms" != "600" ]; then
        log_error "SSH private key has permissions ${actual_perms}, expected 600."
        log_error "chmod did not persist — this is a known WSL/Windows filesystem issue."
        log_error "Fix: run 'chmod 600 ${SSH_PRIVATE_KEY}' from a native WSL terminal."
        log_error "If running from WSL and this persists, ensure /etc/wsl.conf contains:"
        log_error "  [automount]"
        log_error "  options = \"metadata\""
        return 1
    fi

    log_info "SSH keys: OK"
}

# ── vSphere password prompt ────────────────────────────────────────────────────
prompt_vsphere_password() {
    # If already set (e.g. from previous loop iteration), skip
    if [ -n "${TF_VAR_gbl_vsphere_password:-}" ]; then
        return 0
    fi

    log_info "vSphere Authentication"
    local pw1 pw2

    while true; do
        read -rsp "  Enter password for vSphere user: " pw1; echo
        read -rsp "  Confirm vSphere password: " pw2; echo

        if [ -z "$pw1" ]; then
            log_error "Password cannot be empty. Please try again."
            continue
        fi

        if [ "$pw1" = "$pw2" ]; then
            export TF_VAR_gbl_vsphere_password="$pw1"
            unset pw1 pw2
            log_info "vSphere password set."
            return 0
        else
            log_error "Passwords do not match. Please try again."
            unset pw1 pw2
        fi
    done
}

cleanup_vsphere_password() {
    unset TF_VAR_gbl_vsphere_password
}

# ── Cloudflare API token prompt ───────────────────────────────────────────────
prompt_cloudflare_token() {
    # If already set (e.g. pre-exported for automation), skip
    if [ -n "${CLOUDFLARE_API_TOKEN:-}" ]; then
        return 0
    fi

    log_info "Cloudflare Authentication (for Caddy wildcard certificates)"
    local token1 token2

    while true; do
        read -rsp "  Enter Cloudflare API Token: " token1; echo
        read -rsp "  Confirm Cloudflare API Token: " token2; echo

        if [ -z "$token1" ]; then
            log_error "Token cannot be empty. Please try again."
            continue
        fi

        if [ "$token1" = "$token2" ]; then
            export CLOUDFLARE_API_TOKEN="$token1"
            unset token1 token2
            log_info "Cloudflare API token set."
            return 0
        else
            log_error "Tokens do not match. Please try again."
            unset token1 token2
        fi
    done
}

cleanup_cloudflare_token() {
    unset CLOUDFLARE_API_TOKEN
}

# ── SSH availability wait ──────────────────────────────────────────────────────
wait_for_ssh() {
    local inventory_file="$1"
    local max_attempts=30
    local wait_seconds=10

    local hosts
    hosts=$(python3 - <<'EOF' "$inventory_file"
import json, sys
path = sys.argv[1]
try:
    with open(path) as f:
        data = json.load(f)
    for service in data.values():
        for host_data in service.get('hosts', {}).values():
            ip = host_data.get('ansible_host', '')
            if ip:
                print(ip)
except Exception as e:
    pass
EOF
)

    if [ -z "$hosts" ]; then
        log_warn "No hosts found in inventory, skipping SSH wait."
        return 0
    fi

    for host in $hosts; do
        log_info "Waiting for SSH on $host..."
        local attempt=1

        while [ "$attempt" -le "$max_attempts" ]; do
            if nc -z -w 5 "$host" 22 2>/dev/null; then
                log_info "SSH available on $host"
                sleep 5   # Allow sshd to fully initialise
                break
            fi

            if [ "$attempt" -eq "$max_attempts" ]; then
                log_error "Timeout waiting for SSH on $host after $((max_attempts * wait_seconds))s"
                return 1
            fi

            echo "    Attempt $attempt/$max_attempts — waiting ${wait_seconds}s..."
            sleep "$wait_seconds"
            (( attempt++ ))
        done
    done

    log_info "All hosts reachable via SSH."
}

# ── State file backup ──────────────────────────────────────────────────────────
STATES_DIR="${INFRA_ROOT}/outputs/states"
MAX_BACKUPS=10

backup_state() {
    local stack="$1"
    local state_file="${STATES_DIR}/${stack}/terraform.tfstate"
    local backup_dir="${STATES_DIR}/${stack}/backups"

    mkdir -p "$backup_dir"

    if [ ! -f "$state_file" ]; then
        log_info "No existing state file for '$stack' — skipping backup."
        return 0
    fi

    local backup_path="${backup_dir}/terraform.tfstate.$(date +%Y%m%d-%H%M%S)"
    cp "$state_file" "$backup_path"
    log_info "State backed up: $backup_path"

    # Prune: keep only the most recent MAX_BACKUPS backups
    local count
    count=$(ls -1 "${backup_dir}/terraform.tfstate."* 2>/dev/null | wc -l)
    if [ "$count" -gt "$MAX_BACKUPS" ]; then
        ls -1t "${backup_dir}/terraform.tfstate."* | tail -n +"$((MAX_BACKUPS + 1))" | xargs rm -f
        log_info "Pruned old backups (kept last ${MAX_BACKUPS})."
    fi
}

# ── Log file initialisation ────────────────────────────────────────────────────
init_log() {
    local action="$1"
    local stack="${2:-all}"
    local log_dir="${INFRA_ROOT}/outputs/logs"
    mkdir -p "$log_dir"
    LOG_FILE="${log_dir}/${action}-${stack}-$(date +%Y%m%d_%H%M%S).log"
    exec > >(tee -a "$LOG_FILE") 2>&1
    log_info "Logging to: $LOG_FILE"
}
