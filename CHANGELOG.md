# Changelog

## v1.0.0 — 2026-12-10

- Initial release of `haproxy-l4-manager`.
- Interactive CLI for HAProxy L4 (`mode tcp`) installation, port forwarding, failover backends, live `admin.sock` stats, Web Stats UI, BBR sysctl tuning, PROXY protocol v2 toggling, and backup/restore with atomic rollback.
- Added `timeout client-fin` and `timeout server-fin` (default `30s`) to prevent half-closed `CLOSE-WAIT` / `FIN-WAIT-2` socket buildup after backend restarts.
- Added `net.ipv4.ip_nonlocal_bind = 1` persistence so pinned GRE/VXLAN source IPs do not fail binding during boot.
- Added auto-detection for both `gre` and `vxlan` interfaces during port forward setup.
