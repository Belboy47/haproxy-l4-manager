# Changelog

## v1.2.0 — 2026-12-10

- **Named connections**: `Add Connection` now prompts for a connection name first (then port and destination IP). Existing unnamed port blocks from earlier versions automatically migrate using their port number as the name.
- **Instant single-key menu navigation**: Pressing a menu number enters immediately without needing to hit Enter; pressing Enter/Esc/0 goes back.
- **Unified `Manage Connections` hub**: Replaced standalone Remove and Live Stats menu items with a single per-connection management screen where selecting a connection lets you view live HAProxy + kernel socket stats, persistently stop/start (survives reboots via HAProxy `disabled`), restart/recycle sessions, rename, configure failover backups, set a custom destination port, toggle PROXY protocol v2, override source-IP pinning, or remove the connection.
- Streamlined `Optional Features` to global server-level features (**Web Stats Dashboard** and **BBR & TCP Sysctl Tuning**).

## v1.1.0 — 2026-12-10

- Redesigned TUI with semantic color hierarchy, grouped menu categories, and clean option titles.
- Added blank-Enter step-back navigation across prompts and submenus.
- Renamed option 1 to **Install & Update** (fetches latest CLI from GitHub, applies BBR + `fq` + `ip_nonlocal_bind` tuning automatically, and installs the `haman` shorthand command).
- Streamlined **Add Port Forward** to a 2-step flow (port + destination IP): uses the same port for listen/forward, auto-pins the matching local source IP via kernel route lookup, and detects `local_ip -> remote_ip` pairs across all tunnel/point-to-point interface types.

## v1.0.0 — 2026-12-10

- Initial release of `haproxy-l4-manager`.
- Interactive CLI for HAProxy L4 (`mode tcp`) installation, port forwarding, failover backends, live `admin.sock` stats, Web Stats UI, BBR sysctl tuning, PROXY protocol v2 toggling, and backup/restore with atomic rollback.
- Added `timeout client-fin` and `timeout server-fin` (default `30s`) and `net.ipv4.ip_nonlocal_bind = 1`.
