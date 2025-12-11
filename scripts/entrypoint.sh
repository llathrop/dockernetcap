#!/bin/bash
# Packet Capture Container Entrypoint
# This script initializes the capture environment, mounts remote storage,
# and starts the capture manager

set -e

# Colors for logging
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_debug() {
    echo -e "${BLUE}[DEBUG]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

# Default values
CONFIG_FILE="${CONFIG_FILE:-/config/capture-config.yaml}"
CAPTURE_DIR="${CAPTURE_DIR:-/captures}"

# Get configuration value with default
get_config() {
    local path="$1"
    local default="$2"

    if [ -f "${CONFIG_FILE}" ]; then
        value=$(yq eval "${path}" "${CONFIG_FILE}" 2>/dev/null)
        if [ "$value" != "null" ] && [ -n "$value" ]; then
            echo "$value"
            return
        fi
    fi
    echo "$default"
}

# Check if running with required capabilities
check_capabilities() {
    log_info "Checking capture capabilities..."

    # Try to run tcpdump with minimal capture to verify permissions
    if ! tcpdump -c 1 -w /dev/null 2>/dev/null; then
        log_error "Cannot capture packets. Ensure container has NET_RAW and NET_ADMIN capabilities."
        log_error "Run with: --cap-add=NET_RAW --cap-add=NET_ADMIN"
        return 1
    fi

    log_info "Capture capabilities verified"
    return 0
}

# Check if we can perform mount operations
check_mount_capabilities() {
    # Check if we're running privileged or have SYS_ADMIN
    if [ ! -w /proc/mounts ]; then
        # Try a test to see if we can mount
        if ! mount --version > /dev/null 2>&1; then
            return 1
        fi
    fi
    return 0
}

# Mount NFS share
mount_nfs() {
    local server=$(get_config ".storage.nfs.server" "")
    local path=$(get_config ".storage.nfs.path" "")
    local version=$(get_config ".storage.nfs.version" "")
    local options=$(get_config ".storage.nfs.options" "rw,soft,intr")
    local mount_point="${CAPTURE_DIR}"

    if [ -z "$server" ]; then
        log_error "NFS server not specified in configuration"
        return 1
    fi

    if [ -z "$path" ]; then
        log_error "NFS path not specified in configuration"
        return 1
    fi

    local mount_source="${server}:${path}"
    local mount_opts="${options}"

    # Add NFS version if specified
    if [ -n "$version" ]; then
        mount_opts="${mount_opts},nfsvers=${version}"
    fi

    log_info "Mounting NFS share: ${mount_source} -> ${mount_point}"
    log_debug "Mount options: ${mount_opts}"

    # Ensure mount point exists
    mkdir -p "${mount_point}"

    # Perform the mount
    if mount -t nfs -o "${mount_opts}" "${mount_source}" "${mount_point}"; then
        log_info "NFS mount successful"
        return 0
    else
        log_error "NFS mount failed"
        return 1
    fi
}

# Mount SMB/CIFS share
mount_smb() {
    local server=$(get_config ".storage.smb.server" "")
    local share=$(get_config ".storage.smb.share" "")
    local username=$(get_config ".storage.smb.username" "")
    local password=$(get_config ".storage.smb.password" "")
    local domain=$(get_config ".storage.smb.domain" "")
    local version=$(get_config ".storage.smb.version" "")
    local options=$(get_config ".storage.smb.options" "rw")
    local mount_point="${CAPTURE_DIR}"

    # Environment variables override config file (for security)
    [ -n "${MOUNT_USERNAME}" ] && username="${MOUNT_USERNAME}"
    [ -n "${MOUNT_PASSWORD}" ] && password="${MOUNT_PASSWORD}"
    [ -n "${MOUNT_DOMAIN}" ] && domain="${MOUNT_DOMAIN}"

    if [ -z "$server" ]; then
        log_error "SMB server not specified in configuration"
        return 1
    fi

    if [ -z "$share" ]; then
        log_error "SMB share not specified in configuration"
        return 1
    fi

    local mount_source="//${server}/${share}"
    local mount_opts="${options}"

    # Build credentials options
    if [ -n "$username" ]; then
        mount_opts="${mount_opts},username=${username}"
    else
        mount_opts="${mount_opts},guest"
    fi

    if [ -n "$password" ]; then
        mount_opts="${mount_opts},password=${password}"
    fi

    if [ -n "$domain" ]; then
        mount_opts="${mount_opts},domain=${domain}"
    fi

    # Add SMB version if specified
    if [ -n "$version" ]; then
        mount_opts="${mount_opts},vers=${version}"
    fi

    log_info "Mounting SMB share: ${mount_source} -> ${mount_point}"
    log_debug "Mount options: ${mount_opts/password=*/password=***}"  # Hide password in logs

    # Ensure mount point exists
    mkdir -p "${mount_point}"

    # Perform the mount
    if mount -t cifs -o "${mount_opts}" "${mount_source}" "${mount_point}"; then
        log_info "SMB mount successful"
        return 0
    else
        log_error "SMB mount failed"
        return 1
    fi
}

# Setup storage based on configuration
setup_storage() {
    local storage_type=$(get_config ".storage.type" "none")
    local retry_attempts=$(get_config ".storage.retry.attempts" "3")
    local retry_delay=$(get_config ".storage.retry.delay_seconds" "5")

    log_info "Storage type: ${storage_type}"

    case "$storage_type" in
        none|local)
            log_info "Using local/mounted storage (no automatic mount)"
            return 0
            ;;
        nfs)
            log_info "Configuring NFS storage..."
            if ! check_mount_capabilities; then
                log_error "Container lacks mount capabilities. Run with --privileged or --cap-add=SYS_ADMIN"
                return 1
            fi
            ;;
        smb|cifs)
            log_info "Configuring SMB/CIFS storage..."
            if ! check_mount_capabilities; then
                log_error "Container lacks mount capabilities. Run with --privileged or --cap-add=SYS_ADMIN"
                return 1
            fi
            ;;
        *)
            log_error "Unknown storage type: ${storage_type}"
            log_error "Valid types: none, local, nfs, smb"
            return 1
            ;;
    esac

    # Attempt mount with retries
    local attempt=1
    while [ $attempt -le $retry_attempts ]; do
        log_info "Mount attempt ${attempt}/${retry_attempts}..."

        case "$storage_type" in
            nfs)
                if mount_nfs; then
                    return 0
                fi
                ;;
            smb|cifs)
                if mount_smb; then
                    return 0
                fi
                ;;
        esac

        if [ $attempt -lt $retry_attempts ]; then
            log_warn "Mount failed, retrying in ${retry_delay} seconds..."
            sleep "$retry_delay"
        fi

        ((attempt++))
    done

    log_error "All mount attempts failed"
    return 1
}

# Verify capture directory is writable
check_capture_dir() {
    log_info "Checking capture directory: ${CAPTURE_DIR}"

    if [ ! -d "${CAPTURE_DIR}" ]; then
        log_warn "Capture directory does not exist, creating: ${CAPTURE_DIR}"
        mkdir -p "${CAPTURE_DIR}"
    fi

    if [ ! -w "${CAPTURE_DIR}" ]; then
        log_error "Capture directory is not writable: ${CAPTURE_DIR}"
        return 1
    fi

    # Test write capability
    local test_file="${CAPTURE_DIR}/.write_test_$$"
    if ! touch "$test_file" 2>/dev/null; then
        log_error "Cannot write to capture directory: ${CAPTURE_DIR}"
        return 1
    fi
    rm -f "$test_file"

    log_info "Capture directory is ready"
    return 0
}

# Check if configuration file exists
check_config() {
    log_info "Checking configuration file: ${CONFIG_FILE}"

    if [ ! -f "${CONFIG_FILE}" ]; then
        log_warn "Configuration file not found: ${CONFIG_FILE}"
        log_warn "Using default configuration (capture all on 'any' interface)"
        return 1
    fi

    # Validate YAML syntax
    if ! yq eval '.' "${CONFIG_FILE}" > /dev/null 2>&1; then
        log_error "Invalid YAML in configuration file: ${CONFIG_FILE}"
        return 2
    fi

    log_info "Configuration file validated"
    return 0
}

# List available interfaces
list_interfaces() {
    log_info "Available network interfaces:"
    ip link show 2>/dev/null | grep -E '^[0-9]+:' | awk -F': ' '{print "  - " $2}' || \
        tcpdump --list-interfaces 2>/dev/null | sed 's/^/  /'
}

# Cleanup on exit
cleanup() {
    log_info "Performing cleanup..."

    # Unmount if we mounted something
    local storage_type=$(get_config ".storage.type" "none")
    if [ "$storage_type" != "none" ] && [ "$storage_type" != "local" ]; then
        if mountpoint -q "${CAPTURE_DIR}" 2>/dev/null; then
            log_info "Syncing data to remote storage..."
            sync
            sleep 1  # Brief pause to ensure sync completes
            log_info "Unmounting ${CAPTURE_DIR}..."
            umount "${CAPTURE_DIR}" 2>/dev/null || log_warn "Unmount failed (may have active files)"
        fi
    fi

    log_info "Cleanup complete"
}

# Set up cleanup trap
trap cleanup EXIT

# Main entry point
main() {
    log_info "=========================================="
    log_info "Packet Capture Container Starting"
    log_info "=========================================="

    # Check config file first (needed for storage setup)
    config_status=0
    check_config || config_status=$?

    if [ $config_status -eq 2 ]; then
        # Invalid YAML is a fatal error
        exit 1
    fi

    # Setup storage (mount remote filesystem if configured)
    if [ $config_status -eq 0 ]; then
        setup_storage || exit 1
    fi

    # Verify capture directory is ready
    check_capture_dir || exit 1

    # List available interfaces
    list_interfaces

    # Check capabilities (may fail in some environments, continue anyway)
    check_capabilities || log_warn "Capability check failed, attempting to continue..."

    log_info "Starting capture manager..."
    log_info "=========================================="

    # Execute capture manager
    exec /scripts/capture-manager.sh
}

main "$@"
