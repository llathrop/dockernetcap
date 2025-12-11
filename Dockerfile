# Packet Capture Container
# Alpine-based container with tcpdump for network packet capture

FROM alpine:3.19

LABEL maintainer="packet-capture"
LABEL description="Docker container for packet capture using tcpdump"
LABEL version="1.0"

# Install required packages:
# - tcpdump: packet capture tool
# - bash: for scripting
# - yq: YAML parser for configuration
# - coreutils: for date formatting and other utilities
# - tini: proper init system for signal handling
# - nfs-utils: for NFS mount support
# - cifs-utils: for SMB/CIFS mount support
# - keyutils: required for some CIFS operations
RUN apk add --no-cache \
    tcpdump \
    bash \
    yq \
    coreutils \
    tini \
    nfs-utils \
    cifs-utils \
    keyutils

# Create directories
RUN mkdir -p /config /captures /scripts

# Set default capture directory permissions
RUN chmod 755 /captures

# Copy scripts
COPY scripts/entrypoint.sh /scripts/
COPY scripts/capture-manager.sh /scripts/

# Make scripts executable
RUN chmod +x /scripts/*.sh

# Default configuration location
ENV CONFIG_FILE=/config/capture-config.yaml
ENV CAPTURE_DIR=/captures

# Use tini as init to handle signals properly
ENTRYPOINT ["/sbin/tini", "--"]

# Default command runs the capture manager
CMD ["/scripts/entrypoint.sh"]
