# Changelog

## v1.3.1 — 2026-12-10

- **Default values in `Add Connection`**: Every prompt (`Connection name`, `Port`, `Remote destination IP`) now displays a smart default in parentheses `(default)`—pressing Enter accepts that default instead of stepping back (type `q` to cancel). If the connection name is a valid unused port number, it is automatically pre-filled as the default port.
- **Ascending numeric sort in `Manage Connections`**: Connections are now always listed in ascending port order (lowest to highest).

## v1.3.0 — 2026-12-10

- **Automatic relaunch after update**: `Install & Update` now syncs the CLI first and immediately `exec`s into the newly downloaded version (`--post-update`) so any new defaults apply in one step and you land directly on the updated menu without exiting and re-running.
- **Zero-prompt `Install & Update`**: Removed interactive numeric prompts (`maxconn`, `timeout tunnel`, `timeout client-fin/server-fin`) from installation and updates; defaults are applied automatically on first install and updates only reload HAProxy if the config actually changed.
- **Smart default vs. custom tuning state**: Moved `maxconn`, `timeout tunnel`, and `timeout client-fin/server-fin` into **Optional Features → HAProxy Tuning Parameters**. Parameters left on `default` automatically adopt new release defaults on future updates, while any `custom` overrides are preserved across updates (with a one-key reset to defaults).

## v1.2.0 — 2026-12-10

- **Named connections**: `Add Connection` now prompts for a connection name first (then port and destination IP). Existing unnamed port blocks from earlier versions automatically migrate using their port number as the name.
- **Instant single-key menu navigation**: Pressing a menu number enters immediately without needing to hit Enter; pressing Enter/Esc/0 goes back.
- **Unified `Manage Connections` hub**: Replaced standalone Remove and Live Stats menu items with a single per-connection management screen (live HAProxy + kernel socket stats, persistent stop/start, restart/recycle sessions, rename, failover backup, custom destination port, PROXY protocol v2, source-IP pinning, and remove).
- Streamlined `Optional Features` to global server-level features.

## v1.1.0 — 2026-12-10

- Redesigned TUI with semantic color hierarchy, grouped menu categories, and clean option titles.
- Added blank-Enter step-back navigation across prompts and submenus.
- Renamed option 1 to **Install & Update** (fetches latest CLI from GitHub, applies BBR + `fq` + `ip_nonlocal_bind` tuning automatically, and installs the `haman` shorthand command).
- Streamlined **Add Port Forward** with automatic source-IP pinning and generic tunnel interface detection.

## v1.0.0 — 2026-12-10

- Initial release of `haproxy-l4-manager`.
