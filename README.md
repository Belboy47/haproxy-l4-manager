# haproxy-l4-manager (`haman`)

An interactive, zero-dependency Bash CLI for managing **HAProxy Layer-4 (`mode tcp`) port forwarding** on Debian/Ubuntu Linux servers. Designed for high-concurrency TCP relays, multi-homed hosts, and point-to-point tunnel endpoints.

## Features

- **Named connections & unified management**: Name every L4 connection on creation (legacy unnamed configs auto-migrate using the port number), then select any connection in **Manage Connections** to view live HAProxy + kernel socket stats, persistently stop/start (survives reboots via HAProxy `disabled`), restart/recycle sessions, rename, configure failover backups, set a custom destination port, toggle PROXY protocol v2, override source-IP pinning, or remove it.
- **Instant single-key TUI**: Press menu numbers directly without hitting Enter; press Enter/Esc/`0` to step back.
- **One-step Install & Update**: Installs/updates HAProxy and the CLI (`haproxy-l4-manager` + `haman` alias), enables BBR + `fq` + `ip_nonlocal_bind` automatically, and preserves/migrates existing connections.
- **Automatic source-IP pinning**: Detects local-to-remote IP pairs across any tunnel or point-to-point interface and automatically pins the matching local source IP for every added forward.
- **Half-close socket hardening**: Sets `timeout client-fin 30s` and `timeout server-fin 30s` alongside `timeout tunnel 1h`, preventing `CLOSE-WAIT` / `FIN-WAIT-2` socket accumulation when backend services restart.
- **Safe zero-downtime reloads**: Every change is backed up to `/etc/haproxy/backups/`, validated with `haproxy -c -f`, and rolled back automatically if validation fails.

## Quick Start

```bash
curl -fsSL https://raw.githubusercontent.com/Belboy47/haproxy-l4-manager/main/haproxy-l4-manager.sh -o haproxy-l4-manager.sh
sudo bash haproxy-l4-manager.sh
```

After running **1) Install & Update**, launch the manager from anywhere with either:

```bash
sudo haman
# or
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
| `net.ipv4.tcp_congestion_control` | `bbr` (`fq`) | Low-latency congestion control applied on install |
| `net.ipv4.ip_nonlocal_bind` | `1` | Prevents boot-time bind errors on pinned tunnel IPs |

## License

MIT — see [LICENSE](LICENSE).
