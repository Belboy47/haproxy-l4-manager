# haproxy-l4-manager

An interactive, zero-dependency Bash CLI for managing **HAProxy Layer-4 (`mode tcp`) port forwarding** on Debian/Ubuntu Linux servers. Designed for high-concurrency TCP relays, multi-homed hosts, and GRE/VXLAN tunnel endpoints.

## Features

- **Zero-copy L4 forwarding**: Configures `mode tcp`, `option splice-auto`, `option tcpka`, and automatic CPU thread scaling (`nbthread $(nproc)`).
- **Half-close socket hardening**: Sets `timeout client-fin 30s` and `timeout server-fin 30s` alongside `timeout tunnel 1h`, preventing `CLOSE-WAIT` / `FIN-WAIT-2` socket accumulation when backend services restart.
- **Boot-safe source-IP pinning**: Auto-detects local `gre` and `vxlan` interfaces when adding forwards and enables `net.ipv4.ip_nonlocal_bind = 1` so HAProxy never aborts on boot before tunnel interfaces finish coming up.
- **Active/backup failover**: Optional `backup` backend server with L4 TCP health checks (`check inter 5s fall 3 rise 2`).
- **Safe zero-downtime reloads**: Every change is backed up to `/etc/haproxy/backups/`, validated with `haproxy -c -f`, and rolled back automatically if validation fails.
- **Live Unix-socket telemetry**: Queries `/run/haproxy/admin.sock` directly for per-port active/peak/total connections, RX/TX MiB, connection errors, and health check status.
- **Optional tuning & add-ons**:
  - `iptables` PREROUTING DNAT conflict detection on target ports
  - Password-protected HAProxy Web Stats UI (`/stats`)
  - BBR + `fq` + socket backlog sysctl preset (`/etc/sysctl.d/99-haproxy-l4-manager.conf`)
  - Per-port PROXY protocol v2 (`send-proxy-v2`) toggle
  - Raised systemd file descriptor limit (`LimitNOFILE=65536`)

## Quick Start

```bash
curl -fsSL https://raw.githubusercontent.com/Belboy47/haproxy-l4-manager/main/haproxy-l4-manager.sh -o haproxy-l4-manager.sh
sudo bash haproxy-l4-manager.sh
```

After running option **1) Install & Tune HAProxy**, the script installs itself to `/usr/local/bin/haproxy-l4-manager` so you can launch it from anywhere:

```bash
sudo haproxy-l4-manager
```

## Requirements

- Debian / Ubuntu Linux with `systemd`
- Root privileges (`sudo`)
- `haproxy` and `python3` (installed automatically by option 1)

## Default Tuning Profile

| Setting | Default | Purpose |
| --- | --- | --- |
| `mode` | `tcp` | Pure L4 forwarding without TLS/HTTP termination |
| `option splice-auto` | Enabled | Kernel zero-copy TCP splicing between sockets |
| `timeout connect` | `5s` | Fast backend connection failure detection |
| `timeout client` / `server` | `5m` | Standard inactivity timeout |
| `timeout client-fin` / `server-fin` | `30s` | Reaps half-closed sockets quickly after backend restarts |
| `timeout tunnel` | `1h` | Supports long-lived multiplexed streams |
| `LimitNOFILE` | `65536` | Prevents FD exhaustion under high concurrency |
| `net.ipv4.ip_nonlocal_bind` | `1` | Prevents boot-time bind errors on tunnel source IPs |

## License

MIT — see [LICENSE](LICENSE).
