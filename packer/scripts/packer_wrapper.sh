#!/bin/bash
#===============================================================================
# Packer Build Wrapper Script
# Purpose: Simplified interface for building Debian VM templates
# Supports: debian12, debian13
#===============================================================================

set -euo pipefail

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"   # packer/
REPO_ROOT="$(dirname "$PROJECT_DIR")"    # repo root

# Default values
CONFIG_DIR="${PROJECT_DIR}/configs"
PROFILES_DIR="${CONFIG_DIR}/profiles"
LOG_DIR="${REPO_ROOT}/outputs/logs"
SSH_KEY_DIR="${REPO_ROOT}/outputs/ssh_keys"
TEMPLATE_NAME=""
DEBUG=false
VALIDATE_ONLY=false

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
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

# Create required directories
mkdir -p "$LOG_DIR"
mkdir -p "$SSH_KEY_DIR"
chmod 700 "$SSH_KEY_DIR"

# Help function
show_help() {
    cat << EOF
Packer Build Wrapper for Debian VM Templates
=============================================

Usage: $0 [OPTIONS]

Options:
  -t, --template PROFILE    Template profile to build (required)
                            Available: debian12, debian13
  -d, --debug               Enable Packer debug mode
  -v, --validate            Validate configuration only (no build)
  -l, --list                List available profiles
  -h, --help                Show this help message

Environment variables required:
  VSPHERE_PASSWORD          vCenter password
  TEMPLATE_PASSWORD         Template OS password (for debian user)

Examples:
  $0 -t debian12            Build Debian 12 template
  $0 -t debian13            Build Debian 13 template
  $0 -t debian12 -d         Build Debian 12 with debug output
  $0 -t debian13 -v         Validate Debian 13 configuration
  $0 -l                     List available profiles

EOF
}

# List available profiles
list_profiles() {
    echo "Available Profiles:"
    echo "==================="
    for profile_file in "$PROFILES_DIR"/*.pkrvars.json; do
        if [ -f "$profile_file" ]; then
            profile_name=$(basename "$profile_file" .pkrvars.json)
            version=$(jq -r '.iso_version // "unknown"' "$profile_file")
            echo "  - $profile_name (Debian $version)"
        fi
    done
    echo ""
    echo "Use: $0 -t <profile_name> to build"
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -t|--template)
            TEMPLATE_NAME="$2"
            shift 2
            ;;
        -d|--debug)
            DEBUG=true
            shift
            ;;
        -v|--validate)
            VALIDATE_ONLY=true
            shift
            ;;
        -l|--list)
            list_profiles
            exit 0
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

# Check if template was specified
if [ -z "$TEMPLATE_NAME" ]; then
    log_error "Template profile not specified"
    echo ""
    show_help
    exit 1
fi

# Validate profile exists
PROFILE_FILE="${PROFILES_DIR}/${TEMPLATE_NAME}.pkrvars.json"
if [ ! -f "$PROFILE_FILE" ]; then
    log_error "Profile not found: $TEMPLATE_NAME"
    echo ""
    list_profiles
    exit 1
fi

# Check required environment variables
if [ -z "${VSPHERE_PASSWORD:-}" ]; then
    log_error "VSPHERE_PASSWORD environment variable not set"
    exit 1
fi

if [ -z "${TEMPLATE_PASSWORD:-}" ]; then
    log_error "TEMPLATE_PASSWORD environment variable not set"
    exit 1
fi

# Set timestamp for log files
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="${LOG_DIR}/${TEMPLATE_NAME}_${TIMESTAMP}.log"

log_info "Starting Packer build for profile: $TEMPLATE_NAME"
log_info "Profile file: $PROFILE_FILE"
log_info "Log file: $LOG_FILE"

# Change to project directory
cd "$PROJECT_DIR"

# Initialize Packer plugins
log_info "Initializing Packer plugins..."
if ! packer init packer.pkr.hcl; then
    log_error "Failed to initialize Packer plugins"
    exit 1
fi

# Build packer command
PACKER_ARGS=(
    "-var-file=${PROFILE_FILE}"
    "-var" "vcenter_password=${VSPHERE_PASSWORD}"
    "-var" "ssh_password=${TEMPLATE_PASSWORD}"
)

# Add debug mode if requested
if [ "$DEBUG" = true ]; then
    export PACKER_LOG=1
    export PACKER_LOG_PATH="$LOG_FILE"
    log_info "Debug mode enabled - verbose logging to $LOG_FILE"
fi

# Validate only mode
if [ "$VALIDATE_ONLY" = true ]; then
    log_info "Validating configuration..."
    if packer validate "${PACKER_ARGS[@]}" packer.pkr.hcl; then
        log_info "Configuration is valid!"
        exit 0
    else
        log_error "Configuration validation failed"
        exit 1
    fi
fi

# Run packer build
log_info "Building template (this may take 15-30 minutes)..."
echo ""

# Build only the specific profile
PACKER_ARGS+=("-only=${TEMPLATE_NAME}.*")

if packer build -force "${PACKER_ARGS[@]}" packer.pkr.hcl 2>&1 | tee "$LOG_FILE"; then
    echo ""
    log_info "Build completed successfully!"
    log_info "Log file: $LOG_FILE"

    # Show SSH key location
    if [ -f "${SSH_KEY_DIR}/latest_state_id.txt" ]; then
        STATE_ID=$(cat "${SSH_KEY_DIR}/latest_state_id.txt")
        log_info "SSH Keys: ${SSH_KEY_DIR}/${TEMPLATE_NAME}-id_${STATE_ID}"
    fi
else
    echo ""
    log_error "Build failed! Check log file: $LOG_FILE"
    exit 1
fi
