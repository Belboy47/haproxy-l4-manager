# Changelog

## v1.1.0 — 2026-12-10

- Redesigned TUI with semantic color hierarchy, grouped menu categories, and clean option titles.
- Added blank-Enter step-back navigation across prompts and submenus.
- Renamed option 1 to **Install & Update** (fetches latest CLI from GitHub, applies BBR + `fq` + `ip_nonlocal_bind` tuning automatically, and installs the `haman` shorthand command).
- Streamlined **Add Port Forward** to a 2-step flow (port + destination IP): uses the same port for listen/forward, auto-pins the matching local source IP via kernel route lookup, and detects `local_ip -> remote_ip` pairs across all tunnel/point-to-point interface types.
- Moved **Failover Backup Server**, **Custom Destination Port**, **PROXY Protocol v2**, and **Source IP Pinning Override** into **Optional Features** (alongside **Web Stats Dashboard** and **BBR & TCP Sysctl Tuning**).

## v1.0.0 — 2026-12-10

- Initial release of `haproxy-l4-manager`.
- Interactive CLI for HAProxy L4 (`mode tcp`) installation, port forwarding, failover backends, live `admin.sock` stats, Web Stats UI, BBR sysctl tuning, PROXY protocol v2 toggling, and backup/restore with atomic rollback.
- Added `timeout client-fin` and `timeout server-fin` (default `30s`) to prevent half-closed `CLOSE-WAIT` / `FIN-WAIT-2` socket buildup after backend restarts.
- Added `net.ipv4.ip_nonlocal_bind = 1` persistence so pinned tunnel source IPs do not fail binding during boot.
