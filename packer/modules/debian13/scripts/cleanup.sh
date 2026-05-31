#!/bin/bash
#===============================================================================
# Template Cleanup Script
# Purpose: Prepare VM for template conversion
# Compatibility: Debian 12 (Bookworm) and Debian 13 (Trixie)
#
# IMPORTANT: This script runs AFTER Packer downloads SSH keys.
# Do NOT delete /tmp/ansible_* files as they're needed for Packer.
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

log "==> Starting template cleanup process"

# Ensure noninteractive mode
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

#-------------------------------------------------------------------------------
# Package Manager Cleanup
#-------------------------------------------------------------------------------
log "==> Cleaning package manager cache"
sudo apt-get clean -y 2>/dev/null || true
sudo apt-get autoremove -y --purge 2>/dev/null || true
sudo apt-get autoclean -y 2>/dev/null || true

# Remove apt lists to reduce image size
log "==> Removing apt lists"
sudo rm -rf /var/lib/apt/lists/*

#-------------------------------------------------------------------------------
# Temporary Files Cleanup
# CRITICAL: Preserve /tmp/ansible_* files for Packer key download
#-------------------------------------------------------------------------------
log "==> Cleaning temporary files (preserving Packer SSH keys)"

# Clean /tmp but preserve ansible keys
sudo find /tmp -mindepth 1 -maxdepth 1 \
    ! -name 'ansible_private_key' \
    ! -name 'ansible_public_key' \
    -exec rm -rf {} \; 2>/dev/null || true

# Clean /var/tmp but preserve packer_keys directory
sudo find /var/tmp -mindepth 1 -maxdepth 1 \
    ! -name 'packer_keys' \
    -exec rm -rf {} \; 2>/dev/null || true

#-------------------------------------------------------------------------------
# Log Files Cleanup
#-------------------------------------------------------------------------------
log "==> Truncating log files"
sudo find /var/log -type f -name "*.log" -exec truncate --size=0 {} \; 2>/dev/null || true
sudo find /var/log -type f -name "*.gz" -delete 2>/dev/null || true
sudo find /var/log -type f -name "*.[0-9]" -delete 2>/dev/null || true

# Truncate specific log files
for logfile in /var/log/wtmp /var/log/btmp /var/log/lastlog; do
    if [ -f "$logfile" ]; then
        sudo truncate --size=0 "$logfile" 2>/dev/null || true
    fi
done

# Clear journal logs
if command -v journalctl &> /dev/null; then
    log "==> Clearing systemd journal"
    sudo journalctl --rotate 2>/dev/null || true
    sudo journalctl --vacuum-time=1s 2>/dev/null || true
fi

#-------------------------------------------------------------------------------
# SSH Host Keys - Remove for Security
# Keys will be regenerated on first boot
#-------------------------------------------------------------------------------
log "==> Removing SSH host keys (will regenerate on first boot)"
sudo rm -f /etc/ssh/ssh_host_*

# Create SSH host key regeneration script
log "==> Creating SSH host key regeneration service"
sudo tee /usr/local/bin/regenerate-ssh-host-keys > /dev/null << 'SCRIPT'
#!/bin/bash
# Regenerate SSH host keys on first boot
set -e

if [ ! -f /etc/ssh/ssh_host_rsa_key ]; then
    echo "Regenerating SSH host keys..."

    # Generate all key types
    ssh-keygen -t rsa -b 4096 -f /etc/ssh/ssh_host_rsa_key -N "" -q
    ssh-keygen -t ecdsa -b 521 -f /etc/ssh/ssh_host_ecdsa_key -N "" -q
    ssh-keygen -t ed25519 -f /etc/ssh/ssh_host_ed25519_key -N "" -q

    # Set correct permissions
    chmod 600 /etc/ssh/ssh_host_*_key
    chmod 644 /etc/ssh/ssh_host_*_key.pub

    # Restart SSH service
    systemctl restart ssh || systemctl restart sshd || true

    echo "SSH host keys regenerated successfully"
fi
SCRIPT

sudo chmod +x /usr/local/bin/regenerate-ssh-host-keys

# Create systemd service for first boot
sudo tee /etc/systemd/system/regenerate-ssh-host-keys.service > /dev/null << 'SERVICE'
[Unit]
Description=Regenerate SSH host keys on first boot
Before=ssh.service sshd.service
ConditionPathExists=!/etc/ssh/ssh_host_rsa_key
DefaultDependencies=no
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/regenerate-ssh-host-keys
RemainAfterExit=yes
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SERVICE

sudo systemctl daemon-reload
sudo systemctl enable regenerate-ssh-host-keys.service

#-------------------------------------------------------------------------------
# Machine Identity Cleanup
#-------------------------------------------------------------------------------
log "==> Removing machine-specific identifiers"

# Clear machine-id (will be regenerated on first boot)
sudo truncate -s 0 /etc/machine-id 2>/dev/null || true

# Handle dbus machine-id
if [ -f /var/lib/dbus/machine-id ]; then
    sudo rm -f /var/lib/dbus/machine-id
fi
if [ ! -L /var/lib/dbus/machine-id ]; then
    sudo ln -sf /etc/machine-id /var/lib/dbus/machine-id 2>/dev/null || true
fi

# Remove random seed
sudo rm -f /var/lib/systemd/random-seed 2>/dev/null || true

#-------------------------------------------------------------------------------
# User Data Cleanup
#-------------------------------------------------------------------------------
log "==> Cleaning user data and history"

# Clean root user
sudo rm -f /root/.bash_history 2>/dev/null || true
sudo rm -f /root/.viminfo 2>/dev/null || true
sudo rm -rf /root/.cache 2>/dev/null || true

# Clean debian user
sudo rm -f /home/debian/.bash_history 2>/dev/null || true
sudo rm -f /home/debian/.viminfo 2>/dev/null || true
sudo rm -rf /home/debian/.cache 2>/dev/null || true

# Clear sudo timestamp
sudo rm -rf /var/db/sudo 2>/dev/null || true
sudo rm -rf /var/run/sudo 2>/dev/null || true

#-------------------------------------------------------------------------------
# Network Configuration Cleanup
#-------------------------------------------------------------------------------
log "==> Cleaning network configuration"

# Remove DHCP leases
sudo rm -f /var/lib/dhcp/*.leases 2>/dev/null || true

# Remove persistent network rules (for udev)
sudo rm -f /etc/udev/rules.d/70-persistent-net.rules 2>/dev/null || true
sudo rm -f /etc/udev/rules.d/75-persistent-net-generator.rules 2>/dev/null || true

#-------------------------------------------------------------------------------
# Disk Space Optimization (Optional - reduces template size)
#-------------------------------------------------------------------------------
log "==> Optimizing disk space"

# Zero out free space by default for better compression (takes 15-25min for 30GB disk)
# Set ZERO_DISK=false in Packer environment_vars to disable and speed up builds
ZERO_DISK="${ZERO_DISK:-true}"
if [ "$ZERO_DISK" = "true" ]; then
    log "==> Zeroing out free space (this improves template compression)"
    log "    Note: 'No space left on device' message is expected and normal"

    # Use dd with smaller block size for better progress
    sudo dd if=/dev/zero of=/EMPTY bs=1M status=progress 2>/dev/null || true
    sudo rm -f /EMPTY
else
    log "==> Skipping disk zeroing (ZERO_DISK=false)"
fi

#-------------------------------------------------------------------------------
# Final Sync
#-------------------------------------------------------------------------------
log "==> Syncing filesystem"
sudo sync
sleep 2
sudo sync

log "==> Template cleanup completed successfully"
log "==> VM is ready for template conversion"
