#!/bin/bash
#===============================================================================
# Debian Base Setup Script
# Purpose: Configure base system packages and settings for VM template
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

# Ensure noninteractive mode for all apt operations
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true
export APT_LISTCHANGES_FRONTEND=none

# Pre-configure debconf to prevent any prompts
log "==> Configuring debconf for noninteractive operation"
echo 'debconf debconf/frontend select Noninteractive' | sudo debconf-set-selections
echo 'debconf debconf/priority select critical' | sudo debconf-set-selections

# Configure apt to never prompt
log "==> Configuring apt for noninteractive operation"
sudo tee /etc/apt/apt.conf.d/99noninteractive > /dev/null << 'EOF'
APT::Get::Assume-Yes "true";
APT::Get::allow-unauthenticated "false";
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Dpkg::Options {
   "--force-confdef";
   "--force-confold";
}
EOF

# Wait for any existing apt processes to finish
log "==> Waiting for apt locks to be released"
WAIT_COUNT=0
while sudo fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || \
      sudo fuser /var/lib/apt/lists/lock >/dev/null 2>&1 || \
      sudo fuser /var/cache/apt/archives/lock >/dev/null 2>&1; do
    if [ $WAIT_COUNT -ge 60 ]; then
        error_exit "Timed out waiting for apt locks after 60 seconds"
    fi
    log "Waiting for apt locks... ($WAIT_COUNT/60)"
    sleep 1
    ((WAIT_COUNT++))
done

log "==> Ensuring trixie-security repository is configured"
# The preseed skips the security repo during install because it isn't always
# reachable mid-install for trixie. Append it now so unattended-upgrades and
# subsequent apt runs pull security fixes.
SECURITY_LINE="deb http://security.debian.org/debian-security trixie-security main"
if ! grep -Fxq "$SECURITY_LINE" /etc/apt/sources.list; then
    echo "$SECURITY_LINE" | sudo tee -a /etc/apt/sources.list > /dev/null
fi

log "==> Updating package lists"
sudo apt-get update -qq || error_exit "Failed to update package lists"

log "==> Upgrading system packages"
sudo apt-get -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    dist-upgrade || error_exit "Failed to upgrade packages"

log "==> Installing essential packages"
PACKAGES=(
    # Core utilities
    apt-transport-https
    ca-certificates
    curl
    wget
    gnupg
    lsb-release
    software-properties-common
    # Development and scripting
    python3
    python3-pip
    vim
    jq
    git
    # System utilities
    tmux
    htop
    net-tools
    unzip
    rsync
    # Security
    fail2ban
    ufw
    unattended-upgrades
    apt-listchanges
    # VMware integration
    open-vm-tools
    # Auto-grow root partition + filesystem on first boot when the VM disk
    # is provisioned larger than the template image. cloud-initramfs-growroot
    # grows the partition from initramfs; the x-systemd.growfs fstab flag
    # (added below) grows the filesystem on mount. Without this, VMs stay
    # pinned to the Packer template's 30 GB even when Terraform allocates
    # 100 GB of disk.
    cloud-initramfs-growroot
    cloud-guest-utils
    parted
)

for pkg in "${PACKAGES[@]}"; do
    log "Installing: $pkg"
    if ! sudo apt-get install -y -qq "$pkg" 2>/dev/null; then
        log "Warning: Failed to install $pkg, continuing..."
    fi
done

log "==> Configuring VMware Tools"
# Ensure open-vm-tools is properly configured
if systemctl list-unit-files | grep -q open-vm-tools; then
    sudo systemctl stop open-vm-tools.service 2>/dev/null || true
    sudo systemctl enable open-vm-tools.service 2>/dev/null || true
    sudo systemctl start open-vm-tools.service 2>/dev/null || true

    if sudo systemctl is-active --quiet open-vm-tools.service; then
        log "VMware Tools service is running"
    else
        log "Warning: VMware Tools service not running (may start after reboot)"
    fi
else
    log "Warning: open-vm-tools service not found"
fi

log "==> Enabling filesystem auto-grow on root mount"
# Add x-systemd.growfs to the / entry in fstab so ext4 resizes itself on
# mount. Paired with cloud-initramfs-growroot (grows the partition), this
# makes the root fs fill whatever disk size vSphere/Terraform provisions.
# Idempotent: only adds the option if it isn't already present.
if ! grep -E '^[^#]*\s/\s+ext4\s+.*x-systemd\.growfs' /etc/fstab >/dev/null; then
    sudo sed -i -E 's|^([^#]\S+\s+/\s+ext4\s+)(\S+)|\1\2,x-systemd.growfs|' /etc/fstab
    log "Added x-systemd.growfs to root fstab entry"
else
    log "x-systemd.growfs already present on root fstab entry"
fi

log "==> Configuring sudo access"
echo "debian ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/debian > /dev/null
sudo chmod 440 /etc/sudoers.d/debian
sudo visudo -c || error_exit "Sudoers configuration is invalid"

log "==> Configuring timezone and NTP"
sudo timedatectl set-timezone UTC || log "Warning: Could not set timezone"
sudo systemctl enable systemd-timesyncd 2>/dev/null || true
sudo systemctl start systemd-timesyncd 2>/dev/null || true

log "==> Configuring unattended-upgrades"
sudo tee /etc/apt/apt.conf.d/20auto-upgrades > /dev/null << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

log "==> Adding environment settings"
{
    echo "DEBIAN_FRONTEND=noninteractive"
    echo "DEBCONF_NONINTERACTIVE_SEEN=true"
} | sudo tee -a /etc/environment > /dev/null

log "==> Configuring fail2ban"
if systemctl list-unit-files | grep -q fail2ban; then
    sudo systemctl enable fail2ban 2>/dev/null || true
    sudo systemctl start fail2ban 2>/dev/null || true
fi

log "==> Base setup completed successfully"
