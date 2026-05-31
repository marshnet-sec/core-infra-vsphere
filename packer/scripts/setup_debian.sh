#!/bin/bash
#===============================================================================
# Interactive Debian Template Setup Script
# Purpose: Configure and build Debian VM templates interactively
# Supports: Debian 12 (Bookworm), Debian 13 (Trixie)
#===============================================================================

set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
REPO_ROOT="$(dirname "$PROJECT_DIR")"

# Configuration paths
CONFIG_DIR="${PROJECT_DIR}/configs"
PROFILES_DIR="${CONFIG_DIR}/profiles"
MODULES_DIR="${PROJECT_DIR}/modules"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_header() {
    echo ""
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""
}

# Cleanup function
cleanup_vars() {
    log_info "Cleaning up environment variables..."
    unset VSPHERE_PASSWORD 2>/dev/null || true
    unset TEMPLATE_PASSWORD 2>/dev/null || true
    unset PASSWORD1 2>/dev/null || true
    unset PASSWORD2 2>/dev/null || true
    unset HASH 2>/dev/null || true
    log_info "Environment cleaned"
}

# Set trap for cleanup
trap cleanup_vars EXIT

#===============================================================================
# vsphere.env — required before any build
#===============================================================================

VSPHERE_ENV="${REPO_ROOT}/vsphere.env"
VSPHERE_EXAMPLE="${REPO_ROOT}/vsphere.env.example"

if [ ! -f "$VSPHERE_ENV" ]; then
    if [ -f "$VSPHERE_EXAMPLE" ]; then
        cp "$VSPHERE_EXAMPLE" "$VSPHERE_ENV"
        log_warn "vsphere.env was missing — created from vsphere.env.example."
        log_warn "Edit ${VSPHERE_ENV} with your vSphere connection details, then re-run."
        exit 1
    else
        log_error "vsphere.env not found: ${VSPHERE_ENV}"
        log_error "Create it from vsphere.env.example in the repo root."
        exit 1
    fi
elif grep -q "your-" "$VSPHERE_ENV" 2>/dev/null; then
    log_warn "vsphere.env still contains placeholder values — edit it before building:"
    log_warn "  ${VSPHERE_ENV}"
fi

# Source vsphere.env so values are available for prompts and the summary
# shellcheck source=/dev/null
source "$VSPHERE_ENV"

# Pass through the HTTP IP variable for Packer (required when running from WSL).
# PACKER_HTTP_IP comes from vsphere.env; Packer reads it as PKR_VAR_http_ip.
export PKR_VAR_http_ip="${PACKER_HTTP_IP:-}"

#===============================================================================
# Sudo authentication — use read -s so echo is always suppressed, then cache
# credentials via sudo -S (stdin). All subsequent sudo calls use -n (no prompt).
#===============================================================================

if ! sudo -n true 2>/dev/null; then
    log_info "Some steps require sudo (UFW check, package installs)."
    # Read from /dev/tty directly — required for WSL where make's stdin is not
    # reliably wired to the terminal PTY. read -s handles echo suppression via
    # bash internals (tcsetattr), avoiding fragile manual stty manipulation.
    if [ ! -e /dev/tty ]; then
        log_error "No TTY available. Run this script directly, not through a pipe."
        exit 1
    fi
    printf "  Enter sudo password: " > /dev/tty
    IFS= read -rs _SUDO_PASS < /dev/tty
    printf '\n' > /dev/tty
    if ! printf '%s\n' "$_SUDO_PASS" | sudo -S true 2>/dev/null; then
        log_error "sudo authentication failed"
        unset _SUDO_PASS
        exit 1
    fi
    unset _SUDO_PASS
    log_info "sudo: authenticated"
fi

#===============================================================================
# Dependency Checks
#===============================================================================

log_header "Checking Dependencies"

# Check for required tools
check_dependency() {
    local cmd=$1
    local pkg=$2
    if ! command -v "$cmd" &> /dev/null; then
        log_warn "$cmd not found. Installing $pkg..."
        sudo -n apt-get update -qq
        sudo -n apt-get install -y "$pkg"
    else
        log_info "$cmd is available"
    fi
}

check_dependency "curl" "curl"
check_dependency "jq" "jq"
check_dependency "mkpasswd" "whois"

# Check for Packer
if ! command -v packer &> /dev/null; then
    log_warn "Packer not found. Installing..."

    # Add HashiCorp GPG key
    curl -fsSL https://apt.releases.hashicorp.com/gpg | sudo -n gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg 2>/dev/null || true

    # Add HashiCorp repository
    echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" | \
        sudo -n tee /etc/apt/sources.list.d/hashicorp.list > /dev/null

    sudo -n apt-get update
    sudo -n apt-get install -y packer

    log_info "Packer installed successfully"
else
    log_info "Packer is available ($(packer version | head -n1))"
fi

# Check UFW firewall configuration
log_info "Checking UFW firewall configuration..."

if sudo -n ufw status > /dev/null 2>&1; then
    UFW_STATUS=$(sudo -n ufw status 2>/dev/null | head -n1)

    if [[ "$UFW_STATUS" == *"Status: active"* ]]; then
        log_info "UFW is active"

        # Check if Packer HTTP ports (8000-9000) are allowed
        if sudo -n ufw status numbered 2>/dev/null | grep -q "8000:9000/tcp"; then
            log_info "Packer HTTP server ports (8000-9000/tcp) are already allowed"
        else
            log_warn "Packer HTTP server ports (8000-9000/tcp) are NOT allowed in UFW"
            log_warn "This will cause installation to hang during provisioning!"
            echo ""
            read -rp "Add UFW rule to allow ports 8000-9000/tcp? (y/n): " ADD_RULE

            if [[ $ADD_RULE =~ ^[Yy]$ ]]; then
                sudo -n ufw allow 8000:9000/tcp comment "Packer HTTP server"
                log_info "UFW rule added successfully"
            else
                log_error "Build will likely fail without this rule. Exiting."
                exit 1
            fi
        fi
    else
        log_info "UFW is installed but not active"
    fi
else
    log_info "UFW not installed (firewall check skipped)"
fi

# Check Windows Firewall when running under WSL with mirrored networking.
# With mirrored networking the WSL instance shares the host IP, so inbound
# connections from ESXi VMs hit Windows Defender Firewall before reaching
# the Packer HTTP server process — UFW alone is not enough.
if grep -qi microsoft /proc/version 2>/dev/null && command -v powershell.exe &>/dev/null; then
    log_info "WSL detected — checking Windows Firewall for Packer HTTP ports (8000-9000)..."

    WIN_RULE=$(powershell.exe -NoProfile -Command \
        "Get-NetFirewallRule -DisplayName 'Packer HTTP Server' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Enabled" \
        2>/dev/null | tr -d '\r')

    if [[ "$WIN_RULE" == "True" ]]; then
        log_info "Windows Firewall rule for Packer HTTP ports already exists and is enabled"
    else
        log_warn "Windows Firewall inbound rule for ports 8000-9000 NOT found"
        log_warn "Without it, the build VM cannot fetch preseed.cfg and will hang!"
        echo ""
        read -rp "Add Windows Firewall rule now? (requires admin — answer n to add manually) (y/n): " ADD_WIN_RULE

        if [[ $ADD_WIN_RULE =~ ^[Yy]$ ]]; then
            powershell.exe -NoProfile -Command \
                "New-NetFirewallRule -DisplayName 'Packer HTTP Server' -Direction Inbound -Protocol TCP -LocalPort 8000-9000 -Action Allow -Profile Any" \
                > /dev/null 2>&1 && log_info "Windows Firewall rule added successfully" \
                || log_warn "Failed to add rule — run this in an elevated PowerShell and retry:
  New-NetFirewallRule -DisplayName 'Packer HTTP Server' -Direction Inbound -Protocol TCP -LocalPort 8000-9000 -Action Allow -Profile Any"
        else
            log_warn "Skipped. Add the rule manually in an elevated PowerShell before building:"
            log_warn "  New-NetFirewallRule -DisplayName 'Packer HTTP Server' -Direction Inbound -Protocol TCP -LocalPort 8000-9000 -Action Allow -Profile Any"
        fi
    fi
fi

#===============================================================================
# Profile Selection
#===============================================================================

log_header "Profile Selection"

echo "Available Profiles:"
echo "==================="
echo "  1. debian12 - Debian 12 (Bookworm) - Stable"
echo "  2. debian13 - Debian 13 (Trixie) - Latest Stable"
echo ""

while true; do
    read -p "Select profile (1 or 2): " PROFILE_CHOICE
    case $PROFILE_CHOICE in
        1)
            PROFILE="debian12"
            SUITE="bookworm"
            MAJOR_VERSION="12"
            break
            ;;
        2)
            PROFILE="debian13"
            SUITE="trixie"
            MAJOR_VERSION="13"
            break
            ;;
        *)
            log_error "Invalid selection. Please enter 1 or 2."
            ;;
    esac
done

log_info "Selected profile: $PROFILE ($SUITE)"

PROFILE_FILE="${PROFILES_DIR}/${PROFILE}.pkrvars.json"
PRESEED_TEMPLATE="${MODULES_DIR}/${PROFILE}/http/preseed.cfg.template"
PRESEED_FILE="${MODULES_DIR}/${PROFILE}/http/preseed.cfg"

# Verify files exist
if [ ! -f "$PROFILE_FILE" ]; then
    log_error "Profile file not found: $PROFILE_FILE"
    exit 1
fi

if [ ! -f "$PRESEED_TEMPLATE" ]; then
    log_error "Preseed template not found: $PRESEED_TEMPLATE"
    exit 1
fi

#===============================================================================
# vSphere Password
#===============================================================================

log_header "vSphere Authentication"

get_vsphere_password() {
    local vsphere_pw1 vsphere_pw2

    read -sp "Enter password for ${VSPHERE_USER:-vSphere user} on ${VSPHERE_SERVER:-vSphere}: " vsphere_pw1
    echo ""
    read -sp "Confirm vSphere password: " vsphere_pw2
    echo ""

    if [ "$vsphere_pw1" = "$vsphere_pw2" ]; then
        if [ -z "$vsphere_pw1" ]; then
            log_error "Password cannot be empty"
            return 1
        fi
        export VSPHERE_PASSWORD="$vsphere_pw1"
        log_info "vSphere password set successfully"
        return 0
    else
        log_error "Passwords do not match"
        return 1
    fi
}

while ! get_vsphere_password; do
    log_warn "Please try again..."
done

#===============================================================================
# Version Selection
#===============================================================================

log_header "Debian Version Selection"

# Function to get available versions from Debian mirrors
get_current_version() {
    local url="https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/"
    local version

    version=$(curl -s "$url" 2>/dev/null | grep -oP "debian-${MAJOR_VERSION}\.\d+\.\d+-amd64-netinst\.iso" | \
              sort -V | tail -n 1 | grep -oP '\d+\.\d+\.\d+')

    if [ -n "$version" ]; then
        echo "$version"
        return 0
    else
        return 1
    fi
}

# Function to validate version format
validate_version() {
    local version=$1
    if [[ $version =~ ^${MAJOR_VERSION}\.[0-9]+\.[0-9]+$ ]]; then
        return 0
    else
        log_error "Invalid version format. Expected: ${MAJOR_VERSION}.X.Y (e.g., ${MAJOR_VERSION}.2.0)"
        return 1
    fi
}

# Function to get ISO info for a version
get_iso_info() {
    local version=$1
    local current_url="https://cdimage.debian.org/debian-cd/current/amd64/iso-cd"
    local archive_url="https://cdimage.debian.org/cdimage/archive/${version}/amd64/iso-cd"
    local checksum=""
    local iso_url=""

    # Try current URL first
    checksum=$(curl -s "${current_url}/SHA256SUMS" 2>/dev/null | \
               grep "debian-${version}-amd64-netinst.iso" | cut -d' ' -f1)

    if [ -n "$checksum" ]; then
        iso_url="${current_url}/debian-${version}-amd64-netinst.iso"
        echo "${iso_url}|${checksum}"
        return 0
    fi

    # Try archive URL
    checksum=$(curl -s "${archive_url}/SHA256SUMS" 2>/dev/null | \
               grep "debian-${version}-amd64-netinst.iso" | cut -d' ' -f1)

    if [ -n "$checksum" ]; then
        iso_url="${archive_url}/debian-${version}-amd64-netinst.iso"
        echo "${iso_url}|${checksum}"
        return 0
    fi

    log_error "Could not find ISO for version ${version}"
    return 1
}

echo "Version Options:"
echo "================"
echo "  1. Use latest available version (recommended)"
echo "  2. Specify a specific version"
echo ""

read -p "Select option (1 or 2): " VERSION_CHOICE

case $VERSION_CHOICE in
    1)
        log_info "Detecting latest version for Debian ${MAJOR_VERSION}..."
        if SELECTED_VERSION=$(get_current_version); then
            log_info "Latest version detected: $SELECTED_VERSION"
            read -p "Continue with this version? (y/n): " CONFIRM
            if [[ ! $CONFIRM =~ ^[Yy]$ ]]; then
                log_info "Operation cancelled"
                exit 0
            fi
        else
            log_error "Could not detect latest version"
            exit 1
        fi
        ;;
    2)
        while true; do
            read -p "Enter specific version (e.g., ${MAJOR_VERSION}.2.0): " SELECTED_VERSION
            if validate_version "$SELECTED_VERSION"; then
                break
            fi
        done
        ;;
    *)
        log_error "Invalid option"
        exit 1
        ;;
esac

# Get ISO information
log_info "Fetching ISO information for version $SELECTED_VERSION..."
if ! ISO_INFO=$(get_iso_info "$SELECTED_VERSION"); then
    log_error "Failed to get ISO information"
    exit 1
fi

ISO_URL=$(echo "$ISO_INFO" | cut -d'|' -f1)
ISO_CHECKSUM=$(echo "$ISO_INFO" | cut -d'|' -f2)

log_info "ISO URL: $ISO_URL"
log_info "Checksum: $ISO_CHECKSUM"

#===============================================================================
# Template Password
#===============================================================================

log_header "Template User Password"

echo "This password will be used for the 'debian' user in the template."
echo ""

get_template_password() {
    local pw1 pw2

    read -sp "Enter password for debian user: " pw1
    echo ""
    read -sp "Confirm password: " pw2
    echo ""

    if [ "$pw1" = "$pw2" ]; then
        if [ -z "$pw1" ]; then
            log_error "Password cannot be empty"
            return 1
        fi
        export TEMPLATE_PASSWORD="$pw1"
        PASSWORD1="$pw1"
        log_info "Template password set successfully"
        return 0
    else
        log_error "Passwords do not match"
        return 1
    fi
}

while ! get_template_password; do
    log_warn "Please try again..."
done

# Generate password hash
log_info "Generating password hash..."
HASH=$(mkpasswd -m sha-512 "$PASSWORD1")

#===============================================================================
# Update Configuration Files
#===============================================================================

log_header "Updating Configuration"

# Update profile variable file
log_info "Updating profile: $PROFILE_FILE"

# Create temporary file with updates using jq
jq --arg url "$ISO_URL" \
   --arg checksum "sha256:$ISO_CHECKSUM" \
   --arg version "$SELECTED_VERSION" \
   --arg vmname "debian-${SELECTED_VERSION}-template" \
   '.iso_url = $url | .iso_checksum = $checksum | .iso_version = $version | .vm_name = $vmname' \
   "$PROFILE_FILE" > "${PROFILE_FILE}.tmp"

mv "${PROFILE_FILE}.tmp" "$PROFILE_FILE"

log_info "Updated profile variables:"
log_info "  - Version: $SELECTED_VERSION"
log_info "  - VM Name: debian-${SELECTED_VERSION}-template"

# Generate preseed.cfg from template — keeps the template clean in git
log_info "Generating preseed from template: $PRESEED_TEMPLATE"
sed "s|TEMPLATE_PASSWORD_HASH|${HASH}|g" "$PRESEED_TEMPLATE" > "$PRESEED_FILE"
log_info "Generated preseed.cfg with password hash"

#===============================================================================
# Build Confirmation
#===============================================================================

log_header "Build Configuration Summary"

echo "vSphere Server: ${VSPHERE_SERVER}"
echo "vSphere User:   ${VSPHERE_USER}"
echo "Datacenter:     ${VSPHERE_DATACENTER}"
echo "Datastore:      ${VSPHERE_DATASTORE}"
echo "Cluster:        ${VSPHERE_CLUSTER}"
echo "Network:        ${VSPHERE_NETWORK}"
echo ""
echo "Profile:        $PROFILE"
echo "Debian Version: $SELECTED_VERSION"
echo "Suite:          $SUITE"
echo "VM Name:        debian-${SELECTED_VERSION}-template"
echo "ISO URL:        $ISO_URL"
echo ""

read -p "Start the build now? (y/n): " BUILD_CONFIRM

if [[ ! $BUILD_CONFIRM =~ ^[Yy]$ ]]; then
    log_info "Build cancelled. Configuration files have been updated."
    log_info "To build later, run: ./scripts/packer_wrapper.sh -t $PROFILE"
    exit 0
fi

#===============================================================================
# Run Build
#===============================================================================

log_header "Starting Packer Build"

chmod +x "${SCRIPT_DIR}/packer_wrapper.sh"

if "${SCRIPT_DIR}/packer_wrapper.sh" -t "$PROFILE"; then
    log_info "Build completed successfully!"
    exit 0
else
    log_error "Build failed. Check the logs in outputs/logs/"
    exit 1
fi
