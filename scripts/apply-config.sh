#!/bin/bash
# Configuration Validator and Applier
# ====================================
# This script validates the capture configuration and optionally
# restarts the container to apply changes.
#
# Usage:
#   ./apply-config.sh [--apply] [--config <path>]
#
# Options:
#   --apply     Restart the container after validation
#   --config    Path to configuration file (default: ./config/capture-config.yaml)

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Default values
CONFIG_FILE="./config/capture-config.yaml"
APPLY_CHANGES=false
CONTAINER_NAME="packet-capture"

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --apply)
            APPLY_CHANGES=true
            shift
            ;;
        --config)
            CONFIG_FILE="$2"
            shift 2
            ;;
        --container)
            CONTAINER_NAME="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--apply] [--config <path>] [--container <name>]"
            echo ""
            echo "Options:"
            echo "  --apply       Restart container after validation"
            echo "  --config      Path to config file (default: ./config/capture-config.yaml)"
            echo "  --container   Container name (default: packet-capture)"
            exit 0
            ;;
        *)
            echo -e "${RED}Unknown option: $1${NC}"
            exit 1
            ;;
    esac
done

echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}Packet Capture Configuration Validator${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""

# Check if yq is installed
check_yq() {
    if command -v yq &> /dev/null; then
        return 0
    fi

    echo -e "${YELLOW}[WARN]${NC} yq not found locally. Checking via Docker..."

    if docker run --rm mikefarah/yq --version &> /dev/null; then
        # Create wrapper function
        yq() {
            docker run --rm -v "$(pwd):/workdir" mikefarah/yq "$@"
        }
        export -f yq
        return 0
    fi

    echo -e "${RED}[ERROR]${NC} yq is required for validation. Install with:"
    echo "  - Linux: sudo apt install yq  OR  snap install yq"
    echo "  - macOS: brew install yq"
    echo "  - Docker: docker pull mikefarah/yq"
    return 1
}

# Validate configuration file
validate_config() {
    local config="$1"
    local errors=0

    echo -e "${BLUE}[CHECK]${NC} Configuration file: $config"

    # Check file exists
    if [ ! -f "$config" ]; then
        echo -e "${RED}[ERROR]${NC} Configuration file not found: $config"
        return 1
    fi
    echo -e "${GREEN}[OK]${NC} File exists"

    # Validate YAML syntax
    if ! yq eval '.' "$config" > /dev/null 2>&1; then
        echo -e "${RED}[ERROR]${NC} Invalid YAML syntax"
        yq eval '.' "$config" 2>&1 | head -5
        return 1
    fi
    echo -e "${GREEN}[OK]${NC} YAML syntax valid"

    # Check required sections
    echo ""
    echo -e "${BLUE}[CHECK]${NC} Required sections..."

    # Check interfaces section
    local iface_count=$(yq eval '.interfaces | length' "$config" 2>/dev/null || echo "0")
    if [ "$iface_count" == "0" ] || [ "$iface_count" == "null" ]; then
        echo -e "${YELLOW}[WARN]${NC} No interfaces defined - will use default (any)"
    else
        echo -e "${GREEN}[OK]${NC} Found $iface_count interface(s) configured"

        # Validate each interface
        for ((i=0; i<iface_count; i++)); do
            local name=$(yq eval ".interfaces[$i].name" "$config")
            local enabled=$(yq eval ".interfaces[$i].enabled" "$config")
            local filter=$(yq eval ".interfaces[$i].filter" "$config")

            if [ "$name" == "null" ] || [ -z "$name" ]; then
                echo -e "${RED}[ERROR]${NC} Interface $i: missing 'name' field"
                ((errors++))
            else
                local status="disabled"
                [ "$enabled" == "true" ] && status="enabled"
                echo -e "  - ${name}: ${status}"

                # Validate BPF filter syntax if provided
                if [ "$filter" != "null" ] && [ -n "$filter" ]; then
                    if command -v tcpdump &> /dev/null; then
                        if ! tcpdump -d "$filter" > /dev/null 2>&1; then
                            echo -e "${RED}[ERROR]${NC}   Invalid BPF filter: $filter"
                            ((errors++))
                        fi
                    fi
                fi
            fi
        done
    fi

    # Check rotation settings
    echo ""
    echo -e "${BLUE}[CHECK]${NC} Rotation settings..."
    local rotation_type=$(yq eval '.capture.rotation.type' "$config" 2>/dev/null)

    case "$rotation_type" in
        time)
            local interval=$(yq eval '.capture.rotation.interval_seconds' "$config" 2>/dev/null)
            if [ "$interval" == "null" ] || [ -z "$interval" ]; then
                echo -e "${YELLOW}[WARN]${NC} time rotation without interval_seconds, using default (3600)"
            else
                echo -e "${GREEN}[OK]${NC} Time-based rotation every ${interval}s"
            fi
            ;;
        size)
            local size=$(yq eval '.capture.rotation.size_mb' "$config" 2>/dev/null)
            if [ "$size" == "null" ] || [ -z "$size" ]; then
                echo -e "${YELLOW}[WARN]${NC} size rotation without size_mb, using default (100)"
            else
                echo -e "${GREEN}[OK]${NC} Size-based rotation at ${size}MB"
            fi
            ;;
        none|null|"")
            echo -e "${YELLOW}[WARN]${NC} No rotation configured - single file capture"
            ;;
        *)
            echo -e "${RED}[ERROR]${NC} Unknown rotation type: $rotation_type"
            ((errors++))
            ;;
    esac

    # Check max_files
    local max_files=$(yq eval '.capture.rotation.max_files' "$config" 2>/dev/null)
    if [ "$max_files" != "null" ] && [ "$max_files" != "0" ] && [ -n "$max_files" ]; then
        echo -e "${GREEN}[OK]${NC} Max files limit: $max_files"
    else
        echo -e "${YELLOW}[WARN]${NC} No max_files limit - disk may fill up"
    fi

    # Check limits
    echo ""
    echo -e "${BLUE}[CHECK]${NC} Capture limits..."
    local duration=$(yq eval '.capture.limits.duration_seconds' "$config" 2>/dev/null)
    local packet_count=$(yq eval '.capture.limits.packet_count' "$config" 2>/dev/null)

    if [ "$duration" != "null" ] && [ "$duration" != "0" ] && [ -n "$duration" ]; then
        echo -e "${GREEN}[OK]${NC} Duration limit: ${duration}s"
    else
        echo -e "${BLUE}[INFO]${NC} No duration limit (runs until stopped)"
    fi

    if [ "$packet_count" != "null" ] && [ "$packet_count" != "0" ] && [ -n "$packet_count" ]; then
        echo -e "${GREEN}[OK]${NC} Packet count limit: $packet_count"
    fi

    echo ""
    if [ $errors -gt 0 ]; then
        echo -e "${RED}[FAILED]${NC} Validation completed with $errors error(s)"
        return 1
    else
        echo -e "${GREEN}[PASSED]${NC} Configuration validation successful"
        return 0
    fi
}

# Restart container
restart_container() {
    echo ""
    echo -e "${BLUE}[ACTION]${NC} Restarting container: $CONTAINER_NAME"

    if docker compose ps --services 2>/dev/null | grep -q "packet-capture"; then
        echo "Using docker compose..."
        docker compose restart
    elif docker ps -a --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
        echo "Using docker restart..."
        docker restart "$CONTAINER_NAME"
    else
        echo -e "${YELLOW}[WARN]${NC} Container not found. Start with: docker compose up -d"
        return 1
    fi

    echo -e "${GREEN}[OK]${NC} Container restarted"
}

# Main
main() {
    check_yq || exit 1

    validate_config "$CONFIG_FILE"
    validation_result=$?

    if [ $validation_result -eq 0 ] && [ "$APPLY_CHANGES" == "true" ]; then
        restart_container
    elif [ $validation_result -ne 0 ]; then
        echo ""
        echo -e "${RED}Fix configuration errors before applying${NC}"
        exit 1
    fi
}

main "$@"
