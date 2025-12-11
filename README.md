# Packet Capture Container

A deployable Docker container for capturing network packets using tcpdump. Designed for diagnosing issues in remote environments where Docker is available but installing other packages may be difficult.

## Features

- **Alpine-based**: Minimal image size (~71MB with mount utilities)
- **YAML Configuration**: Flexible, human-readable configuration
- **Multi-interface Support**: Capture from multiple interfaces simultaneously
- **File Rotation**: Time-based or size-based rotation with configurable limits
- **Remote Storage**: Mount NFS, SMB, or other remote storage for captures
- **Auto-Mount**: Container can automatically mount NFS/SMB shares from config
- **Graceful Shutdown**: Proper signal handling for clean capture termination
- **Auto-restart**: Optionally restart captures on failure

## Quick Start

### 1. Clone and Configure

```bash
# Create directories
mkdir -p config captures

# Copy example configuration
cp config/capture-config.yaml config/capture-config.yaml
```

### 2. Edit Configuration

Edit `config/capture-config.yaml` to configure:
- Which interfaces to capture from
- BPF filters for each interface
- Rotation settings (time/size-based)
- Capture limits (duration, packet count)

### 3. Run with Docker Compose

```bash
# Build and start
docker compose up -d

# View logs
docker compose logs -f

# Stop capture
docker compose down
```

### 4. Single-Run Mode (Auto-Cleanup)

For one-time captures that automatically stop and clean up:

```bash
# Set duration in config (e.g., 60 seconds)
# Then run with --rm flag for auto-cleanup

# Local storage:
docker compose run --rm packet-capture

# SMB storage:
MOUNT_USERNAME=user MOUNT_PASSWORD=pass \
  docker compose run --rm packet-capture-remote
```

The container will:
1. Start capture
2. Run for `duration_seconds` specified in config
3. Stop capture gracefully (SIGTERM to tcpdump)
4. **Flush all buffered packets to disk** (tcpdump flushes on SIGTERM)
5. Unmount any remote storage (ensures data is synced)
6. Remove itself (--rm flag)

**Data Integrity Note:** When the container stops (either by duration limit or manual stop), tcpdump receives SIGTERM which causes it to:
- Stop capturing new packets
- Flush all buffered data to the pcap file
- Close the file properly

The capture file will be complete and valid. For remote mounts (NFS/SMB), the unmount process ensures all buffered writes are synced to the remote storage before the container exits.

### 5. Stopping and Cleanup

```bash
# Stop running container
docker compose down

# Stop and remove volumes
docker compose down -v

# Stop remote-mount profile
docker compose --profile remote-mount down

# View what's running
docker compose ps

# Force stop if unresponsive
docker compose kill
docker compose rm -f
```

**Manual cleanup:**
```bash
# Remove container
docker rm -f packet-capture

# Remove image (to force rebuild)
docker rmi packet-capture:latest

# Clean up old capture files
rm -f captures/*.pcap
```

### 6. Run with Docker CLI

```bash
# Build image
docker build -t packet-capture .

# Run container
docker run -d \
  --name packet-capture \
  --net=host \
  --cap-add=NET_RAW \
  --cap-add=NET_ADMIN \
  -v $(pwd)/config:/config:ro \
  -v $(pwd)/captures:/captures \
  packet-capture
```

## Configuration Reference

### Output Settings

```yaml
output:
  directory: /captures              # Inside container (mount point)
  file_prefix: capture              # Prefix for filenames
  timestamp_format: "%Y%m%d_%H%M%S" # strftime format
```

### Interface Configuration

```yaml
interfaces:
  - name: eth0          # Interface name (use 'any' for all)
    enabled: true       # Enable/disable this capture
    filter: "not port 22"  # BPF filter expression
    options:
      snaplen: 262144   # Bytes per packet (0 = unlimited)
      buffer_size: 4096 # Kernel buffer in KB
```

### Capture Settings

```yaml
capture:
  rotation:
    type: time                # time | size | none
    interval_seconds: 3600    # For time-based (1 hour)
    size_mb: 100              # For size-based
    max_files: 24             # Max files to keep (0 = unlimited)

  limits:
    duration_seconds: 0       # 0 = indefinite
    packet_count: 0           # 0 = unlimited

  behavior:
    restart_on_failure: true
    shutdown_timeout: 10
```

### Common BPF Filters

| Filter | Description |
|--------|-------------|
| `not port 22` | Exclude SSH traffic |
| `tcp port 80 or tcp port 443` | HTTP/HTTPS only |
| `udp port 53 or tcp port 53` | DNS traffic |
| `icmp or icmp6` | Ping traffic |
| `host 192.168.1.100` | Traffic to/from specific host |
| `net 10.0.0.0/8` | Traffic to/from network |
| `tcp[tcpflags] & tcp-syn != 0` | TCP SYN packets |

## Remote Storage Options

There are three ways to configure remote storage for captures:

1. **Auto-mount from config** (Recommended for portability) - Container mounts NFS/SMB automatically
2. **Host-level mount** - Mount on Docker host, bind-mount to container
3. **Docker volume driver** - Use Docker's native NFS/CIFS volume drivers

### Option 1: Auto-Mount from Configuration File (Recommended)

The container can automatically mount NFS or SMB shares based on the `storage` section in `capture-config.yaml`. This is the most portable option as all configuration is in one file.

**Requirements:**
- Container must run with `--privileged` or `--cap-add=SYS_ADMIN`
- Use the `packet-capture-remote` service in docker-compose.yml

#### NFS Auto-Mount Example

```yaml
# In config/capture-config.yaml
storage:
  type: nfs
  nfs:
    server: "nas.example.com"
    path: "/exports/captures"
    version: "4.1"
    options: "rw,soft,intr,timeo=600"
  retry:
    attempts: 3
    delay_seconds: 5
```

```bash
# Start with remote mount profile
docker compose --profile remote-mount up -d packet-capture-remote
```

#### SMB Auto-Mount Example

```yaml
# In config/capture-config.yaml
storage:
  type: smb
  smb:
    server: "fileserver.example.com"
    share: "captures"
    # Credentials via environment variables (recommended)
    options: "rw,file_mode=0644,dir_mode=0755"
```

```bash
# Start with credentials as environment variables
MOUNT_USERNAME=user MOUNT_PASSWORD=secret \
  docker compose --profile remote-mount up -d packet-capture-remote
```

#### Storage Configuration Reference

```yaml
storage:
  # Type: none | nfs | smb | local
  type: none

  nfs:
    server: ""              # NFS server hostname/IP
    path: ""                # Export path (e.g., /exports/captures)
    version: ""             # NFS version: 3, 4, 4.1, 4.2
    options: "rw,soft,intr" # Mount options

  smb:
    server: ""              # SMB server hostname/IP
    share: ""               # Share name
    username: ""            # Or use MOUNT_USERNAME env var
    password: ""            # Or use MOUNT_PASSWORD env var (recommended)
    domain: ""              # Or use MOUNT_DOMAIN env var
    version: ""             # SMB version: 2.0, 2.1, 3.0, 3.1.1
    options: "rw"           # Mount options

  retry:
    attempts: 3             # Mount retry attempts
    delay_seconds: 5        # Delay between retries
```

### Option 2: Host-Level Mount

Mount the remote storage on the Docker host, then bind-mount to the container.

```bash
# On Docker host
sudo mkdir -p /mnt/captures
sudo mount -t nfs nfs-server:/exports/captures /mnt/captures

# Add to /etc/fstab for persistence
echo "nfs-server:/exports/captures /mnt/captures nfs defaults 0 0" | sudo tee -a /etc/fstab
```

Update `docker-compose.yml`:
```yaml
volumes:
  - /mnt/captures:/captures
```

#### SMB Host Mount

```bash
# On Docker host
sudo mkdir -p /mnt/captures
sudo mount -t cifs //server/share /mnt/captures \
  -o username=user,password=pass,domain=DOMAIN

# Add to /etc/fstab for persistence (use credentials file for security)
echo "//server/share /mnt/captures cifs credentials=/root/.smbcreds 0 0" | sudo tee -a /etc/fstab
```

Create `/root/.smbcreds`:
```
username=user
password=pass
domain=DOMAIN
```

```bash
sudo chmod 600 /root/.smbcreds
```

### Option 3: Docker Volume Drivers

Use Docker's native volume drivers for NFS or CIFS.

#### Docker NFS Volume

```yaml
volumes:
  captures:
    driver: local
    driver_opts:
      type: nfs
      o: addr=nfs-server.example.com,rw,nolock,soft
      device: ":/exports/captures"

services:
  packet-capture:
    volumes:
      - captures:/captures
```

#### Docker CIFS Volume

```yaml
volumes:
  captures:
    driver: local
    driver_opts:
      type: cifs
      o: username=${MOUNT_USERNAME},password=${MOUNT_PASSWORD}
      device: "//server.example.com/captures"

services:
  packet-capture:
    environment:
      - MOUNT_USERNAME=user
      - MOUNT_PASSWORD=secretpass
```

#### AWS EFS (via NFS4)

```yaml
volumes:
  captures:
    driver: local
    driver_opts:
      type: nfs4
      o: addr=fs-12345678.efs.us-east-1.amazonaws.com,nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2
      device: ":/"
```

## Usage Examples

### Quick 30-second Capture

```yaml
# config/capture-config.yaml
interfaces:
  - name: any
    enabled: true
    filter: ""

capture:
  rotation:
    type: none
  limits:
    duration_seconds: 30
```

### Capture Specific Traffic for 1 Hour

```yaml
interfaces:
  - name: eth0
    enabled: true
    filter: "tcp port 443 and host api.example.com"

capture:
  rotation:
    type: none
  limits:
    duration_seconds: 3600
```

### Long-running Capture with Rotation

```yaml
interfaces:
  - name: any
    enabled: true
    filter: "not port 22"

capture:
  rotation:
    type: time
    interval_seconds: 3600  # New file every hour
    max_files: 168          # Keep 1 week (168 hours)
```

### Multi-interface Capture

```yaml
interfaces:
  - name: eth0
    enabled: true
    filter: "tcp port 80 or tcp port 443"

  - name: eth1
    enabled: true
    filter: "tcp port 3306"  # MySQL traffic
```

## Viewing Captures

Capture files are in standard pcap format and can be analyzed with:

- **Wireshark**: `wireshark captures/capture_any_20231211_120000.pcap`
- **tcpdump**: `tcpdump -r captures/capture_any_20231211_120000.pcap`
- **tshark**: `tshark -r captures/capture_any_20231211_120000.pcap`

### Quick Analysis Commands

```bash
# Count packets
tcpdump -r capture.pcap | wc -l

# Show conversations
tshark -r capture.pcap -q -z conv,tcp

# Extract HTTP requests
tshark -r capture.pcap -Y "http.request" -T fields -e http.host -e http.request.uri

# Show DNS queries
tshark -r capture.pcap -Y "dns.flags.response == 0" -T fields -e dns.qry.name
```

## Troubleshooting

### Permission Denied

Ensure container has required capabilities:
```bash
docker run --cap-add=NET_RAW --cap-add=NET_ADMIN ...
```

### No Packets Captured

1. Verify interface exists: `docker exec packet-capture tcpdump -D`
2. Check filter syntax: `tcpdump -d "your filter"`
3. Ensure host network mode: `docker run --net=host ...`

### Capture Files Not Created

1. Check capture directory is writable
2. Check container logs: `docker compose logs`
3. Verify configuration syntax: `./scripts/apply-config.sh`

### High Packet Loss

Increase kernel buffer size:
```yaml
interfaces:
  - name: any
    options:
      buffer_size: 8192  # 8MB instead of default 4MB
```

## Security Considerations

- The container requires elevated privileges (NET_RAW, NET_ADMIN)
- Host network mode exposes all host interfaces
- Capture files may contain sensitive data
- Use secure methods for credential management (env vars, secrets)
- Consider encrypting capture storage at rest

## File Structure

```
packet-capture/
├── Dockerfile                 # Container image definition
├── docker-compose.yml         # Deployment configuration
├── config/
│   └── capture-config.yaml    # Capture configuration
├── scripts/
│   ├── entrypoint.sh          # Container startup script
│   ├── capture-manager.sh     # Capture process manager
│   └── apply-config.sh        # Config validation helper
├── captures/                  # Default capture output
└── README.md                  # This file
```

## License

MIT License - feel free to use and modify as needed.
