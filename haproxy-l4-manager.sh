#!/bin/sh
[ -z "${BASH_VERSION:-}" ] && exec bash "$0" "$@"
# ==============================================================================
# haproxy-l4-manager (haman) — Interactive HAProxy L4 TCP Forwarder Manager
# Features: Zero-copy splice-auto, automatic source-IP pinning across any
#           tunnel/overlay interface, half-close timeout hardening, BBR + fq +
#           ip_nonlocal_bind tuning, failover backends, PROXY protocol v2,
#           Web Stats UI, live admin.sock telemetry, and atomic rollbacks.
# ==============================================================================
set -euo pipefail

VERSION="1.1.0"
REPO_RAW_URL="https://raw.githubusercontent.com/Belboy47/haproxy-l4-manager/main/haproxy-l4-manager.sh"
CFG="/etc/haproxy/haproxy.cfg"
BACKUP_DIR="/etc/haproxy/backups"
SOCK="/run/haproxy/admin.sock"
LIMITS_DROPIN="/etc/systemd/system/haproxy.service.d/limits.conf"
SYSCTL_FILE="/etc/sysctl.d/99-haproxy-l4-manager.conf"
INSTALL_BIN="/usr/local/bin/haproxy-l4-manager"
ALIAS_BIN="/usr/local/bin/haman"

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

pause() {
  echo ""
  read -r -p "$(echo -e "${DIM}Press Enter to continue...${NC}")" _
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

install_cli_binary() {
  local src_script="$1"
  local tmp_dl="/tmp/haproxy-l4-manager.dl.$$"
  if command -v curl >/dev/null 2>&1; then
    if curl -fsSL --max-time 8 "$REPO_RAW_URL" -o "$tmp_dl" 2>/dev/null && grep -q "haproxy-l4-manager" "$tmp_dl" && bash -n "$tmp_dl" 2>/dev/null; then
      cp "$tmp_dl" "$INSTALL_BIN"
      chmod +x "$INSTALL_BIN"
      ln -sf "$INSTALL_BIN" "$ALIAS_BIN"
      rm -f "$tmp_dl"
      echo -e "${GREEN}[+] CLI updated to latest release (${INSTALL_BIN} & haman).${NC}"
      return 0
    fi
    rm -f "$tmp_dl"
  fi
  if [[ -f "$src_script" && "$(realpath "$src_script" 2>/dev/null || echo "$src_script")" != "$INSTALL_BIN" ]]; then
    cp "$src_script" "$INSTALL_BIN"
    chmod +x "$INSTALL_BIN"
  fi
  ln -sf "$INSTALL_BIN" "$ALIAS_BIN"
  echo -e "${GREEN}[+] CLI installed (${INSTALL_BIN} & haman).${NC}"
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
    # Only display interfaces that have a point-to-point peer or look like a private/tunnel link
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

list_managed_ports() {
  grep -oE '^# BEGIN PORT [0-9]+' "$CFG" 2>/dev/null | awk '{print $4}' || true
}

# ------------------------------------------------------------------------------
# 1. Install & Update
# ------------------------------------------------------------------------------
install_and_update() {
  header "Install & Update"
  backup_cfg

  echo -e "${BLUE}[*] Installing/updating haproxy and python3...${NC}"
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq haproxy python3

  echo -e "${BLUE}[*] Configuring systemd FD limit (LimitNOFILE=65536)...${NC}"
  mkdir -p "$(dirname "$LIMITS_DROPIN")"
  cat > "$LIMITS_DROPIN" <<'EOF'
[Service]
LimitNOFILE=65536
EOF

  echo -e "${BLUE}[*] Applying BBR + fq + ip_nonlocal_bind sysctl tuning...${NC}"
  apply_bbr_sysctl

  local threads
  threads="$(nproc)"
  echo -e "${DIM}Press Enter to accept defaults.${NC}"
  read -r -p "Max concurrent connections [32768]: " maxconn
  maxconn="${maxconn:-32768}"
  read -r -p "Idle tunnel timeout [1h]: " ttunnel
  ttunnel="${ttunnel:-1h}"
  read -r -p "Half-closed socket timeout [30s]: " tfin
  tfin="${tfin:-30s}"

  # Preserve existing managed port blocks and web stats block when updating
  local existing_blocks=""
  if [[ -f "$CFG" ]] && grep -q "^# BEGIN PORT " "$CFG"; then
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
    maxconn ${maxconn}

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
    timeout client-fin ${tfin}
    timeout server-fin ${tfin}
    timeout tunnel     ${ttunnel}
EOF

  if [[ -n "$existing_blocks" ]]; then
    printf "\n%s\n" "$existing_blocks" >> "$CFG"
    echo -e "${YELLOW}[*] Preserved existing port forward blocks.${NC}"
  fi

  haproxy -c -f "$CFG"
  systemctl daemon-reload
  systemctl enable --now haproxy
  systemctl restart haproxy

  install_cli_binary "$0"
  echo -e "${GREEN}[+] Ready — nbthread=${threads}, maxconn=${maxconn}, fin=${tfin}, BBR=on.${NC}"
}

# ------------------------------------------------------------------------------
# 2. Add Port Forward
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

add_port_forward() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] HAProxy is not initialized yet. Run option 1 first.${NC}"
    return
  fi

  header "Add Port Forward"
  show_detected_interfaces
  echo ""
  echo -e "${DIM}Leave any prompt blank and press Enter to go back one step.${NC}"
  echo ""

  local step=1 lport="" dip="" srcip=""
  while true; do
    if (( step == 1 )); then
      read -r -p "Port (e.g. 8443): " lport
      [[ -z "$lport" ]] && return 0
      if ! [[ "$lport" =~ ^[0-9]+$ ]] || (( lport < 1 || lport > 65535 )); then
        echo -e "${RED}[!] Invalid port number.${NC}"
        continue
      fi
      if grep -q "^# BEGIN PORT ${lport}$" "$CFG"; then
        echo -e "${RED}[!] Port ${lport} already exists. Remove it first or edit in Optional Features.${NC}"
        continue
      fi
      step=2
    elif (( step == 2 )); then
      read -r -p "Remote destination IP (port ${lport}): " dip
      if [[ -z "$dip" ]]; then
        step=1
        continue
      fi
      break
    fi
  done

  check_iptables_dnat "$lport"

  # Auto-pin local source IP matching the route to the destination IP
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
    echo "# BEGIN PORT ${lport}"
    echo "frontend ft_${lport}"
    echo "    bind *:${lport}"
    echo "    default_backend bk_${lport}"
    echo ""
    echo "backend bk_${lport}"
    echo "    server primary ${dip}:${lport}${src_opt} check inter 5s fall 3 rise 2"
    echo "# END PORT ${lport}"
  } >> "$CFG"

  if validate_and_reload "$tmp_bak"; then
    echo -e "${GREEN}[+] Forwarding *:${lport} -> ${dip}:${lport}${src_opt}${NC}"
  fi
  rm -f "$tmp_bak"
}

# ------------------------------------------------------------------------------
# 3. Remove Port Forward
# ------------------------------------------------------------------------------
remove_port_forward() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] HAProxy is not initialized.${NC}"; return
  fi
  header "Remove Port Forward"
  local ports
  ports="$(list_managed_ports)"
  if [[ -z "$ports" ]]; then
    echo "No managed ports configured."
    return
  fi
  echo -e "${BLUE}Configured ports:${NC}"
  echo "$ports" | sed 's/^/  • /'
  echo ""
  read -r -p "Port to remove (Enter to go back): " lport
  [[ -z "$lport" ]] && return 0
  if ! grep -q "^# BEGIN PORT ${lport}$" "$CFG"; then
    echo -e "${RED}[!] Port ${lport} not found.${NC}"; return
  fi

  local tmp_bak="/tmp/haproxy.cfg.predel.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  sed -i "/^# BEGIN PORT ${lport}$/,/^# END PORT ${lport}$/d" "$CFG"
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

# ------------------------------------------------------------------------------
# 4. Live Status & Traffic Stats
# ------------------------------------------------------------------------------
show_status() {
  header "Live Status & Stats"
  if ! systemctl is-active --quiet haproxy; then
    echo -e "${RED}[!] haproxy.service is NOT running.${NC}"
    return
  fi

  ps -eo pid,etime,pcpu,pmem,rss,args | awk '/\/usr\/sbin\/haproxy/ && !/awk/ {printf "PID %-7s  uptime=%-10s  CPU=%-5s  RAM=%.1f MiB\n", $1, $2, $3"%", $5/1024}'
  echo ""

  if [[ ! -S "$SOCK" ]]; then
    echo -e "${YELLOW}[!] Admin socket ${SOCK} not found.${NC}"
    return
  fi

  python3 - "$SOCK" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(sys.argv[1])
s.sendall(b"show stat\n")
data = b""
while True:
    c = s.recv(4096)
    if not c: break
    data += c
s.close()

print(f"{'PORT':<8} {'SERVER':<10} {'STATUS':<7} {'ACTIVE':>7} {'PEAK':>7} {'TOTAL':>9} {'IN(MiB)':>9} {'OUT(MiB)':>9} {'ECON':>6} {'CHECK':<8}")
print("─" * 88)
rows = 0
for line in data.decode(errors="ignore").splitlines():
    if line.startswith("bk_") and ",BACKEND," not in line:
        c = line.split(",")
        port = c[0].replace("bk_", "")
        srv = c[1]
        st = c[17]
        scur = c[4] or "0"
        smax = c[5] or "0"
        stot = c[7] or "0"
        bin_mb = int(c[8] or 0) / 1048576.0
        bout_mb = int(c[9] or 0) / 1048576.0
        econ = c[13] or "0"
        chk = c[36] or "-"
        print(f"{port:<8} {srv:<10} {st:<7} {scur:>7} {smax:>7} {stot:>9} {bin_mb:>9.1f} {bout_mb:>9.1f} {econ:>6} {chk:<8}")
        rows += 1
if rows == 0:
    print("(no port forwards configured yet)")
PY
}

# ------------------------------------------------------------------------------
# 5. Optional Features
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

manage_failover() {
  header "Failover Backup Server"
  local ports
  ports="$(list_managed_ports)"
  [[ -z "$ports" ]] && { echo "No managed ports configured."; return; }
  echo "$ports" | sed 's/^/  • /'
  echo ""
  read -r -p "Port to configure failover on (Enter to go back): " lport
  [[ -z "$lport" ]] && return 0
  grep -q "^# BEGIN PORT ${lport}$" "$CFG" || { echo -e "${RED}[!] Port not found.${NC}"; return; }

  read -r -p "Backup IP (or type 'remove' to clear backup, Enter to go back): " bip
  [[ -z "$bip" ]] && return 0

  local bport="$lport"
  local bsrc=""
  if [[ "${bip,,}" != "remove" ]]; then
    read -r -p "Backup port [${lport}]: " bport_in
    bport="${bport_in:-$lport}"
    bsrc="$(resolve_local_source_ip "$bip")"
  fi

  local tmp_bak="/tmp/haproxy.cfg.fo.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$lport" "$bip" "$bport" "$bsrc" <<'PY'
import sys
cfg, port, bip, bport, bsrc = sys.argv[1:6]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if l == f"# BEGIN PORT {port}":
        in_blk = True
    if in_blk and l.strip().startswith("server ") and l.strip().endswith(" backup"):
        continue
    if l == f"# END PORT {port}":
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

edit_backend_port() {
  header "Custom Destination Port"
  local ports
  ports="$(list_managed_ports)"
  [[ -z "$ports" ]] && { echo "No managed ports configured."; return; }
  echo "$ports" | sed 's/^/  • /'
  echo ""
  read -r -p "Local listen port to edit (Enter to go back): " lport
  [[ -z "$lport" ]] && return 0
  grep -q "^# BEGIN PORT ${lport}$" "$CFG" || { echo -e "${RED}[!] Port not found.${NC}"; return; }

  read -r -p "New destination port (Enter to go back): " dport
  [[ -z "$dport" ]] && return 0
  if ! [[ "$dport" =~ ^[0-9]+$ ]] || (( dport < 1 || dport > 65535 )); then
    echo -e "${RED}[!] Invalid port.${NC}"; return
  fi

  local tmp_bak="/tmp/haproxy.cfg.dp.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$lport" "$dport" <<'PY'
import re, sys
cfg, port, dport = sys.argv[1:4]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if l == f"# BEGIN PORT {port}": in_blk = True
    if in_blk and l.strip().startswith("server ") and not l.strip().endswith(" backup"):
        l = re.sub(r"(\s+server\s+\S+\s+[^:\s]+:)\d+", rf"\g<1>{dport}", l)
    if l == f"# END PORT {port}": in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

toggle_proxy_protocol() {
  header "PROXY Protocol v2"
  local ports
  ports="$(list_managed_ports)"
  [[ -z "$ports" ]] && { echo "No managed ports configured."; return; }
  echo "$ports" | sed 's/^/  • /'
  echo ""
  read -r -p "Port to toggle send-proxy-v2 on (Enter to go back): " lport
  [[ -z "$lport" ]] && return 0
  grep -q "^# BEGIN PORT ${lport}$" "$CFG" || { echo -e "${RED}[!] Port not found.${NC}"; return; }

  local tmp_bak="/tmp/haproxy.cfg.pp.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$lport" <<'PY'
import sys
cfg, port = sys.argv[1], sys.argv[2]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
action = None
for l in lines:
    if l == f"# BEGIN PORT {port}": in_blk = True
    if in_blk and l.strip().startswith("server "):
        if " send-proxy-v2" in l:
            l = l.replace(" send-proxy-v2", "")
            action = "DISABLED"
        else:
            l = l.replace(" check ", " send-proxy-v2 check ")
            action = "ENABLED"
    if l == f"# END PORT {port}": in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
print(f"PROXY protocol v2 {action} on port {port}.")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

edit_source_ip() {
  header "Source IP Pinning Override"
  local ports
  ports="$(list_managed_ports)"
  [[ -z "$ports" ]] && { echo "No managed ports configured."; return; }
  echo "$ports" | sed 's/^/  • /'
  echo ""
  read -r -p "Port to edit source IP on (Enter to go back): " lport
  [[ -z "$lport" ]] && return 0
  grep -q "^# BEGIN PORT ${lport}$" "$CFG" || { echo -e "${RED}[!] Port not found.${NC}"; return; }

  read -r -p "Local source IP (or 'auto' to unpin, Enter to go back): " srcip
  [[ -z "$srcip" ]] && return 0

  local tmp_bak="/tmp/haproxy.cfg.src.$$"
  cp "$CFG" "$tmp_bak"
  backup_cfg
  python3 - "$CFG" "$lport" "$srcip" <<'PY'
import re, sys
cfg, port, srcip = sys.argv[1:4]
lines = open(cfg).read().splitlines()
in_blk = False
out = []
for l in lines:
    if l == f"# BEGIN PORT {port}": in_blk = True
    if in_blk and l.strip().startswith("server "):
        l = re.sub(r"\s+source\s+\S+", "", l)
        if srcip.lower() != "auto":
            l = l.replace(" check ", f" source {srcip} check ")
    if l == f"# END PORT {port}": in_blk = False
    out.append(l)
open(cfg, "w").write("\n".join(out) + "\n")
PY
  validate_and_reload "$tmp_bak"
  rm -f "$tmp_bak"
}

features_menu() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] Run option 1 (Install & Update) first.${NC}"; return
  fi
  while true; do
    header "Optional Features"
    echo -e "  ${YELLOW}1)${NC} Web Stats Dashboard"
    echo -e "  ${YELLOW}2)${NC} BBR & TCP Sysctl Tuning"
    echo ""
    echo -e "  ${YELLOW}3)${NC} Failover Backup Server"
    echo -e "  ${YELLOW}4)${NC} Custom Destination Port"
    echo -e "  ${YELLOW}5)${NC} PROXY Protocol v2"
    echo -e "  ${YELLOW}6)${NC} Source IP Pinning Override"
    echo ""
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read -r -p "Select [0-6]: " fc
    case "$fc" in
      1) toggle_web_stats; pause ;;
      2) toggle_bbr; pause ;;
      3) manage_failover; pause ;;
      4) edit_backend_port; pause ;;
      5) toggle_proxy_protocol; pause ;;
      6) edit_source_ip; pause ;;
      0|"") return 0 ;;
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 6. Listeners & Logs
# ------------------------------------------------------------------------------
view_logs() {
  header "Active Listeners"
  ss -lntp | grep haproxy || echo "(none)"
  header "Recent HAProxy Logs"
  journalctl -u haproxy -n 25 --no-pager || true
}

# ------------------------------------------------------------------------------
# 7. Backup & Restore
# ------------------------------------------------------------------------------
backup_restore_menu() {
  mkdir -p "$BACKUP_DIR"
  while true; do
    header "Backup & Restore"
    ls -lt "$BACKUP_DIR" | head -n 10
    echo ""
    echo -e "  ${YELLOW}1)${NC} Create Backup Now"
    echo -e "  ${YELLOW}2)${NC} Restore Backup"
    echo ""
    echo -e "  ${DIM}0) Back  (or press Enter)${NC}"
    echo ""
    read -r -p "Select [0-2]: " bc
    case "$bc" in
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
      *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 8. Stop & Uninstall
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
      rm -f "$LIMITS_DROPIN" "$INSTALL_BIN" "$ALIAS_BIN"
      systemctl daemon-reload
      echo -e "${GREEN}[+] HAProxy and CLI removed.${NC}"
    fi
  fi
}

# ------------------------------------------------------------------------------
# Main Menu Loop
# ------------------------------------------------------------------------------
require_root
while true; do
  clear 2>/dev/null || true
  st_raw="stopped"
  st_badge="${RED}${BOLD}stopped${NC}"
  if systemctl is-active --quiet haproxy 2>/dev/null; then
    st_raw="running"
    st_badge="${GREEN}${BOLD}running${NC}"
  fi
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
  echo -e "  Service: ${st_badge}  ${DIM}│${NC}  Ports: ${WHITE}${pcount}${NC}  ${DIM}│${NC}  TCP: ${bbr_badge}"
  echo ""
  echo -e "  ${YELLOW}1)${NC} Install & Update"
  echo ""
  echo -e "  ${YELLOW}2)${NC} Add Port Forward"
  echo -e "  ${YELLOW}3)${NC} Remove Port Forward"
  echo -e "  ${YELLOW}4)${NC} Live Status & Stats"
  echo ""
  echo -e "  ${YELLOW}5)${NC} Optional Features"
  echo -e "  ${YELLOW}6)${NC} Listeners & Logs"
  echo -e "  ${YELLOW}7)${NC} Backup & Restore"
  echo ""
  echo -e "  ${RED}8)${NC} Stop & Uninstall"
  echo -e "  ${DIM}0) Exit${NC}"
  echo ""
  read -r -p "$(echo -e "${CYAN}Select [0-8]: ${NC}")" choice
  case "$choice" in
    1) install_and_update; pause ;;
    2) add_port_forward; pause ;;
    3) remove_port_forward; pause ;;
    4) show_status; pause ;;
    5) features_menu ;;
    6) view_logs; pause ;;
    7) backup_restore_menu ;;
    8) uninstall_haproxy; pause ;;
    0) exit 0 ;;
    *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
  esac
done
