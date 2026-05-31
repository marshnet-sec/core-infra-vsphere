#!/bin/bash
# scripts/lib/ansible.sh — Ansible operations
# Requires: common.sh sourced first (for INFRA_ROOT, log_* functions)

TF_OUTPUT_DIR="${INFRA_ROOT}/outputs/terraform"
ANSIBLE_DIR="${INFRA_ROOT}/ansible"
INVENTORY_SCRIPT="${ANSIBLE_DIR}/inventory/ansible_inventory.py"
PLAYBOOKS_DIR="${ANSIBLE_DIR}/playbooks"

generate_inventory() {
    local stack="$1"
    local out_file="${TF_OUTPUT_DIR}/${stack}.json"

    mkdir -p "$TF_OUTPUT_DIR"
    log_info "[$stack] Generating Ansible inventory → $out_file"
    tf_output_json "$stack" > "$out_file"
    log_info "[$stack] Inventory written."
}

remove_inventory() {
    local stack="$1"
    local out_file="${TF_OUTPUT_DIR}/${stack}.json"
    if [ -f "$out_file" ]; then
        rm -f "$out_file"
        log_info "[$stack] Removed inventory file: $out_file"
    fi
}

run_playbook() {
    local stack="$1"
    local verbosity="${2:-}"
    local playbook="${PLAYBOOKS_DIR}/${stack}.yml"

    if [ ! -f "$playbook" ]; then
        log_error "Playbook not found: $playbook"
        return 1
    fi

    log_info "[$stack] Installing Ansible collections"
    ansible-galaxy collection install -r "${ANSIBLE_DIR}/requirements.yml" --upgrade

    log_info "[$stack] Running Ansible playbook: $playbook"
    chmod +x "$INVENTORY_SCRIPT"

    local extra_args=()
    if [ -n "${EXTRA_VARS:-}" ]; then
        log_info "[$stack] Extra vars: $EXTRA_VARS"
        extra_args+=(--extra-vars "$EXTRA_VARS")
    fi
    if [ -n "${TAGS:-}" ]; then
        log_info "[$stack] Tags: $TAGS"
        extra_args+=(--tags "$TAGS")
    fi
    if [ -n "$verbosity" ]; then
        extra_args+=("$verbosity")
    fi

    ANSIBLE_CONFIG="$ANSIBLE_DIR/ansible.cfg" \
    ANSIBLE_STACK="$stack" ansible-playbook \
        -i "$INVENTORY_SCRIPT" \
        "${extra_args[@]}" \
        "$playbook"
}
