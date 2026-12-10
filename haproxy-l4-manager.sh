#!/bin/sh
[ -z "${BASH_VERSION:-}" ] && exec bash "$0" "$@"
# ==============================================================================
# haproxy-l4-manager — Interactive HAProxy L4 TCP Forwarder Manager for Linux
# Features: Zero-copy splice-auto, GRE/VXLAN source-IP pinning, failover
#           backends, half-close timeout hardening (client-fin/server-fin),
#           ip_nonlocal_bind boot safety, optional Web Stats UI, BBR sysctl
#           tuning, iptables DNAT conflict detection, PROXY protocol v2 toggle,
#           live admin.sock stats, and atomic config rollbacks.
# ==============================================================================
set -euo pipefail

VERSION="1.0.0"
CFG="/etc/haproxy/haproxy.cfg"
BACKUP_DIR="/etc/haproxy/backups"
SOCK="/run/haproxy/admin.sock"
LIMITS_DROPIN="/etc/systemd/system/haproxy.service.d/limits.conf"
SYSCTL_FILE="/etc/sysctl.d/99-haproxy-l4-manager.conf"
INSTALL_BIN="/usr/local/bin/haproxy-l4-manager"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}[!] Please run as root (sudo bash $0)${NC}"
    exit 1
  fi
}

pause() {
  echo ""
  read -r -p "Press Enter to continue..." _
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
    echo -e "${GREEN}[+] Configuration valid and reloaded (zero downtime).${NC}"
    return 0
  else
    echo -e "${RED}[!] HAProxy config validation failed! Showing error:${NC}"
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

ensure_nonlocal_bind() {
  mkdir -p "$(dirname "$SYSCTL_FILE")"
  if [[ ! -f "$SYSCTL_FILE" ]] || ! grep -q '^net\.ipv4\.ip_nonlocal_bind' "$SYSCTL_FILE" 2>/dev/null; then
    echo "net.ipv4.ip_nonlocal_bind = 1" >> "$SYSCTL_FILE"
  fi
  sysctl -w net.ipv4.ip_nonlocal_bind=1 >/dev/null 2>&1 || true
}

# ------------------------------------------------------------------------------
# 1. Install & Initialize HAProxy
# ------------------------------------------------------------------------------
install_haproxy() {
  echo -e "\n${BOLD}${CYAN}=== Install & Tune HAProxy ===${NC}"
  backup_cfg

  echo -e "${BLUE}[*] Installing haproxy and python3...${NC}"
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq haproxy python3

  echo -e "${BLUE}[*] Raising systemd file descriptor limit (LimitNOFILE=65536)...${NC}"
  mkdir -p "$(dirname "$LIMITS_DROPIN")"
  cat > "$LIMITS_DROPIN" <<'EOF'
[Service]
LimitNOFILE=65536
EOF

  echo -e "${BLUE}[*] Enabling net.ipv4.ip_nonlocal_bind=1 for safe tunnel source-IP binding on boot...${NC}"
  ensure_nonlocal_bind

  local threads
  threads="$(nproc)"
  read -r -p "Max concurrent connections [default: 32768]: " maxconn
  maxconn="${maxconn:-32768}"
  read -r -p "Idle tunnel timeout [default: 1h]: " ttunnel
  ttunnel="${ttunnel:-1h}"
  read -r -p "Half-closed socket timeout (client-fin / server-fin) [default: 30s]: " tfin
  tfin="${tfin:-30s}"

  # Preserve existing managed port blocks and web stats block if upgrading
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

  # Install self as /usr/local/bin/haproxy-l4-manager for easy CLI access
  if [[ -f "$0" && "$(realpath "$0" 2>/dev/null || echo "$0")" != "$INSTALL_BIN" ]]; then
    cp "$0" "$INSTALL_BIN"
    chmod +x "$INSTALL_BIN"
    echo -e "${GREEN}[+] Installed command: you can now run 'haproxy-l4-manager' from anywhere.${NC}"
  fi

  echo -e "${GREEN}[+] HAProxy installed and running (nbthread=${threads}, maxconn=${maxconn}, client-fin/server-fin=${tfin}, splice-auto ON).${NC}"
}

# ------------------------------------------------------------------------------
# 2. Add Port Forward
# ------------------------------------------------------------------------------
check_iptables_dnat() {
  local port="$1"
  local rules
  rules="$(iptables -t nat -S PREROUTING 2>/dev/null | grep -E -- "--dport ${port}\b" || true)"
  if [[ -n "$rules" ]]; then
    echo -e "${YELLOW}[!] WARNING: Found existing iptables PREROUTING DNAT rule(s) on port ${port}:${NC}"
    echo "$rules"
    echo "    If left in place, iptables will intercept traffic before HAProxy sees it."
    read -r -p "Remove TCP DNAT rule(s) on port ${port} automatically? [y/N]: " ans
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

  echo -e "\n${BOLD}${CYAN}=== Add HAProxy TCP Port Forward ===${NC}"

  # Show detected tunnel interfaces (GRE / VXLAN) to make picking local source IP effortless
  echo -e "${BLUE}Detected GRE/VXLAN interfaces on this host:${NC}"
  local tun_list
  tun_list="$( { ip -4 -o addr show type gre 2>/dev/null; ip -4 -o addr show type vxlan 2>/dev/null; } | awk '{print "  - " $2 ": " $4}' || true )"
  if [[ -n "$tun_list" ]]; then
    echo "$tun_list"
  else
    echo "  (none detected)"
  fi
  echo ""

  read -r -p "Local listen port (e.g. 8443): " lport
  if ! [[ "$lport" =~ ^[0-9]+$ ]] || (( lport < 1 || lport > 65535 )); then
    echo -e "${RED}[!] Invalid port.${NC}"; return
  fi

  if grep -q "^# BEGIN PORT ${lport}$" "$CFG"; then
    echo -e "${RED}[!] Port ${lport} is already configured in HAProxy. Delete it first to edit.${NC}"
    return
  fi

  check_iptables_dnat "$lport"

  read -r -p "Backend destination IP (tunnel IP e.g. 10.10.0.1, or public IP): " dip
  [[ -z "$dip" ]] && { echo -e "${RED}[!] Destination IP required.${NC}"; return; }

  read -r -p "Backend destination port [default: ${lport}]: " dport
  dport="${dport:-$lport}"

  read -r -p "Pin local source IP? (e.g. 10.10.0.2, or leave blank for auto-route): " srcip
  local src_opt=""
  [[ -n "$srcip" ]] && src_opt=" source ${srcip}"

  read -r -p "Enable PROXY protocol v2 (Real Client IP)? Only if backend expects it [y/N]: " pproto
  local pp_opt=""
  [[ "${pproto,,}" == "y" ]] && pp_opt=" send-proxy-v2"

  read -r -p "Add a backup/failover backend IP? (leave blank for none): " bip
  local backup_line=""
  if [[ -n "$bip" ]]; then
    read -r -p "Backup backend port [default: ${dport}]: " bport
    bport="${bport:-$dport}"
    backup_line="    server backup_1 ${bip}:${bport}${src_opt}${pp_opt} check inter 5s fall 3 rise 2 backup"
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
    echo "    server primary ${dip}:${dport}${src_opt}${pp_opt} check inter 5s fall 3 rise 2"
    [[ -n "$backup_line" ]] && echo "$backup_line"
    echo "# END PORT ${lport}"
  } >> "$CFG"

  if validate_and_reload "$tmp_bak"; then
    echo -e "${GREEN}[+] Forwarding *:${lport} -> ${dip}:${dport}${src_opt}${pp_opt}${NC}"
    [[ -n "$bip" ]] && echo -e "${GREEN}    Failover backup -> ${bip}:${bport}${NC}"
  fi
  rm -f "$tmp_bak"
}

# ------------------------------------------------------------------------------
# 3. Live Status & Traffic Stats
# ------------------------------------------------------------------------------
show_status() {
  echo -e "\n${BOLD}${CYAN}=== Live HAProxy Status & Stats ===${NC}"
  if ! systemctl is-active --quiet haproxy; then
    echo -e "${RED}[!] haproxy.service is NOT running.${NC}"
    return
  fi

  ps -eo pid,etime,pcpu,pmem,rss,args | awk '/\/usr\/sbin\/haproxy/ && !/awk/ {printf "PID %-7s uptime=%-10s CPU=%-5s RAM=%.1f MiB\n", $1, $2, $3"%", $5/1024}'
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

print(f"{'PORT':<10} {'SERVER':<12} {'STATUS':<7} {'ACTIVE':>7} {'PEAK':>7} {'TOTAL':>9} {'IN(MiB)':>9} {'OUT(MiB)':>9} {'ECON':>6} {'CHECK':<8}")
print("-" * 92)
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
        print(f"{port:<10} {srv:<12} {st:<7} {scur:>7} {smax:>7} {stot:>9} {bin_mb:>9.1f} {bout_mb:>9.1f} {econ:>6} {chk:<8}")
        rows += 1
if rows == 0:
    print("(no port forwards configured yet)")
PY
}

# ------------------------------------------------------------------------------
# 4. Remove Port Forward
# ------------------------------------------------------------------------------
remove_port_forward() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] HAProxy is not initialized.${NC}"; return
  fi
  echo -e "\n${BOLD}${CYAN}=== Remove Port Forward ===${NC}"
  local ports
  ports="$(grep -oE '^# BEGIN PORT [0-9]+' "$CFG" | awk '{print $4}' || true)"
  if [[ -z "$ports" ]]; then
    echo "No managed ports found in ${CFG}."
    return
  fi
  echo "Configured ports:"
  echo "$ports" | sed 's/^/  - /'
  echo ""
  read -r -p "Enter port number to remove: " lport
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
# 5. Optional Features & Tuning Submenu
# ------------------------------------------------------------------------------
toggle_web_stats() {
  if grep -q "^# BEGIN WEBSTATS$" "$CFG"; then
    read -r -p "Web Stats UI is currently ENABLED. Disable it? [y/N]: " ans
    if [[ "${ans,,}" == "y" ]]; then
      local tmp_bak="/tmp/haproxy.cfg.stats.$$"
      cp "$CFG" "$tmp_bak"
      backup_cfg
      sed -i "/^# BEGIN WEBSTATS$/,/^# END WEBSTATS$/d" "$CFG"
      validate_and_reload "$tmp_bak"
      rm -f "$tmp_bak"
    fi
  else
    echo -e "${BLUE}[*] Enabling HAProxy Web Stats Dashboard${NC}"
    read -r -p "Stats port [default: 8404]: " sport
    sport="${sport:-8404}"
    read -r -p "Bind address (127.0.0.1 for SSH-tunnel only, or 0.0.0.0 for public) [default: 127.0.0.1]: " sbind
    sbind="${sbind:-127.0.0.1}"
    read -r -p "Username [default: admin]: " suser
    suser="${suser:-admin}"
    read -r -s -p "Password: " spass
    echo ""
    [[ -z "$spass" ]] && { echo -e "${RED}[!] Password cannot be empty.${NC}"; return; }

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
  local cur_cc cur_q cur_nlb
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  cur_q="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  cur_nlb="$(sysctl -n net.ipv4.ip_nonlocal_bind 2>/dev/null || echo unknown)"
  echo -e "Current TCP congestion control: ${BOLD}${cur_cc}${NC} (qdisc: ${BOLD}${cur_q}${NC}, ip_nonlocal_bind: ${BOLD}${cur_nlb}${NC})"
  read -r -p "Apply BBR + fq + ip_nonlocal_bind + high-concurrency TCP sysctl tuning? [y/N]: " ans
  if [[ "${ans,,}" == "y" ]]; then
    cat > "$SYSCTL_FILE" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 10000 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_nonlocal_bind = 1
EOF
    sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_FILE"
    echo -e "${GREEN}[+] Applied BBR + fq + socket backlog + ip_nonlocal_bind tuning (${SYSCTL_FILE}).${NC}"
  fi
}

toggle_proxy_protocol() {
  local ports
  ports="$(grep -oE '^# BEGIN PORT [0-9]+' "$CFG" | awk '{print $4}' || true)"
  [[ -z "$ports" ]] && { echo "No managed ports configured."; return; }
  echo "Configured ports:"
  echo "$ports" | sed 's/^/  - /'
  read -r -p "Port to toggle send-proxy-v2 on: " lport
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

features_menu() {
  if ! is_installed; then
    echo -e "${YELLOW}[!] Run option 1 (Install & Tune HAProxy) first.${NC}"; return
  fi
  echo -e "\n${BOLD}${CYAN}=== Optional Features & Tuning ===${NC}"
  echo "  1) Enable / Disable Web Stats Dashboard (/stats)"
  echo "  2) Enable BBR + fq + high-concurrency sysctl tuning"
  echo "  3) Toggle PROXY protocol v2 (Real Client IP) on a port"
  echo "  4) Back"
  read -r -p "Select [1-4]: " fc
  case "$fc" in
    1) toggle_web_stats ;;
    2) toggle_bbr ;;
    3) toggle_proxy_protocol ;;
    *) ;;
  esac
}

# ------------------------------------------------------------------------------
# 6. Logs & Diagnostics
# ------------------------------------------------------------------------------
view_logs() {
  echo -e "\n${BOLD}${CYAN}=== Active HAProxy Listeners ===${NC}"
  ss -lntp | grep haproxy || echo "(none)"
  echo -e "\n${BOLD}${CYAN}=== Recent HAProxy Journal Logs ===${NC}"
  journalctl -u haproxy -n 25 --no-pager || true
}

# ------------------------------------------------------------------------------
# 7. Backup & Restore
# ------------------------------------------------------------------------------
backup_restore_menu() {
  mkdir -p "$BACKUP_DIR"
  echo -e "\n${BOLD}${CYAN}=== Config Backups (${BACKUP_DIR}) ===${NC}"
  ls -lt "$BACKUP_DIR" | head -n 12
  echo ""
  echo "  1) Create backup now"
  echo "  2) Restore from a backup file"
  echo "  3) Back"
  read -r -p "Select [1-3]: " bc
  case "$bc" in
    1)
      backup_cfg
      echo -e "${GREEN}[+] Backup saved to ${BACKUP_DIR}.${NC}"
      ;;
    2)
      read -r -p "Enter exact backup filename from above: " bfile
      if [[ -f "${BACKUP_DIR}/${bfile}" ]]; then
        local tmp_bak="/tmp/haproxy.cfg.prerestore.$$"
        cp "$CFG" "$tmp_bak"
        cp "${BACKUP_DIR}/${bfile}" "$CFG"
        validate_and_reload "$tmp_bak"
        rm -f "$tmp_bak"
      else
        echo -e "${RED}[!] File not found.${NC}"
      fi
      ;;
    *) ;;
  esac
}

# ------------------------------------------------------------------------------
# 8. Uninstall / Stop
# ------------------------------------------------------------------------------
uninstall_haproxy() {
  echo -e "\n${RED}${BOLD}=== Stop / Uninstall HAProxy ===${NC}"
  read -r -p "Stop and disable haproxy.service? [y/N]: " ans
  if [[ "${ans,,}" == "y" ]]; then
    systemctl disable --now haproxy || true
    echo -e "${YELLOW}[*] HAProxy stopped and disabled. Config kept at ${CFG}.${NC}"
    read -r -p "Also remove the haproxy apt package? [y/N]: " ans2
    if [[ "${ans2,,}" == "y" ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq haproxy
      rm -f "$LIMITS_DROPIN" "$INSTALL_BIN"
      systemctl daemon-reload
      echo -e "${GREEN}[+] HAProxy package removed.${NC}"
    fi
  fi
}

# ------------------------------------------------------------------------------
# Main Menu Loop
# ------------------------------------------------------------------------------
require_root
while true; do
  clear 2>/dev/null || true
  st="stopped"
  systemctl is-active --quiet haproxy 2>/dev/null && st="running"
  pcount=0
  [[ -f "$CFG" ]] && pcount="$(grep -c '^# BEGIN PORT ' "$CFG" 2>/dev/null || true)"

  echo -e "${BOLD}${BLUE}====================================================${NC}"
  echo -e "${BOLD}  haproxy-l4-manager v${VERSION} · L4 TCP Proxy CLI${NC}"
  echo -e "${BOLD}${BLUE}====================================================${NC}"
  echo -e "  Service: ${BOLD}${st}${NC}   |   Managed Ports: ${BOLD}${pcount}${NC}"
  echo ""
  echo "  1) Install & Tune HAProxy (splice-auto, fin timeouts, FD limits)"
  echo "  2) Add Port Forward (source IP pin / failover / PROXY v2)"
  echo "  3) Live Status & Traffic Stats"
  echo "  4) Remove Port Forward"
  echo "  5) Optional Features (Web Stats UI, BBR tuning, PROXY v2)"
  echo "  6) View Listeners & Logs"
  echo "  7) Backup / Restore Config"
  echo "  8) Stop / Uninstall HAProxy"
  echo "  0) Exit"
  echo ""
  read -r -p "Choose an option [0-8]: " choice
  case "$choice" in
    1) install_haproxy; pause ;;
    2) add_port_forward; pause ;;
    3) show_status; pause ;;
    4) remove_port_forward; pause ;;
    5) features_menu; pause ;;
    6) view_logs; pause ;;
    7) backup_restore_menu; pause ;;
    8) uninstall_haproxy; pause ;;
    0) exit 0 ;;
    *) echo -e "${RED}Invalid choice.${NC}"; sleep 1 ;;
  esac
done
