#!/bin/bash
# Capture Manager - Manages tcpdump capture processes
# Stage 1: Basic single-interface capture (will be enhanced in Stage 3)

set -e

# Colors for logging
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() {
    echo -e "${GREEN}[CAPTURE]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_warn() {
    echo -e "${YELLOW}[CAPTURE]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_error() {
    echo -e "${RED}[CAPTURE]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_debug() {
    echo -e "${BLUE}[DEBUG]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

# Default values
CONFIG_FILE="${CONFIG_FILE:-/config/capture-config.yaml}"
CAPTURE_DIR="${CAPTURE_DIR:-/captures}"

# Global variables for process management
declare -A CAPTURE_PIDS
declare -A DURATION_COMPLETED  # Track interfaces that completed by duration
SHUTDOWN_REQUESTED=false
GLOBAL_DURATION=0  # Global duration for single-run mode

# Signal handler for graceful shutdown
shutdown_handler() {
    log_info "Shutdown signal received, stopping captures..."
    SHUTDOWN_REQUESTED=true

    # Kill all capture processes
    for iface in "${!CAPTURE_PIDS[@]}"; do
        pid=${CAPTURE_PIDS[$iface]}
        if kill -0 "$pid" 2>/dev/null; then
            log_info "Stopping capture on $iface (PID: $pid)"
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done

    # Wait for processes to terminate
    sleep 2

    # Force kill if still running
    for iface in "${!CAPTURE_PIDS[@]}"; do
        pid=${CAPTURE_PIDS[$iface]}
        if kill -0 "$pid" 2>/dev/null; then
            log_warn "Force killing capture on $iface (PID: $pid)"
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done

    log_info "All captures stopped"
    exit 0
}

# Set up signal handlers
trap shutdown_handler SIGTERM SIGINT SIGHUP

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

# Get number of interfaces configured
get_interface_count() {
    if [ -f "${CONFIG_FILE}" ]; then
        yq eval '.interfaces | length' "${CONFIG_FILE}" 2>/dev/null || echo "0"
    else
        echo "0"
    fi
}

# Build tcpdump command for an interface
build_tcpdump_cmd() {
    local iface="$1"
    local filter="$2"
    local output_file="$3"
    local snaplen="$4"
    local buffer_kb="$5"
    local rotation_type="$6"
    local rotation_interval="$7"
    local rotation_size="$8"
    local max_files="$9"
    local duration="${10}"
    local packet_count="${11}"

    local cmd="tcpdump -i ${iface} -w ${output_file}"

    # Snapshot length
    if [ -n "$snaplen" ] && [ "$snaplen" != "0" ]; then
        cmd+=" -s ${snaplen}"
    fi

    # Buffer size (in KB, tcpdump -B expects KiB)
    if [ -n "$buffer_kb" ] && [ "$buffer_kb" != "0" ]; then
        cmd+=" -B ${buffer_kb}"
    fi

    # Rotation settings
    case "$rotation_type" in
        time)
            if [ -n "$rotation_interval" ] && [ "$rotation_interval" != "0" ]; then
                cmd+=" -G ${rotation_interval}"
            fi
            ;;
        size)
            if [ -n "$rotation_size" ] && [ "$rotation_size" != "0" ]; then
                cmd+=" -C ${rotation_size}"
            fi
            ;;
    esac

    # Max files (works with both -G and -C)
    if [ -n "$max_files" ] && [ "$max_files" != "0" ]; then
        cmd+=" -W ${max_files}"
    fi

    # Duration limit
    if [ -n "$duration" ] && [ "$duration" != "0" ]; then
        # tcpdump doesn't have native duration, we'll handle this differently
        :
    fi

    # Packet count limit
    if [ -n "$packet_count" ] && [ "$packet_count" != "0" ]; then
        cmd+=" -c ${packet_count}"
    fi

    # Add filter at the end
    if [ -n "$filter" ] && [ "$filter" != "null" ]; then
        cmd+=" ${filter}"
    fi

    echo "$cmd"
}

# Generate output filename
generate_output_file() {
    local iface="$1"
    local prefix="$2"
    local timestamp_format="$3"

    # Clean interface name (replace special chars)
    local clean_iface=$(echo "$iface" | tr -c 'a-zA-Z0-9' '_')

    # Generate timestamp
    local timestamp=$(date +"${timestamp_format}")

    # For rotation, tcpdump needs a strftime pattern in the filename
    echo "${CAPTURE_DIR}/${prefix}_${clean_iface}_%Y%m%d_%H%M%S.pcap"
}

# Start capture for a single interface
start_capture() {
    local index="$1"

    # Get interface configuration
    local iface=$(get_config ".interfaces[${index}].name" "any")
    local enabled=$(get_config ".interfaces[${index}].enabled" "true")
    local filter=$(get_config ".interfaces[${index}].filter" "")

    # Check if enabled
    if [ "$enabled" != "true" ]; then
        log_info "Interface ${iface} is disabled, skipping"
        return
    fi

    # Get options (per-interface or global)
    local snaplen=$(get_config ".interfaces[${index}].options.snaplen" "$(get_config '.capture.options.snaplen' '262144')")
    local buffer_kb=$(get_config ".interfaces[${index}].options.buffer_size" "$(get_config '.capture.options.buffer_size' '4096')")

    # Get rotation settings
    local rotation_type=$(get_config ".capture.rotation.type" "none")
    local rotation_interval=$(get_config ".capture.rotation.interval_seconds" "3600")
    local rotation_size=$(get_config ".capture.rotation.size_mb" "100")
    local max_files=$(get_config ".capture.rotation.max_files" "0")

    # Get limits
    local duration=$(get_config ".capture.limits.duration_seconds" "0")
    local packet_count=$(get_config ".capture.limits.packet_count" "0")

    # Get output settings
    local prefix=$(get_config ".output.file_prefix" "capture")
    local timestamp_format=$(get_config ".output.timestamp_format" "%Y%m%d_%H%M%S")

    # Generate output filename
    local output_file=$(generate_output_file "$iface" "$prefix" "$timestamp_format")

    # Build tcpdump command
    local cmd=$(build_tcpdump_cmd "$iface" "$filter" "$output_file" \
        "$snaplen" "$buffer_kb" "$rotation_type" "$rotation_interval" \
        "$rotation_size" "$max_files" "$duration" "$packet_count")

    log_info "Starting capture on ${iface}"
    log_debug "Command: ${cmd}"

    # Start tcpdump in background
    eval "${cmd}" &
    local pid=$!
    CAPTURE_PIDS[$iface]=$pid

    log_info "Capture started on ${iface} (PID: ${pid})"

    # If duration is set, schedule graceful stop
    if [ -n "$duration" ] && [ "$duration" != "0" ]; then
        GLOBAL_DURATION=$duration
        (
            sleep "$duration"
            if kill -0 "$pid" 2>/dev/null; then
                log_info "Duration limit reached for ${iface}, stopping capture"
                # Mark as duration-completed before killing
                echo "$iface" >> /tmp/duration_completed
                sync  # Ensure file is written
                kill -TERM "$pid" 2>/dev/null || true
            fi
        ) &
    fi
}

# Run default capture (no config file)
run_default_capture() {
    log_warn "No configuration file found, running default capture"
    log_info "Capturing on 'any' interface to ${CAPTURE_DIR}/capture_any_%Y%m%d_%H%M%S.pcap"

    local output_file="${CAPTURE_DIR}/capture_any_%Y%m%d_%H%M%S.pcap"

    tcpdump -i any -w "$output_file" -G 3600 &
    local pid=$!
    CAPTURE_PIDS["any"]=$pid

    log_info "Default capture started (PID: ${pid})"
}

# Check if interface was completed by duration timer
is_duration_completed() {
    local iface="$1"
    if [ -f /tmp/duration_completed ]; then
        grep -q "^${iface}$" /tmp/duration_completed 2>/dev/null
        return $?
    fi
    return 1
}

# Monitor running captures
monitor_captures() {
    local restart_on_failure=$(get_config ".capture.behavior.restart_on_failure" "true")

    while [ "$SHUTDOWN_REQUESTED" != "true" ]; do
        for iface in "${!CAPTURE_PIDS[@]}"; do
            pid=${CAPTURE_PIDS[$iface]}

            # Check if process is still running
            if ! kill -0 "$pid" 2>/dev/null; then
                # Process has exited - don't use wait as it may block on other background jobs

                if [ "$SHUTDOWN_REQUESTED" == "true" ]; then
                    break
                fi

                # Check if this was a duration-completed capture (not a failure)
                if is_duration_completed "$iface"; then
                    log_info "Capture on ${iface} completed (duration limit reached)"
                    unset CAPTURE_PIDS[$iface]
                elif [ "$restart_on_failure" == "true" ]; then
                    log_warn "Capture on ${iface} exited unexpectedly"
                    log_info "Restarting capture on ${iface}..."
                    # Find interface index and restart
                    local count=$(get_interface_count)
                    for ((i=0; i<count; i++)); do
                        local cfg_iface=$(get_config ".interfaces[${i}].name" "")
                        if [ "$cfg_iface" == "$iface" ]; then
                            start_capture $i
                            break
                        fi
                    done
                else
                    log_info "Capture on ${iface} completed"
                    unset CAPTURE_PIDS[$iface]
                fi
            fi
        done

        # Check if all captures have stopped
        if [ ${#CAPTURE_PIDS[@]} -eq 0 ]; then
            log_info "All captures have completed"
            break
        fi

        sleep 1  # Check every second for faster response
    done

    # Cleanup temp file
    rm -f /tmp/duration_completed
}

# Main capture logic
main() {
    log_info "Capture Manager starting..."

    # Check if config exists
    if [ ! -f "${CONFIG_FILE}" ]; then
        run_default_capture
    else
        # Get number of interfaces
        local count=$(get_interface_count)

        if [ "$count" == "0" ] || [ "$count" == "null" ]; then
            log_warn "No interfaces configured in ${CONFIG_FILE}"
            run_default_capture
        else
            log_info "Found ${count} interface(s) in configuration"

            # Start capture for each interface
            for ((i=0; i<count; i++)); do
                start_capture $i
            done
        fi
    fi

    # Monitor captures
    monitor_captures

    log_info "Capture Manager exiting"
}

main "$@"
