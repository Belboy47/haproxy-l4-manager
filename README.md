# haproxy-l4-manager (`haman`)

An interactive, zero-dependency Bash CLI for managing **HAProxy Layer-4 (`mode tcp`) port forwarding** on Debian/Ubuntu Linux servers. Designed for high-concurrency TCP relays, multi-homed hosts, and point-to-point tunnel endpoints.

## Features

- **Zero-copy L4 forwarding**: Configures `mode tcp`, `option splice-auto`, `option tcpka`, and automatic CPU thread scaling (`nbthread $(nproc)`).
- **Zero-prompt Install & Update**: Installs or updates HAProxy and the CLI (`haproxy-l4-manager` + `haman` alias), enables BBR + `fq` + `ip_nonlocal_bind` automatically, preserves existing port blocks, and **auto-relaunches** into the new version after an update.
- **Named connections & instant single-key TUI**: Name every connection when adding it, navigate menus with a single keypress (no Enter needed), and step back with Enter/Esc. Legacy unnamed blocks auto-migrate using their port number as the name.
- **Unified Manage Connections hub**: Select any connection by name to view live HAProxy + kernel socket stats, persistently stop/start (survives reboots), restart & recycle active sessions, rename, configure failover backups, override destination ports or source IP pinning, toggle PROXY protocol v2, or remove it.
- **Automatic source-IP pinning**: Detects local-to-remote IP pairs across any tunnel or point-to-point interface and automatically pins the matching local source IP for every added forward.
- **Smart default vs. custom tuning**: Tracks `maxconn`, `timeout tunnel`, and `timeout client-fin / server-fin` in `/etc/haproxy/.haproxy-l4-manager.state`. Untouched defaults automatically adopt newer release defaults on upgrade, while custom overrides in **Optional Features** are preserved across updates.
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
| `maxconn` | `32768` | Global concurrent connection limit |
| `timeout connect` | `5s` | Fast backend connection failure detection |
| `timeout client` / `server` | `5m` | Standard inactivity timeout |
| `timeout client-fin` / `server-fin` | `30s` | Reaps half-closed sockets quickly after backend restarts |
| `timeout tunnel` | `1h` | Supports long-lived multiplexed streams |
| `LimitNOFILE` | `65536` | Prevents FD exhaustion under high concurrency |
| `net.ipv4.tcp_congestion_control` | `bbr` (`fq`) | Low-latency congestion control applied on install |
| `net.ipv4.ip_nonlocal_bind` | `1` | Prevents boot-time bind errors on pinned tunnel IPs |

## License

MIT — see [LICENSE](LICENSE).
