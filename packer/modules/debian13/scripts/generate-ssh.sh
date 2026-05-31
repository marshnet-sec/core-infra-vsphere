#!/bin/bash
#===============================================================================
# SSH Key Generation Script
# Purpose: Generate SSH keys for Ansible automation
# Compatibility: Debian 12 (Bookworm) and Debian 13 (Trixie)
#===============================================================================

set -euo pipefail

# Logging function
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

error_exit() {
    log "ERROR: $1"
    exit 1
}

SSH_USER="debian"
SSH_DIR="/home/${SSH_USER}/.ssh"
KEY_TYPE="ed25519"
KEY_FILE="${SSH_DIR}/id_${KEY_TYPE}"
KEY_COMMENT="ansible@$(hostname)-$(date +%Y%m%d)"

log "==> Starting SSH key generation for ${SSH_USER}"

# Create .ssh directory with correct ownership
log "==> Creating SSH directory"
sudo -u "${SSH_USER}" mkdir -p "${SSH_DIR}"
sudo -u "${SSH_USER}" chmod 700 "${SSH_DIR}"

# Remove existing keys if present (idempotent)
if [ -f "${KEY_FILE}" ]; then
    log "==> Removing existing SSH keys"
    sudo -u "${SSH_USER}" rm -f "${KEY_FILE}" "${KEY_FILE}.pub"
fi

# Generate new SSH key pair
# -a 100: Use 100 KDF rounds for increased brute-force resistance on the private key
log "==> Generating ${KEY_TYPE} SSH key pair (100 KDF rounds)"
sudo -u "${SSH_USER}" ssh-keygen -t "${KEY_TYPE}" -a 100 -f "${KEY_FILE}" -N "" -C "${KEY_COMMENT}" || \
    error_exit "Failed to generate SSH keys"

# Verify key generation
if [ ! -f "${KEY_FILE}" ] || [ ! -f "${KEY_FILE}.pub" ]; then
    error_exit "SSH key files were not created"
fi

# Copy keys to temporary location for Packer retrieval
# Using /var/tmp instead of /tmp to survive cleanup
log "==> Copying keys to temporary location for Packer"
TEMP_DIR="/var/tmp/packer_keys"
sudo mkdir -p "${TEMP_DIR}"
sudo cp "${KEY_FILE}" "${TEMP_DIR}/ansible_private_key"
sudo cp "${KEY_FILE}.pub" "${TEMP_DIR}/ansible_public_key"

# Also copy to /tmp for backward compatibility
sudo cp "${KEY_FILE}" /tmp/ansible_private_key
sudo cp "${KEY_FILE}.pub" /tmp/ansible_public_key

# Set correct permissions on temporary files
sudo chmod 644 "${TEMP_DIR}/ansible_private_key"
sudo chmod 644 "${TEMP_DIR}/ansible_public_key"
sudo chmod 644 /tmp/ansible_private_key
sudo chmod 644 /tmp/ansible_public_key

# Set up authorized_keys with security restrictions
# restrict: disables port forwarding, agent forwarding, PTY, X11 by default
# Then selectively re-enable only what Ansible needs (PTY for become/sudo, port-forwarding for tunnels)
log "==> Configuring authorized_keys with restrictions"
PUB_KEY=$(cat "${KEY_FILE}.pub")
echo "restrict,pty,port-forwarding ${PUB_KEY}" | sudo -u "${SSH_USER}" tee "${SSH_DIR}/authorized_keys" > /dev/null
sudo -u "${SSH_USER}" chmod 600 "${SSH_DIR}/authorized_keys"

# Set final permissions
log "==> Setting file permissions"
sudo -u "${SSH_USER}" chmod 600 "${KEY_FILE}"
sudo -u "${SSH_USER}" chmod 644 "${KEY_FILE}.pub"

# Verify the setup
log "==> Verifying SSH configuration"
if [ -f "${SSH_DIR}/authorized_keys" ]; then
    log "[OK] authorized_keys file created successfully"
    log "[OK] Public key fingerprint:"
    sudo -u "${SSH_USER}" ssh-keygen -lf "${KEY_FILE}.pub"
else
    error_exit "Failed to create authorized_keys file"
fi

# Verify permissions
PERMS=$(stat -c %a "${SSH_DIR}")
if [ "${PERMS}" != "700" ]; then
    log "Warning: SSH directory permissions are ${PERMS}, should be 700"
fi

log "==> SSH key generation and configuration completed successfully"
log "==> Keys available at:"
log "    - ${KEY_FILE} (private)"
log "    - ${KEY_FILE}.pub (public)"
log "    - /tmp/ansible_private_key (for Packer download)"
log "    - /tmp/ansible_public_key (for Packer download)"
