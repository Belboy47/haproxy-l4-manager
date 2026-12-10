#!/bin/sh
[ -z "${BASH_VERSION:-}" ] && exec bash "$0" "$@"
# ==============================================================================
# haproxy-l4-manager (haman) — Interactive HAProxy L4 TCP Forwarder Manager
# Features: Named L4 TCP connections, instant single-key TUI, zero-copy
#           splice-auto, automatic source-IP pinning, persistent per-connection
#           stop/start/restart, live admin.sock + socket telemetry, half-close
#           timeout hardening, BBR + fq + ip_nonlocal_bind tuning, smart
#           default-vs-custom config upgrades, seamless self-update relaunch,
#           failover backends, PROXY protocol v2, Web Stats UI, and rollbacks.
# ==============================================================================
set -euo pipefail

VERSION="1.3.1"
REPO_RAW_URL="https://raw.githubusercontent.com/Belboy47/haproxy-l4-manager/main/haproxy-l4-manager.sh"
CFG="/etc/haproxy/haproxy.cfg"
STATE_FILE="/etc/haproxy/.haproxy-l4-manager.state"
BACKUP_DIR="/etc/haproxy/backups"
SOCK="/run/haproxy/admin.sock"
LIMITS_DROPIN="/etc/systemd/system/haproxy.service.d/limits.conf"
SYSCTL_FILE="/etc/sysctl.d/99-haproxy-l4-manager.conf"
INSTALL_BIN="/usr/local/bin/haproxy-l4-manager"
ALIAS_BIN="/usr/local/bin/haman"

# Built-in defaults (updated automatically on upgrade unless customized by user)
DEFAULT_MAXCONN="32768"
DEFAULT_TUNNEL="1h"
DEFAULT_FIN="30s"

# Semantic color palette
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
DIM='\033[2m'
BOLD='\033[1m'
NC='\033[0m'

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}[!] Please run as root (sudo bash $0)${NC}"
    exit 1
  fi
}

# Read a single keypress immediately (no Enter needed). Empty/Enter/Esc returns "".
read_key() {
  local prompt="$1"
  local key=""
  printf "%b" "$prompt"
  IFS= read -r -n 1 -s key || true
  printf "\n"
  if [[ -z "$key" || "$key" == $'\r' || "$key" == $'\n' || "$key" == $'\x1b' ]]; then
    REPLY=""
  else
    REPLY="$key"
  fi
}

pause() {
  echo ""
  read_key "${DIM}Press any key to continue...${NC}"
}

header() {
  echo ""
  echo -e "${CYAN}${BOLD}━━ $1 ━━${NC}"
}

backup_cfg() {
  mkdir -p "$BACKUP_DIR"
  if [[ -f "$CFG" ]]; then
    cp "$CFG" "${BACKUP_DIR}/haproxy.cfg.$(date +%Y%m%d-%H%M%S)"
  fi
}

validate_and_reload() {
  local tmp_bak="$1"
  if haproxy -c -f "$CFG" >/dev/null 2>&1; then
    systemctl reload haproxy
    echo -e "${GREEN}[+] Configuration validated and reloaded.${NC}"
    return 0
  else
    echo -e "${RED}[!] HAProxy config validation failed:${NC}"
    haproxy -c -f "$CFG" || true
    if [[ -n "$tmp_bak" && -f "$tmp_bak" ]]; then
      cp "$tmp_bak" "$CFG"
      echo -e "${YELLOW}[*] Rolled back to previous working config.${NC}"
    fi
    return 1
  fi
}

is_installed() {
  command -v haproxy >/dev/null 2>&1 && [[ -f "$CFG" ]] && grep -q "haproxy-l4-manager managed" "$CFG" 2>/dev/null
}

# ------------------------------------------------------------------------------
# Smart Tuning State (distinguishes untouched defaults from custom overrides)
# ------------------------------------------------------------------------------
load_tuning_state() {
  MAXCONN_MODE="default"
  MAXCONN_VAL="$DEFAULT_MAXCONN"
  TUNNEL_MODE="default"
  TUNNEL_VAL="$DEFAULT_TUNNEL"
  FIN_MODE="default"
  FIN_VAL="$DEFAULT_FIN"

  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" || true
  elif [[ -f "$CFG" ]]; then
    # First migration from an older version without state file: infer from existing cfg
    local cur_mc cur_tn cur_fn
    cur_mc="$(awk '$1=="maxconn"{print $2; exit}' "$CFG" 2>/dev/null || true)"
    cur_tn="$(awk '$1=="timeout" && $2=="tunnel"{print $3; exit}' "$CFG" 2>/dev/null || true)"
    cur_fn="$(awk '$1=="timeout" && $2=="client-fin"{print $3; exit}' "$CFG" 2>/dev/null || true)"
    if [[ -n "$cur_mc" && "$cur_mc" != "$DEFAULT_MAXCONN" ]]; then
      MAXCONN_MODE="custom"; MAXCONN_VAL="$cur_mc"
    fi
    if [[ -n "$cur_tn" && "$cur_tn" != "$DEFAULT_TUNNEL" ]]; then
      TUNNEL_MODE="custom"; TUNNEL_VAL="$cur_tn"
    fi
    if [[ -n "$cur_fn" && "$cur_fn" != "$DEFAULT_FIN" ]]; then
      FIN_MODE="custom"; FIN_VAL="$cur_fn"
    fi
  fi

  # Always sync default-mode parameters to current release defaults
  [[ "$MAXCONN_MODE" == "default" ]] && MAXCONN_VAL="$DEFAULT_MAXCONN"
  [[ "$TUNNEL_MODE" == "default" ]] && TUNNEL_VAL="$DEFAULT_TUNNEL"
  [[ "$FIN_MODE" == "default" ]] && FIN_VAL="$DEFAULT_FIN"
}

save_tuning_state() {
  mkdir -p "$(dirname "$STATE_FILE")"
  cat > "$STATE_FILE" <<EOF
MAXCONN_MODE="${MAXCONN_MODE}"
MAXCONN_VAL="${MAXCONN_VAL}"
TUNNEL_MODE="${TUNNEL_MODE}"
TUNNEL_VAL="${TUNNEL_VAL}"
FIN_MODE="${FIN_MODE}"
FIN_VAL="${FIN_VAL}"
EOF
}

write_managed_cfg() {
  local threads
  threads="$(nproc)"

  local existing_blocks=""
  if [[ -f "$CFG" ]] && grep -qE "^# BEGIN (PORT |WEBSTATS)" "$CFG"; then
    migrate_port_names
    existing_blocks="$(awk '/^# BEGIN (PORT |WEBSTATS)/{flag=1} flag{print} /^# END (PORT |WEBSTATS)/{flag=0}' "$CFG")"
  fi

  cat > "$CFG" <<EOF
# haproxy-l4-manager managed configuration
global
    log /dev/log local0 warning
    chroot /var/lib/haproxy
    stats socket ${SOCK} mode 660 level admin expose-fd listeners
    stats timeout 30s
    user haproxy
    group haproxy
    daemon
    nbthread ${threads}
    maxconn ${MAXCONN_VAL}

defaults
    log     global
    mode    tcp
    option  dontlognull
    option  splice-auto
    option  tcpka
    retries 2
    timeout connect    5s
    timeout client     5m
    timeout server     5m
    timeout client-fin ${FIN_VAL}
    timeout server-fin ${FIN_VAL}
    timeout tunnel     ${TUNNEL_VAL}
EOF

  if [[ -n "$existing_blocks" ]]; then
    printf "\n%s\n" "$existing_blocks" >> "$CFG"
  fi
}

apply_bbr_sysctl() {
  mkdir -p "$(dirname "$SYSCTL_FILE")"
  cat > "$SYSCTL_FILE" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 10000 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_nonlocal_bind = 1
EOF
  sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
}

# Downloads latest script if reachable; sets CLI_UPDATED=1 if installed binary changed.
install_cli_binary() {
  local src_script="$1"
  local tmp_dl="/tmp/haproxy-l4-manager.dl.$$"
  CLI_UPDATED=0
  local old_hash="" new_hash=""
  [[ -f "$INSTALL_BIN" ]] && old_hash="$(sha256sum "$INSTALL_BIN" | awk '{print $1}')"

  if command -v curl >/dev/null 2>&1; then
    if curl -fsSL --max-time 8 "$REPO_RAW_URL" -o "$tmp_dl" 2>/dev/null && grep -q "haproxy-l4-manager" "$tmp_dl" && bash -n "$tmp_dl" 2>/dev/null; then
      cp "$tmp_dl" "$INSTALL_BIN"
      chmod +x "$INSTALL_BIN"
      ln -sf "$INSTALL_BIN" "$ALIAS_BIN"
      rm -f "$tmp_dl"
      new_hash="$(sha256sum "$INSTALL_BIN" | awk '{print $1}')"
      [[ "$new_hash" != "$old_hash" ]] && CLI_UPDATED=1
      echo -e "${GREEN}[+] CLI synced to latest release (${INSTALL_BIN} & haman).${NC}"
      return 0
    fi
    rm -f "$tmp_dl"
  fi
  if [[ -f "$src_script" && "$(realpath "$src_script" 2>/dev/null || echo "$src_script")" != "$INSTALL_BIN" ]]; then
    cp "$src_script" "$INSTALL_BIN"
    chmod +x "$INSTALL_BIN"
    CLI_UPDATED=1
  fi
  ln -sf "$INSTALL_BIN" "$ALIAS_BIN"
  echo -e "${GREEN}[+] CLI installed (${INSTALL_BIN} & haman).${NC}"
}

# Migrate legacy "# BEGIN PORT <port>" headers to "# BEGIN PORT <port> | <port>"
migrate_port_names() {
  [[ -f "$CFG" ]] || return 0
  python3 - "$CFG" <<'PY'
import re, sys
cfg = sys.argv[1]
lines = open(cfg).read().splitlines()
out = []
changed = False
for l in lines:
    m = re.match(r"^# BEGIN PORT (\d+)\s*$", l)
    if m:
        p = m.group(1)
        out.append(f"# BEGIN PORT {p} | {p}")
        changed = True
    else:
        out.append(l)
if changed:
    open(cfg, "w").write("\n".join(out) + "\n")
PY
}

show_detected_interfaces() {
  echo -e "${BLUE}${BOLD}Detected tunnel & point-to-point interfaces:${NC}"
  python3 - <<'PY'
import ipaddress, re, subprocess

out = subprocess.check_output(["ip", "-4", "-o", "addr", "show"], text=True, stderr=subprocess.DEVNULL)
rows = []
for line in out.splitlines():
    m = re.match(r"^\d+:\s+(\S+)\s+inet\s+(\S+)(?:\s+peer\s+(\S+))?", line)
    if not m:
        continue
    iface, local_cidr, peer_cidr = m.group(1), m.group(2), m.group(3)
    if iface == "lo" or iface.startswith(("docker", "br-", "veth")):
        continue
    local_ip = local_cidr.split("/")[0]
    remote_ip = ""
    if peer_cidr:
        remote_ip = peer_cidr.split("/")[0]
    else:
        try:
            net = ipaddress.IPv4Interface(local_cidr)
            plen = net.network.prefixlen
            if plen == 30:
                hosts = [str(h) for h in net.network.hosts() if str(h) != local_ip]
                if hosts:
                    remote_ip = hosts[0]
            elif plen == 31:
                hosts = [str(h) for h in net.network if str(h) != local_ip]
                if hosts:
                    remote_ip = hosts[0]
        except Exception:
            pass
    is_private = ipaddress.IPv4Address(local_ip).is_private or ipaddress.IPv4Address(local_ip).is_link_local
    if remote_ip or (is_private and not iface.startswith(("eth", "ens", "enp", "eno", "wlan"))):
        rows.append((iface, local_ip, remote_ip or "-"))

if not rows:
    print("  (none detected)")
else:
    print(f"  {'INTERFACE':<16} {'LOCAL IP':<17}    {'REMOTE IP':<17}")
    print("  " + "─" * 54)
    for iface, loc, rem in rows:
        arrow = "->" if rem != "-" else "  "
        print(f"  {iface:<16} {loc:<17} {arrow} {rem:<17}")
PY
}

resolve_local_source_ip() {
  local dest_ip="$1"
  ip -4 route get "$dest_ip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true
}

# Returns tab-separated lines: port\tname\ttarget\tsource\tstate\tproxyv2\tbackup
parse_connections() {
  [[ -f "$CFG" ]] || return 0
  python3 - "$CFG" <<'PY'
import re, sys
cfg = sys.argv[1]
lines = open(cfg).read().splitlines()
in_blk = False
entries = []
port = name = target = src = backup = ""
disabled = False
pp = False

for l in lines:
    m = re.match(r"^# BEGIN PORT (\d+)(?:\s*\|\s*(.+))?$", l)
    if m:
        in_blk = True
        port = m.group(1)
        name = (m.group(2) or port).strip()
        target = "-"
        src = "auto"
        backup = "none"
        disabled = False
        pp = False
        continue
    if in_blk and re.match(r"^# END PORT \d+\s*$", l):
        state = "STOPPED" if disabled else "ACTIVE"
        entries.append((int(port), f"{port}\t{name}\t{target}\t{src}\t{state}\t{'on' if pp else 'off'}\t{backup}"))
        in_blk = False
        continue
    if not in_blk:
        continue
    s = l.strip()
    if s == "disabled":
        disabled = True
    elif s.startswith("server "):
        parts = s.split()
        if len(parts) >= 3:
            if s.endswith(" backup"):
                backup = parts[2]
            else:
                target = parts[2]
                if "source" in parts:
                    idx = parts.index("source")
                    if idx + 1 < len(parts):
                        src = parts[idx + 1]
                if "send-proxy-v2" in parts:
                    pp = True

for _, row in sorted(entries, key=lambda x: x[0]):
    print(row)
PY
}

# ------------------------------------------------------------------------------
# 1. Install & Update (zero-prompt, smart defaults, auto-relaunch on update)
# ------------------------------------------------------------------------------
install_and_update() {
  local post_update="${1:-}"
  header "Install & Update"

  # Sync CLI first so any new release defaults/logic apply immediately in one step
  if [[ "$post_update" != "--post-update" ]]; then
    install_cli_binary "$0"
    local new_ver
    new_ver="$(grep -m1 '^VERSION=' "$INSTALL_BIN" 2>/dev/null | cut -d'"' -f2 || echo "$VERSION")"
    if [[ "$CLI_UPDATED" == "1" || "$new_ver" != "$VERSION" ]]; then
      echo -e "${CYAN}[*] Switching to haproxy-l4-manager v${new_ver} to finish update...${NC}"
      sleep 0.6
      exec "$INSTALL_BIN" --post-update
    fi
  fi

  local first_install=0
  is_installed || first_install=1

  backup_cfg
  load_tuning_state

  if (( first_install == 1 )); then
    echo -e "${BLUE}[*] Installing haproxy and python3...${NC}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq haproxy python3
  else
    echo -e "${BLUE}[*] Checking packages and applying updates...${NC}"
    if ! command -v haproxy >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq haproxy python3
    fi
  fi

  local limits_changed=0
  mkdir -p "$(dirname "$LIMITS_DROPIN")"
  if [[ ! -f "$LIMITS_DROPIN" ]] || ! grep -q '^LimitNOFILE=65536$' "$LIMITS_DROPIN" 2>/dev/null; then
    cat > "$LIMITS_DROPIN" <<'EOF'
[Service]
LimitNOFILE=65536
EOF
    limits_changed=1
  fi

  apply_bbr_sysctl
  save_tuning_state

  local pre_hash="" post_hash=""
  [[ -f "$CFG" ]] && pre_hash="$(sha256sum "$CFG" | awk '{print $1}')"
  write_managed_cfg
  post_hash="$(sha256sum "$CFG" | awk '{print $1}')"

  haproxy -c -f "$CFG"
  systemctl daemon-reload
  systemctl enable --now haproxy >/dev/null 2>&1 || true

  if (( first_install == 1 || limits_changed == 1 )); then
    systemctl restart haproxy
  elif [[ "$pre_hash" != "$post_hash" ]]; then
    systemctl reload haproxy
    echo -e "${GREEN}[+] Applied updated defaults/config (zero-downtime reload).${NC}"
  else
    echo -e "${DIM}[*] HAProxy config already up to date (no reload needed).${NC}"
  fi

  echo -e "${GREEN}[+] Ready (v${VERSION}) — maxconn=${MAXCONN_VAL} (${MAXCONN_MODE}), tunnel=${TUNNEL_VAL} (${TUNNEL_MODE}), fin=${FIN_VAL} (${FIN_MODE}), BBR=on.${NC}"
}

# ------------------------------------------------------------------------------
# 2. Add Connection
# ------------------------------------------------------------------------------
check_iptables_dnat() {
  local port="$1"
  local rules
  rules="$(iptables -t nat -S PREROUTING 2>/dev/null | grep -E -- "--dport ${port}\b" || true)"
  if [[ -n "$rules" ]]; then
    echo -e "${YELLOW}[!] Existing iptables PREROUTING DNAT rule(s) found on port ${port}:${NC}"
    echo "$rules"
    echo -e "${DIM}    If left in place, iptables will intercept traffic before HAProxy sees it.${NC}"
    read -r -p "Remove TCP DNAT rule(s) on port ${port}? [y/N]: " ans
    if [[ "${ans,,}" == "y" ]]; then
      while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        if [[ "$r" == *"-p tcp"* ]]; then
          local del_cmd="${r/-A /-D }"
          # shellcheck disable=SC2086
          eval "iptables -t nat $del_cmd" && echo -e "${GREEN}[+] Removed: $r${NC}"
        fi
      done <<< "$rules"
    fi
  fi
}

get_default_remote_ip() {
  python3 - <<'PY'
import ipaddress, re, subprocess
try:
    out = subprocess.check_output(["ip", "-4", "-o", "addr", "show"], text=True, stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        m = re.match(r"^\d+:\s+(\S+)\s+inet\s+(\S+)(?:\s+peer\s+(\S+))?", line)
        if not m: continue
        iface, local_cidr, peer_cidr = m.group(1), m.group(2), m.group(3)
        if iface == "lo" or iface.startswith(("docker", "br-", "veth")): continue
        local_ip = local_cidr.split("/")[0]
        if peer_cidr:
            print(peer_cidr.split("/")[0]); raise SystemExit(0)
        net = ipaddress.IPv4Interface(local_cidr)
        if net.network.prefixlen == 30:
            hosts = [str(h) for h in net.network.hosts() if str(h) != local_ip]
            if hosts: print(hosts[0]); raise SystemExit(0)
        elif net.network.prefixlen == 31:
            hosts = [str(h) for h in net.network if str(h) != local_ip]
            if hosts: print(hosts[0]); raise SystemExit(0)
except SystemExit:
    raise
except Exception:
    pass
print("127.0.0.1")
PY
}

get_default_conn_name() {
  local idx=1
  while parse_connections | awk -F'\t' -v n="conn-${idx}" '$2==n{found=1} END{exit !found}'; do
    idx=$((idx + 1))
  done
  echo "conn-${idx}"
}

get_default_port() {
  local last_port
  last_port="$(parse_connections | awk -F'\t' 'END{print $1}')"
  local cand=8443
  if [[ -n "$last_port" && "$last_port" =~ ^[0-9]+$ ]] && (( last_port < 65535 )); then
    cand=$((last_port + 1))
  fi
  while grep -qE "^# BEGIN PORT ${cand}(\s|\$)" "$CFG" 2>/dev/null; do
    cand=$((cand + 1))
    (( cand > 65535 )) && cand=8443
  done
  echo "$cand"
}

add_connection() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] HAProxy is not initialized yet. Run option 1 first.${NC}"
    return
  fi

  header "Add Connection"
  show_detected_interfaces
  echo ""
  echo -e "${DIM}Press Enter to accept the default in parentheses, or type 'q' to cancel.${NC}"
  echo ""

  local def_name def_port def_ip
  def_name="$(get_default_conn_name)"
  def_port="$(get_default_port)"
  def_ip="$(get_default_remote_ip)"

  local cname="" lport="" dip="" srcip=""
  while true; do
    read -r -p "Connection name (${def_name}): " cname
    [[ "${cname,,}" == "q" ]] && return 0
    cname="${cname:-$def_name}"
    cname="$(echo "$cname" | sed 's/|/-/g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [[ -z "$cname" ]]; then
      echo -e "${RED}[!] Invalid name.${NC}"
      continue
    fi
    if parse_connections | awk -F'\t' -v n="$cname" '$2==n{found=1} END{exit !found}'; then
      echo -e "${RED}[!] A connection named '${cname}' already exists.${NC}"
      continue
    fi
    break
  done

  if [[ "$cname" =~ ^[0-9]+$ ]] && (( cname >= 1 && cname <= 65535 )) && ! grep -qE "^# BEGIN PORT ${cname}(\s|\$)" "$CFG" 2>/dev/null; then
    def_port="$cname"
  fi

  while true; do
    read -r -p "Port for '${cname}' (${def_port}): " lport
    [[ "${lport,,}" == "q" ]] && return 0
    lport="${lport:-$def_port}"
    if ! [[ "$lport" =~ ^[0-9]+$ ]] || (( lport < 1 || lport > 65535 )); then
      echo -e "${RED}[!] Invalid port number.${NC}"
      continue
    fi
    if grep -qE "^# BEGIN PORT ${lport}(\s|\$)" "$CFG"; then
      echo -e "${RED}[!] Port ${lport} is already configured. Manage it in Manage Connections.${NC}"
      continue
    fi
    break
  done

  while true; do
    read -r -p "Remote destination IP for '${cname}' (${def_ip}): " dip
    [[ "${dip,,}" == "q" ]] && return 0
    dip="${dip:-$def_ip}"
    if [[ -z "$dip" ]]; then
      echo -e "${RED}[!] Invalid IP address.${NC}"
      continue
    fi
    break
  done

  check_iptables_dnat "$lport"

  srcip="$(resolve_local_source_ip "$dip")"
  local src_opt=""
  if [[ -n "$srcip" ]]; then
    src_opt=" source ${srcip}"
    echo -e "${CYAN}[*] Auto-pinned local source IP: ${BOLD}${srcip}${NC}"
  else
    echo -e "${YELLOW}[*] No explicit local source IP detected; using kernel auto-route.${NC}"
  fi

  local tmp_bak="/tmp/haproxy.cfg.preadd.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg

  {
    echo ""
    echo "# BEGIN PORT ${lport} | ${cname}"
    echo "frontend ft_${lport}"
    echo "    bind *:${lport}"
    echo "    default_backend bk_${lport}"
    echo ""
    echo "backend bk_${lport}"
    echo "    server primary ${dip}:${lport}${src_opt} check inter 5s fall 3 rise 2"
    echo "# END PORT ${lport}"
  } >> "$CFG"

  if validate_and_reload "$tmp_bak"; then
    echo -e "${GREEN}[+] Added '${cname}': *:${lport} -> ${dip}:${lport}${src_opt}${NC}"
  fi
  rm -f "$tmp_bak"
}

# ------------------------------------------------------------------------------
# 3. Manage Connections (Per-Connection Operations)
# ------------------------------------------------------------------------------
conn_live_stats() {
  local port="$1" cname="$2" target="$3"
  local dport="${target##*:}"
  header "Live Status · ${cname} (port ${port})"

  if [[ -S "$SOCK" ]]; then
    python3 - "$SOCK" "$port" <<'PY'
import socket, sys
sock, port = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(sock)
s.sendall(b"show stat\n")
data = b""
while True:
    c = s.recv(4096)
    if not c: break
    data += c
s.close()

print(f"{'SERVER':<12} {'STATUS':<8} {'ACTIVE':>7} {'PEAK':>7} {'TOTAL':>9} {'IN(MiB)':>9} {'OUT(MiB)':>9} {'ECON':>6} {'CHECK':<8}")
print("─" * 82)
rows = 0
for line in data.decode(errors="ignore").splitlines():
    if line.startswith(f"bk_{port},") and ",BACKEND," not in line:
        c = line.split(",")
        srv = c[1]
        st = c[17]
        scur = c[4] or "0"
        smax = c[5] or "0"
        stot = c[7] or "0"
        bin_mb = int(c[8] or 0) / 1048576.0
        bout_mb = int(c[9] or 0) / 1048576.0
        econ = c[13] or "0"
        chk = c[36] or "-"
        print(f"{srv:<12} {st:<8} {scur:>7} {smax:>7} {stot:>9} {bin_mb:>9.1f} {bout_mb:>9.1f} {econ:>6} {chk:<8}")
        rows += 1
if rows == 0:
    print("(no live stats — connection may be stopped)")
PY
  else
    echo -e "${YELLOW}[!] Admin socket ${SOCK} not found.${NC}"
  fi

  echo ""
  echo -e "${BLUE}${BOLD}Kernel TCP Socket States:${NC}"
  echo -n "  Frontend (:${port}): "
  ss -tan sport = :"$port" 2>/dev/null | awk 'NR>1{s[$1]++} END{if(length(s)==0) printf "(none)"; else for(k in s) printf "%s=%d ", k, s[k]; print ""}'
  echo -n "  Backend  (:${dport}): "
  ss -tan dport = :"$dport" 2>/dev/null | awk 'NR>1{s[$1]++} END{if(length(s)==0) printf "(none)"; else for(k in s) printf "%s=%d ", k, s[k]; print ""}'
}

conn_toggle_stop_start() {
  local port="$1" cname="$2" cur_state="$3"
  local tmp_bak="/tmp/haproxy.cfg.tog.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg

  python3 - "$CFG" "$port" "$cur_state" <<'PY'
import re, sys
cfg, port, cur_state = sys.argv[1:4]
lines = open(cfg).read().splitlines()
in_blk = False
in_fe = False
out = []
for l in lines:
    if re.match(rf"^# BEGIN PORT {port}(\s|$)", l):
        in_blk = True
    if in_blk and re.match(rf"^# END PORT {port}\s*$", l):
        in_blk = False
        in_fe = False
    if in_blk and l.strip() == f"frontend ft_{port}":
        in_fe = True
        out.append(l)
        if cur_state == "ACTIVE":
            out.append("    disabled")
        continue
    if in_blk and in_fe and l.strip() == "disabled":
        continue
    if in_blk and l.strip().startswith("backend "):
        in_fe = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY

  if validate_and_reload "$tmp_bak"; then
    if [[ "$cur_state" == "ACTIVE" ]]; then
      echo -e "${YELLOW}[*] Stopped '${cname}' (port ${port}) — persists across reboots.${NC}"
    else
      echo -e "${GREEN}[+] Started '${cname}' (port ${port}).${NC}"
    fi
  fi
  rm -f "$tmp_bak"
}

conn_restart() {
  local port="$1" cname="$2" cur_state="$3"
  if [[ "$cur_state" == "STOPPED" ]]; then
    conn_toggle_stop_start "$port" "$cname" "STOPPED"
    return
  fi
  if [[ -S "$SOCK" ]]; then
    python3 - "$SOCK" "$port" <<'PY'
import socket, sys
sock, port = sys.argv[1], sys.argv[2]
def cmd(c):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2.0)
    s.connect(sock)
    s.sendall((c + "\n").encode())
    out = b""
    while True:
        ch = s.recv(4096)
        if not ch: break
        out += ch
    s.close()
    return out.decode(errors="ignore")
try:
    for line in cmd("show stat").splitlines():
        if line.startswith(f"bk_{port},") and ",BACKEND," not in line:
            srv = line.split(",")[1]
            cmd(f"shutdown sessions server bk_{port}/{srv}")
except Exception:
    pass
PY
  fi
  systemctl reload haproxy
  echo -e "${GREEN}[+] Restarted '${cname}' (port ${port}) and recycled active sessions.${NC}"
}

conn_rename() {
  local port="$1" cname="$2"
  header "Rename · ${cname}"
  read -r -p "New name (Enter to go back): " new_name
  [[ -z "$new_name" ]] && return 0
  new_name="$(echo "$new_name" | sed 's/|/-/g; s/^[[:space:]]*//; s/[[:space:]]*$//')"
  [[ -z "$new_name" ]] && { echo -e "${RED}[!] Invalid name.${NC}"; return; }

  local tmp_bak="/tmp/haproxy.cfg.ren.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$port" "$new_name" <<'PY'
import re, sys
cfg, port, new_name = sys.argv[1:4]
lines = open(cfg).read().splitlines()
out = [f"# BEGIN PORT {port} | {new_name}" if re.match(rf"^# BEGIN PORT {port}(\s|$)", l) else l for l in lines]
open(cfg, "w").write("\n".join(out) + "\n")
PY
  if validate_and_reload "$tmp_bak"; then
    echo -e "${GREEN}[+] Renamed port ${port} to '${new_name}'.${NC}"
  fi
  rm -f "$tmp_bak"
}

conn_manage_failover() {
  local port="$1" cname="$2"
  header "Failover Backup · ${cname}"
  read -r -p "Backup IP (or 'remove' to clear, Enter to go back): " bip
  [[ -z "$bip" ]] && return 0

  local bport="$port" bsrc=""
  if [[ "${bip,,}" != "remove" ]]; then
    read -r -p "Backup port [${port}]: " bport_in
    bport="${bport_in:-$port}"
    bsrc="$(resolve_local_source_ip "$bip")"
  fi

  local tmp_bak="/tmp/haproxy.cfg.fo.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$port" "$bip" "$bport" "$bsrc" <<'PY'
import re, sys
cfg, port, bip, bport, bsrc = sys.argv[1:6]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if re.match(rf"^# BEGIN PORT {port}(\s|$)", l):
        in_blk = True
    if in_blk and l.strip().startswith("server ") and l.strip().endswith(" backup"):
        continue
    if re.match(rf"^# END PORT {port}\s*$", l):
        if bip.lower() != "remove":
            src_opt = f" source {bsrc}" if bsrc else ""
            out.append(f"    server backup_1 {bip}:{bport}{src_opt} check inter 5s fall 3 rise 2 backup")
        in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

conn_edit_dest_port() {
  local port="$1" cname="$2"
  header "Custom Destination Port · ${cname}"
  read -r -p "New destination port (Enter to go back): " dport
  [[ -z "$dport" ]] && return 0
  if ! [[ "$dport" =~ ^[0-9]+$ ]] || (( dport < 1 || dport > 65535 )); then
    echo -e "${RED}[!] Invalid port.${NC}"; return
  fi

  local tmp_bak="/tmp/haproxy.cfg.dp.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$port" "$dport" <<'PY'
import re, sys
cfg, port, dport = sys.argv[1:4]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if re.match(rf"^# BEGIN PORT {port}(\s|$)", l): in_blk = True
    if in_blk and l.strip().startswith("server ") and not l.strip().endswith(" backup"):
        l = re.sub(r"(\s+server\s+\S+\s+[^:\s]+:)\d+", rf"\g<1>{dport}", l)
    if re.match(rf"^# END PORT {port}\s*$", l): in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

conn_toggle_proxy_v2() {
  local port="$1" cname="$2"
  local tmp_bak="/tmp/haproxy.cfg.pp.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$port" <<'PY'
import re, sys
cfg, port = sys.argv[1], sys.argv[2]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
action = None
for l in lines:
    if re.match(rf"^# BEGIN PORT {port}(\s|$)", l): in_blk = True
    if in_blk and l.strip().startswith("server "):
        if " send-proxy-v2" in l:
            l = l.replace(" send-proxy-v2", "")
            action = "DISABLED"
        else:
            l = l.replace(" check ", " send-proxy-v2 check ")
            action = "ENABLED"
    if re.match(rf"^# END PORT {port}\s*$", l): in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
print(f"PROXY protocol v2 {action} on port {port}.")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

conn_edit_source_ip() {
  local port="$1" cname="$2"
  header "Source IP Pinning · ${cname}"
  show_detected_interfaces
  echo ""
  read -r -p "Local source IP (or 'auto' to unpin, Enter to go back): " srcip
  [[ -z "$srcip" ]] && return 0

  local tmp_bak="/tmp/haproxy.cfg.src.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$port" "$srcip" <<'PY'
import re, sys
cfg, port, srcip = sys.argv[1:4]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if re.match(rf"^# BEGIN PORT {port}(\s|$)", l): in_blk = True
    if in_blk and l.strip().startswith("server "):
        l = re.sub(r"\s+source\s+\S+", "", l)
        if srcip.lower() != "auto":
            l = l.replace(" check ", f" source {srcip} check ")
    if re.match(rf"^# END PORT {port}\s*$", l): in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

conn_remove() {
  local port="$1" cname="$2"
  read -r -p "Remove connection '${cname}' (port ${port})? [y/N]: " ans
  [[ "${ans,,}" != "y" ]] && return 1
  local tmp_bak="/tmp/haproxy.cfg.predel.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  sed -i -E "/^# BEGIN PORT ${port}(\s|$)/,/^# END PORT ${port}$/d" "$CFG"
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
  return 0
}

manage_single_connection() {
  local port="$1"
  while true; do
    clear 2>/dev/null || true
    local info
    info="$(parse_connections | awk -F'\t' -v p="$port" '$1==p{print; exit}')"
    [[ -z "$info" ]] && return 0
    IFS=$'\t' read -r _p cname target src state pp backup <<< "$info"

    local st_badge="${GREEN}${BOLD}ACTIVE${NC}"
    local toggle_label="Stop Connection"
    if [[ "$state" == "STOPPED" ]]; then
      st_badge="${RED}${BOLD}STOPPED${NC}"
      toggle_label="Start Connection"
    fi

    echo -e "${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
    echo -e "  ${WHITE}${cname}${NC}  ${DIM}(port ${port})${NC}"
    echo -e "${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
    echo -e "  State: ${st_badge}  ${DIM}│${NC}  Target: ${WHITE}${target}${NC}"
    echo -e "  Source: ${CYAN}${src}${NC}  ${DIM}│${NC}  PROXY v2: ${WHITE}${pp}${NC}  ${DIM}│${NC}  Backup: ${WHITE}${backup}${NC}"
    echo ""
    echo -e "  ${YELLOW}1)${NC} Live Status & Stats"
    echo -e "  ${YELLOW}2)${NC} ${toggle_label}"
    echo -e "  ${YELLOW}3)${NC} Restart Connection"
    echo ""
    echo -e "  ${YELLOW}4)${NC} Rename Connection"
    echo -e "  ${YELLOW}5)${NC} Failover Backup Server"
    echo -e "  ${YELLOW}6)${NC} Custom Destination Port"
    echo -e "  ${YELLOW}7)${NC} PROXY Protocol v2"
    echo -e "  ${YELLOW}8)${NC} Source IP Pinning"
    echo ""
    echo -e "  ${RED}9)${NC} Remove Connection"
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read_key "${CYAN}Select [0-9]: ${NC}"
    case "$REPLY" in
      1) conn_live_stats "$port" "$cname" "$target"; pause ;;
      2) conn_toggle_stop_start "$port" "$cname" "$state"; pause ;;
      3) conn_restart "$port" "$cname" "$state"; pause ;;
      4) conn_rename "$port" "$cname"; pause ;;
      5) conn_manage_failover "$port" "$cname"; pause ;;
      6) conn_edit_dest_port "$port" "$cname"; pause ;;
      7) conn_toggle_proxy_v2 "$port" "$cname"; pause ;;
      8) conn_edit_source_ip "$port" "$cname"; pause ;;
      9) if conn_remove "$port" "$cname"; then pause; return 0; fi ;;
      0|"") return 0 ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 0.6 ;;
    esac
  done
}

manage_connections_menu() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] HAProxy is not initialized yet. Run option 1 first.${NC}"
    pause
    return
  fi

  while true; do
    clear 2>/dev/null || true
    header "Manage Connections"

    local -a ports=() names=() targets=() states=()
    while IFS=$'\t' read -r p n t _s st _pp _bk; do
      [[ -z "$p" ]] && continue
      ports+=("$p")
      names+=("$n")
      targets+=("$t")
      states+=("$st")
    done < <(parse_connections)

    local count="${#ports[@]}"
    if (( count == 0 )); then
      echo "  No connections configured yet."
      pause
      return 0
    fi

    local live_map=""
    if [[ -S "$SOCK" ]]; then
      live_map="$(python3 - "$SOCK" <<'PY'
import socket, sys
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2.0)
    s.connect(sys.argv[1])
    s.sendall(b"show stat\n")
    d = b""
    while True:
        c = s.recv(4096)
        if not c: break
        d += c
    s.close()
    for l in d.decode(errors="ignore").splitlines():
        if l.startswith("bk_") and ",BACKEND," not in l:
            c = l.split(",")
            print(f"{c[0][3:]}\t{c[17]}\t{c[4] or '0'}")
except Exception:
    pass
PY
)"
    fi

    printf "  ${DIM}%-4s %-18s %-7s %-21s %-9s %s${NC}\n" "#" "NAME" "PORT" "TARGET" "STATE" "ACTIVE"
    echo -e "  ${DIM}────────────────────────────────────────────────────────────────────${NC}"
    local i
    for (( i=0; i<count; i++ )); do
      local idx=$((i + 1))
      local p="${ports[$i]}" n="${names[$i]}" t="${targets[$i]}" st="${states[$i]}"
      local live_st="$st" scur="0" badge=""
      if [[ "$st" == "STOPPED" ]]; then
        badge="${RED}STOPPED${NC}"
      else
        local lm
        lm="$(echo "$live_map" | awk -F'\t' -v p="$p" '$1==p{print $2"\t"$3; exit}')"
        if [[ -n "$lm" ]]; then
          live_st="${lm%%$'\t'*}"
          scur="${lm#*$'\t'}"
        fi
        if [[ "$live_st" == "UP" ]]; then
          badge="${GREEN}UP${NC}     "
        else
          badge="${YELLOW}${live_st}${NC}"
        fi
      fi
      printf "  ${YELLOW}%-4s${NC} ${WHITE}%-18s${NC} %-7s %-21s %b   %s\n" "${idx})" "$n" "$p" "$t" "$badge" "$scur"
    done

    echo ""
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    local pick=""
    if (( count <= 9 )); then
      read_key "${CYAN}Select connection [1-${count}, 0=Back]: ${NC}"
      pick="$REPLY"
    else
      read -r -p "$(echo -e "${CYAN}Select connection [1-${count}, Enter=Back]: ${NC}")" pick
    fi

    [[ -z "$pick" || "$pick" == "0" ]] && return 0
    if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= count )); then
      manage_single_connection "${ports[$((pick - 1))]}"
    else
      echo -e "${RED}Invalid selection.${NC}"
      sleep 0.6
    fi
  done
}

# ------------------------------------------------------------------------------
# 4. Optional Features (Global)
# ------------------------------------------------------------------------------
toggle_web_stats() {
  header "Web Stats Dashboard"
  if grep -q "^# BEGIN WEBSTATS$" "$CFG"; then
    read -r -p "Web Stats is ENABLED. Disable it? [y/N]: " ans
    if [[ "${ans,,}" == "y" ]]; then
      local tmp_bak="/tmp/haproxy.cfg.stats.$$"
      cp "$CFG" "$tmp_bak"
      backup_cfg
      sed -i "/^# BEGIN WEBSTATS$/,/^# END WEBSTATS$/d" "$CFG"
      validate_and_reload "$tmp_bak"
      rm -f "$tmp_bak"
    fi
  else
    read -r -p "Stats port [8404]: " sport
    sport="${sport:-8404}"
    read -r -p "Bind address [127.0.0.1]: " sbind
    sbind="${sbind:-127.0.0.1}"
    read -r -p "Username [admin]: " suser
    suser="${suser:-admin}"
    read -r -s -p "Password (Enter to go back): " spass
    echo ""
    [[ -z "$spass" ]] && return 0

    local tmp_bak="/tmp/haproxy.cfg.stats.$$"
    cp "$CFG" "$tmp_bak"
    backup_cfg
    cat >> "$CFG" <<EOF

# BEGIN WEBSTATS
listen stats
    bind ${sbind}:${sport}
    mode http
    stats enable
    stats uri /stats
    stats refresh 5s
    stats auth ${suser}:${spass}
# END WEBSTATS
EOF
    if validate_and_reload "$tmp_bak"; then
      echo -e "${GREEN}[+] Web Stats available at http://${sbind}:${sport}/stats${NC}"
    fi
    rm -f "$tmp_bak"
  fi
}

toggle_bbr() {
  header "BBR & TCP Sysctl Tuning"
  local cur_cc cur_q cur_nlb
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  cur_q="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  cur_nlb="$(sysctl -n net.ipv4.ip_nonlocal_bind 2>/dev/null || echo unknown)"
  echo -e "Current: congestion=${BOLD}${cur_cc}${NC}  qdisc=${BOLD}${cur_q}${NC}  ip_nonlocal_bind=${BOLD}${cur_nlb}${NC}"
  read -r -p "Apply BBR + fq + ip_nonlocal_bind + backlog tuning? [y/N]: " ans
  if [[ "${ans,,}" == "y" ]]; then
    apply_bbr_sysctl
    echo -e "${GREEN}[+] Applied tuning (${SYSCTL_FILE}).${NC}"
  fi
}

edit_tuning_params() {
  while true; do
    clear 2>/dev/null || true
    load_tuning_state
    header "HAProxy Tuning Parameters"
    echo -e "  ${DIM}Parameters marked 'default' update automatically on new releases.${NC}"
    echo -e "  ${DIM}Parameters marked 'custom' are preserved across updates.${NC}"
    echo ""
    echo -e "  ${YELLOW}1)${NC} Max Connections         : ${WHITE}${MAXCONN_VAL}${NC}  ${DIM}(${MAXCONN_MODE}, default: ${DEFAULT_MAXCONN})${NC}"
    echo -e "  ${YELLOW}2)${NC} Idle Tunnel Timeout     : ${WHITE}${TUNNEL_VAL}${NC}  ${DIM}(${TUNNEL_MODE}, default: ${DEFAULT_TUNNEL})${NC}"
    echo -e "  ${YELLOW}3)${NC} Half-Close Fin Timeout  : ${WHITE}${FIN_VAL}${NC}  ${DIM}(${FIN_MODE}, default: ${DEFAULT_FIN})${NC}"
    echo ""
    echo -e "  ${YELLOW}4)${NC} Reset All to Defaults"
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read_key "${CYAN}Select [0-4]: ${NC}"

    local changed=0 val=""
    case "$REPLY" in
      1)
        read -r -p "New maxconn (or 'default', Enter to go back): " val
        [[ -z "$val" ]] && continue
        if [[ "${val,,}" == "default" ]]; then
          MAXCONN_MODE="default"; MAXCONN_VAL="$DEFAULT_MAXCONN"; changed=1
        elif [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 100 && val <= 1000000 )); then
          MAXCONN_MODE="custom"; MAXCONN_VAL="$val"; changed=1
        else
          echo -e "${RED}[!] Invalid value.${NC}"; pause; continue
        fi
        ;;
      2)
        read -r -p "New timeout tunnel e.g. 30m, 1h, 2h (or 'default', Enter to go back): " val
        [[ -z "$val" ]] && continue
        if [[ "${val,,}" == "default" ]]; then
          TUNNEL_MODE="default"; TUNNEL_VAL="$DEFAULT_TUNNEL"; changed=1
        elif [[ "$val" =~ ^[0-9]+(ms|s|m|h|d)$ ]]; then
          TUNNEL_MODE="custom"; TUNNEL_VAL="$val"; changed=1
        else
          echo -e "${RED}[!] Invalid duration format (use e.g. 30m, 1h).${NC}"; pause; continue
        fi
        ;;
      3)
        read -r -p "New client-fin/server-fin timeout e.g. 15s, 30s (or 'default', Enter to go back): " val
        [[ -z "$val" ]] && continue
        if [[ "${val,,}" == "default" ]]; then
          FIN_MODE="default"; FIN_VAL="$DEFAULT_FIN"; changed=1
        elif [[ "$val" =~ ^[0-9]+(ms|s|m|h|d)$ ]]; then
          FIN_MODE="custom"; FIN_VAL="$val"; changed=1
        else
          echo -e "${RED}[!] Invalid duration format (use e.g. 15s, 30s).${NC}"; pause; continue
        fi
        ;;
      4)
        MAXCONN_MODE="default"; MAXCONN_VAL="$DEFAULT_MAXCONN"
        TUNNEL_MODE="default"; TUNNEL_VAL="$DEFAULT_TUNNEL"
        FIN_MODE="default"; FIN_VAL="$DEFAULT_FIN"
        changed=1
        ;;
      0|"") return 0 ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 0.6; continue ;;
    esac

    if (( changed == 1 )); then
      local tmp_bak="/tmp/haproxy.cfg.tune.$$"
      cp "$CFG" "$tmp_bak"
      backup_cfg
      write_managed_cfg
      if validate_and_reload "$tmp_bak"; then
        save_tuning_state
      fi
      rm -f "$tmp_bak"
      pause
    fi
  done
}

features_menu() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] Run option 1 (Install & Update) first.${NC}"
    pause
    return
  fi
  while true; do
    clear 2>/dev/null || true
    header "Optional Features"
    echo -e "  ${YELLOW}1)${NC} Web Stats Dashboard"
    echo -e "  ${YELLOW}2)${NC} BBR & TCP Sysctl Tuning"
    echo -e "  ${YELLOW}3)${NC} HAProxy Tuning Parameters"
    echo ""
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read_key "${CYAN}Select [0-3]: ${NC}"
    case "$REPLY" in
      1) toggle_web_stats; pause ;;
      2) toggle_bbr; pause ;;
      3) edit_tuning_params ;;
      0|"") return 0 ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 0.6 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 5. Listeners & Logs
# ------------------------------------------------------------------------------
view_logs() {
  header "Active Listeners"
  ss -lntp | grep haproxy || echo "(none)"
  header "Recent HAProxy Logs"
  journalctl -u haproxy -n 25 --no-pager || true
}

# ------------------------------------------------------------------------------
# 6. Backup & Restore
# ------------------------------------------------------------------------------
backup_restore_menu() {
  mkdir -p "$BACKUP_DIR"
  while true; do
    clear 2>/dev/null || true
    header "Backup & Restore"
    ls -lt "$BACKUP_DIR" | head -n 10
    echo ""
    echo -e "  ${YELLOW}1)${NC} Create Backup Now"
    echo -e "  ${YELLOW}2)${NC} Restore Backup"
    echo ""
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read_key "${CYAN}Select [0-2]: ${NC}"
    case "$REPLY" in
      1)
        backup_cfg
        echo -e "${GREEN}[+] Backup saved to ${BACKUP_DIR}.${NC}"
        pause
        ;;
      2)
        read -r -p "Exact backup filename (Enter to go back): " bfile
        [[ -z "$bfile" ]] && continue
        if [[ -f "${BACKUP_DIR}/${bfile}" ]]; then
          local tmp_bak="/tmp/haproxy.cfg.prerestore.$$"
          cp "$CFG" "$tmp_bak"
          cp "${BACKUP_DIR}/${bfile}" "$CFG"
          validate_and_reload "$tmp_bak"
          rm -f "$tmp_bak"
        else
          echo -e "${RED}[!] File not found.${NC}"
        fi
        pause
        ;;
      0|"") return 0 ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 0.6 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 7. Stop & Uninstall
# ------------------------------------------------------------------------------
uninstall_haproxy() {
  header "Stop & Uninstall"
  read -r -p "Stop and disable haproxy.service? [y/N]: " ans
  if [[ "${ans,,}" == "y" ]]; then
    systemctl disable --now haproxy || true
    echo -e "${YELLOW}[*] HAProxy stopped and disabled. Config kept at ${CFG}.${NC}"
    read -r -p "Also remove haproxy package and CLI binaries? [y/N]: " ans2
    if [[ "${ans2,,}" == "y" ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq haproxy
      rm -f "$LIMITS_DROPIN" "$INSTALL_BIN" "$ALIAS_BIN" "$STATE_FILE"
      systemctl daemon-reload
      echo -e "${GREEN}[+] HAProxy and CLI removed.${NC}"
    fi
  fi
}

# ------------------------------------------------------------------------------
# Main Menu Loop
# ------------------------------------------------------------------------------
require_root
if [[ "${1:-}" == "--post-update" ]]; then
  install_and_update --post-update
  pause
fi
while true; do
  clear 2>/dev/null || true
  st_badge="${RED}${BOLD}stopped${NC}"
  systemctl is-active --quiet haproxy 2>/dev/null && st_badge="${GREEN}${BOLD}running${NC}"
  pcount=0
  [[ -f "$CFG" ]] && pcount="$(grep -c '^# BEGIN PORT ' "$CFG" 2>/dev/null || true)"
  bbr_raw="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo off)"
  if [[ "$bbr_raw" == "bbr" ]]; then
    bbr_badge="${GREEN}bbr${NC}"
  else
    bbr_badge="${YELLOW}${bbr_raw}${NC}"
  fi

  echo -e "${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
  echo -e "  ${WHITE}haproxy-l4-manager${NC} ${MAGENTA}v${VERSION}${NC}  ${DIM}(haman)${NC}"
  echo -e "${CYAN}${BOLD}══════════════════════════════════════════════════${NC}"
  echo -e "  Service: ${st_badge}  ${DIM}│${NC}  Connections: ${WHITE}${pcount}${NC}  ${DIM}│${NC}  TCP: ${bbr_badge}"
  echo ""
  echo -e "  ${YELLOW}1)${NC} Install & Update"
  echo ""
  echo -e "  ${YELLOW}2)${NC} Add Connection"
  echo -e "  ${YELLOW}3)${NC} Manage Connections"
  echo ""
  echo -e "  ${YELLOW}4)${NC} Optional Features"
  echo -e "  ${YELLOW}5)${NC} Listeners & Logs"
  echo -e "  ${YELLOW}6)${NC} Backup & Restore"
  echo ""
  echo -e "  ${RED}7)${NC} Stop & Uninstall"
  echo -e "  ${DIM}0) Exit${NC}"
  echo ""
  read_key "${CYAN}Select [0-7]: ${NC}"
  case "$REPLY" in
    1) install_and_update; pause ;;
    2) add_connection; pause ;;
    3) manage_connections_menu ;;
    4) features_menu ;;
    5) view_logs; pause ;;
    6) backup_restore_menu ;;
    7) uninstall_haproxy; pause ;;
    0|"") exit 0 ;;
    *) echo -e "${RED}Invalid choice.${NC}"; sleep 0.6 ;;
  esac
done
