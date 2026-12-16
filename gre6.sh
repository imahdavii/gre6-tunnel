#!/usr/bin/env bash
# ============================================================
#  GRE6 Tunnel Manager
#  Transport : GRE over IPv4  (both servers only need a public IPv4)
#  Inside    : IPv6 only, addresses derived from the IPv4 (6to4 style)
#                 140.233.177.59 -> 2002:8ce9:b13b::1
#  Iran side : enter the info once, get a HASH CODE
#  Foreign   : paste the hash code, done
# ============================================================
set -u

APP="gre6"
VERSION="2.1.0"
# Raw URL of this script on GitHub (used when started via a link)
SCRIPT_URL="https://raw.githubusercontent.com/imahdavii/gre6-tunnel/main/gre6.sh"
CONF_DIR="${GRE6_CONF_DIR:-/etc/gre6tunnel}"
BIN="/usr/local/bin/gre6"
SYSTEMD_DIR="/etc/systemd/system"

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'
B=$'\e[1m'; D=$'\e[2m'
UI_W=50   # inner width of the menu box
ok()   { echo -e "${G}[+]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[-]${N} $*"; }
info() { echo -e "${C}[*]${N} $*"; }

need_root() { [ "$(id -u)" -eq 0 ] || { err "Run as root."; exit 1; }; }

# ---------------------------------------------------------- deps
install_py() {
  python3 -c 'import colorama, netifaces' 2>/dev/null && return 0
  info "Installing python3, pip, colorama, netifaces..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1
    apt-get install -y python3 python3-pip python3-colorama python3-netifaces >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y python3 python3-pip python3-colorama python3-netifaces >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y python3 python3-pip >/dev/null 2>&1
  elif command -v apk >/dev/null 2>&1; then
    apk add python3 py3-pip py3-colorama >/dev/null 2>&1
  fi
  python3 -c 'import colorama, netifaces' 2>/dev/null && return 0
  python3 -m pip install colorama netifaces >/dev/null 2>&1 \
    || python3 -m pip install --break-system-packages colorama netifaces >/dev/null 2>&1 \
    || warn "colorama/netifaces could not be installed (this script itself does not need them)."
  return 0
}

install_deps() {
  local missing=0 c
  for c in ip iptables ip6tables curl openssl sha256sum base64 ping systemctl; do
    command -v "$c" >/dev/null 2>&1 || missing=1
  done
  if [ "$missing" -eq 1 ] || [ "${1:-}" = "force" ]; then
    info "Installing prerequisites..."
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y >/dev/null 2>&1
      apt-get install -y iproute2 iptables curl openssl coreutils iputils-ping
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y iproute iptables curl openssl coreutils iputils
    elif command -v yum >/dev/null 2>&1; then
      yum install -y iproute iptables curl openssl coreutils iputils
    elif command -v apk >/dev/null 2>&1; then
      apk add iproute2 iptables ip6tables curl openssl coreutils iputils
    else
      warn "Unknown package manager. Install manually: iproute2 iptables curl openssl"
    fi
  fi
  install_py
  modprobe ip_gre 2>/dev/null || true
  ok "Prerequisites checked."
}

self_install() {
  # copy this script to /usr/local/bin/gre6 so the menu is always available as: gre6
  local me
  me="$(readlink -f "$0" 2>/dev/null || echo "$0")"
  if [ "$me" != "$BIN" ]; then
    if [ -f "$0" ] && [ -r "$0" ]; then
      cat "$0" > "$BIN" && chmod +x "$BIN"
    elif [[ "$SCRIPT_URL" == https://* && "$SCRIPT_URL" != *YOUR_USER* ]]; then
      # started from a link (bash <(curl ...)): download a clean copy
      if curl -fsSL "$SCRIPT_URL" -o "$BIN.tmp" && bash -n "$BIN.tmp" 2>/dev/null; then
        mv "$BIN.tmp" "$BIN"; chmod +x "$BIN"
      else
        rm -f "$BIN.tmp"; warn "Could not download $SCRIPT_URL"
      fi
    else
      warn "Set SCRIPT_URL at the top of the script, or run it from a saved file."
    fi
  fi
  [ -x "$BIN" ] || { err "$BIN is missing; the tunnel service needs it."; return 1; }
  write_units
}

write_units() {
  cat > "$SYSTEMD_DIR/gre6@.service" <<EOF
[Unit]
Description=GRE6 tunnel %i
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN up %i
ExecStop=$BIN down %i

[Install]
WantedBy=multi-user.target
EOF
  cat > "$SYSTEMD_DIR/gre6-watch@.service" <<EOF
[Unit]
Description=GRE6 ping watchdog %i

[Service]
Type=oneshot
ExecStart=$BIN watch %i
EOF
  cat > "$SYSTEMD_DIR/gre6-watch@.timer" <<EOF
[Unit]
Description=GRE6 ping watchdog timer %i

[Timer]
OnBootSec=90
OnUnitActiveSec=60

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

# ---------------------------------------------------------- helpers
valid_v4() {
  local ip=$1 o
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra oct <<< "$ip"
  for o in "${oct[@]}"; do [ "$((10#$o))" -le 255 ] || return 1; done
  return 0
}
valid_name()  { [[ "$1" =~ ^[a-zA-Z][a-zA-Z0-9_-]{0,14}$ ]]; }
valid_extra() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -le 50 ]; }
MTU_MIN=1280   # IPv6 minimum link MTU
MTU_MAX=1476   # 1500 - 24 bytes (20 outer IPv4 + 4 GRE)
MTU_DEFAULT=1462
valid_mtu()   { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge "$MTU_MIN" ] && [ "$1" -le "$MTU_MAX" ]; }

valid_sla()   { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# 140.233.177.59 -> 2002:8ce9:b13b   (prefix; "::N" is appended by the caller)
hex6() {
  local a b c d
  IFS=. read -r a b c d <<< "$1"
  printf '2002:%02x%02x:%02x%02x' "$((10#$a))" "$((10#$b))" "$((10#$c))" "$((10#$d))"
}

detect_v4() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
}

list_tunnels() {
  local f
  for f in "$CONF_DIR"/*.conf; do
    [ -e "$f" ] && basename "$f" .conf
  done
}

SEL=""
pick_tunnel() {
  local t=() x n i=1
  while IFS= read -r x; do t+=("$x"); done < <(list_tunnels)
  if [ ${#t[@]} -eq 0 ]; then warn "No tunnel configured yet."; return 1; fi
  if [ ${#t[@]} -eq 1 ]; then SEL="${t[0]}"; return 0; fi
  for x in "${t[@]}"; do echo "  $i) $x"; i=$((i+1)); done
  read -rp "Select tunnel number: " n
  if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#t[@]} ]; then
    SEL="${t[$((n-1))]}"; return 0
  fi
  err "Invalid choice."; return 1
}

load_conf() {
  local f="$CONF_DIR/$1.conf"
  [ -f "$f" ] || { err "Config $1 not found."; return 1; }
  KEY=""; SLA=0      # defaults for configs written by older versions
  # shellcheck disable=SC1090
  . "$f"
}

# ---- several tunnels between the same two servers ------------------------
# The kernel refuses two GRE tunnels with the same local/remote/key, and the
# inner IPv6 prefix is derived from the IPv4s. So every extra tunnel between
# the same pair gets its own SLA id (the 6to4 "subnet" field:
# 2002:AABB:CCDD:<SLA>::/64) and the same number as GRE key. The first tunnel
# keeps SLA 0 / no key, so it stays compatible with older versions.
sla_in_use() { # iran4 foreign4 sla
  local t
  for t in $(list_tunnels); do
    ( load_conf "$t" >/dev/null 2>&1 \
      && [ "$IRAN4" = "$1" ] && [ "$FOREIGN4" = "$2" ] && [ "$SLA" = "$3" ] ) && return 0
  done
  return 1
}
next_sla() { local n=0; while sla_in_use "$1" "$2" "$n"; do n=$((n+1)); done; echo "$n"; }

# does another tunnel (not $1) also use this GRE remote? (shared firewall rule)
remote_used_by_other() { # name remote4
  local t
  for t in $(list_tunnels); do
    [ "$t" = "$1" ] && continue
    ( load_conf "$t" >/dev/null 2>&1 && [ "$REMOTE4" = "$2" ] ) && return 0
  done
  return 1
}

make_conf() { # role name iran4 foreign4 extra mtu [sla]
  local role=$1 name=$2 ir4=$3 kh4=$4 extra=$5 mtu=$6 sla=${7:-0}
  local l4 r4 lp rp key=""
  if [ "$role" = "iran" ]; then l4=$ir4; r4=$kh4; else l4=$kh4; r4=$ir4; fi
  lp="$(hex6 "$l4")"; rp="$(hex6 "$r4")"
  if [ "$sla" -gt 0 ]; then
    lp="$lp:$(printf '%x' "$sla")"; rp="$rp:$(printf '%x' "$sla")"; key=$sla
  fi
  mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
  cat > "$CONF_DIR/$name.conf" <<EOF
NAME="$name"
ROLE="$role"
IRAN4="$ir4"
FOREIGN4="$kh4"
EXTRA="$extra"
MTU="$mtu"
SLA="$sla"
KEY="$key"
LOCAL4="$l4"
REMOTE4="$r4"
LPFX="$lp"
RPFX="$rp"
LIP6="$lp::1"
RIP6="$rp::1"
EOF
  chmod 600 "$CONF_DIR/$name.conf"
}

# ---------------------------------------------------------- hash code
# payload:  v2;name;iran4;foreign4;extra;mtu          (first tunnel of a server pair)
#           v3;name;iran4;foreign4;extra;mtu;sla      (extra tunnels, sla >= 1)
#           + ";" + first 8 hex of sha256
encode_code() { # name iran4 foreign4 extra mtu [sla]
  local sla=${6:-0} p sum
  if [ "$sla" -gt 0 ]; then p="v3;$1;$2;$3;$4;$5;$sla"; else p="v2;$1;$2;$3;$4;$5"; fi
  sum=$(printf '%s' "$p" | sha256sum | cut -c1-8)
  printf '%s;%s' "$p" "$sum" | base64 -w0 | tr '+/' '-_' | tr -d '=' | sed 's/^/GRE6-/'
}

DEC_NAME=""; DEC_IR4=""; DEC_KH4=""; DEC_EXTRA=""; DEC_MTU=""; DEC_SLA=0
decode_code() {
  local c="${1#GRE6-}" raw p sum ver
  c=$(printf '%s' "$c" | tr -d ' \r\n' | tr '_-' '/+')
  while [ $(( ${#c} % 4 )) -ne 0 ]; do c="${c}="; done
  raw=$(printf '%s' "$c" | base64 -d 2>/dev/null) || return 1
  sum="${raw##*;}"; p="${raw%;*}"
  [ "$(printf '%s' "$p" | sha256sum | cut -c1-8)" = "$sum" ] || return 1
  DEC_SLA=0
  IFS=';' read -r ver DEC_NAME DEC_IR4 DEC_KH4 DEC_EXTRA DEC_MTU DEC_SLA <<< "$p"
  case "$ver" in
    v2) DEC_SLA=0 ;;
    v3) valid_sla "$DEC_SLA" || return 1 ;;
    *)  return 1 ;;
  esac
  valid_name "$DEC_NAME" && valid_v4 "$DEC_IR4" && valid_v4 "$DEC_KH4" \
    && valid_extra "$DEC_EXTRA" && valid_mtu "$DEC_MTU"
}

# ---------------------------------------------------------- tunnel up/down
tunnel_down() {
  load_conf "$1" || return 1
  ip link set "$NAME" down 2>/dev/null
  ip tunnel del "$NAME" 2>/dev/null
  remote_used_by_other "$NAME" "$REMOTE4" \
    || iptables -D INPUT -p gre -s "$REMOTE4" -j ACCEPT 2>/dev/null
  ip6tables -D INPUT -i "$NAME" -j ACCEPT 2>/dev/null
  local d
  for d in -o -i; do
    ip6tables -t mangle -D FORWARD "$d" "$NAME" -p tcp --tcp-flags SYN,RST SYN \
      -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
  done
  return 0
}

tunnel_up() {
  load_conf "$1" || return 1
  local i d keyopt=()
  [ -n "${KEY:-}" ] && keyopt=(key "$KEY")
  modprobe ip_gre 2>/dev/null || true
  if ip link show "$NAME" >/dev/null 2>&1; then
    ip link set "$NAME" down 2>/dev/null; ip tunnel del "$NAME" 2>/dev/null
  fi
  if ! ip tunnel add "$NAME" mode gre local "$LOCAL4" remote "$REMOTE4" ttl 255 ${keyopt[@]+"${keyopt[@]}"}; then
    err "Failed to create the GRE tunnel."
    err "Check: is $LOCAL4 an address of this server? is ip_gre available? is another tunnel already using the same two IPs without a key?"
    return 1
  fi
  ip link set "$NAME" mtu "$MTU" || warn "Could not set MTU $MTU on $NAME."
  # IPv6 must not be disabled on this host
  if [ "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)" = "1" ]; then
    warn "IPv6 was disabled on this server; enabling it."
    sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0
  fi
  sysctl -qw "net.ipv6.conf.$NAME.disable_ipv6=0" 2>/dev/null
  ip link set "$NAME" up
  ip -6 addr add "$LIP6/64" dev "$NAME" nodad
  for ((i=2; i<=EXTRA+1; i++)); do
    ip -6 addr add "$LPFX::$i/64" dev "$NAME" nodad
  done
  ip -6 route replace "$RPFX::/64" dev "$NAME"
  # let GRE (protocol 47) and tunnel traffic through the local firewall
  iptables -C INPUT -p gre -s "$REMOTE4" -j ACCEPT 2>/dev/null \
    || iptables -I INPUT -p gre -s "$REMOTE4" -j ACCEPT 2>/dev/null
  ip6tables -C INPUT -i "$NAME" -j ACCEPT 2>/dev/null \
    || ip6tables -I INPUT -i "$NAME" -j ACCEPT 2>/dev/null
  # clamp TCP MSS of forwarded traffic to the tunnel MTU (avoids stalls on big downloads)
  for d in -o -i; do
    ip6tables -t mangle -C FORWARD "$d" "$NAME" -p tcp --tcp-flags SYN,RST SYN \
      -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
      || ip6tables -t mangle -A FORWARD "$d" "$NAME" -p tcp --tcp-flags SYN,RST SYN \
        -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
  done
  return 0
}

tunnel_watch() {
  load_conf "$1" || return 1
  if ! ping -6 -c3 -W2 "$RIP6" >/dev/null 2>&1; then
    logger -t gre6 "tunnel $NAME: no reply from $RIP6, restarting"
    systemctl restart "gre6@$NAME.service"
  fi
}

enable_service() { systemctl enable --now "gre6@$1.service" >/dev/null 2>&1; }
enable_watch()   { systemctl enable --now "gre6-watch@$1.timer" >/dev/null 2>&1; }

# ---------------------------------------------------------- MTU test
# Finds the largest MTU that passes the path WITHOUT fragmentation / black-holing.
#  Method 1 (preferred, works before the tunnel exists): ping the other server's
#           public IPv4 with the DF bit set. tunnel MTU = path MTU - 24 (GRE overhead)
#           => tunnel MTU = ICMP payload + 28 - 24 = payload + 4
#  Method 2 (fallback when ICMP to the public IP is blocked): ping the peer's IPv6
#           through the tunnel itself. tunnel MTU = payload + 8 (ICMPv6) + 40 (IPv6)
#           = payload + 48. Limited by the MTU currently set on the other side.
PROBE_MTU=""; PROBE_METHOD=""; BS_RESULT=""

ping_rcv() { # family target size count interval [src] -> prints number of replies
  local a=("-$1" -M do -s "$3" -c "$4" -i "$5" -W 1 -q)
  [ -n "${6:-}" ] && a+=(-I "$6")
  ping "${a[@]}" "$2" 2>/dev/null | awk '/packets transmitted/ {print $4+0}'
}

# largest ICMP payload in [lo,hi] that gets replies with DF set -> BS_RESULT ("" if even lo fails)
bsearch_payload() { # family target lo hi src offset
  local fam=$1 dst=$2 lo=$3 hi=$4 src=$5 off=$6 mid n best=""
  BS_RESULT=""
  probe_step() { # payload -> 0 if >=2 of 3 replies
    local r; printf '    MTU %-5s ... ' "$(( $1 + off ))"
    r=$(ping_rcv "$fam" "$dst" "$1" 3 0.3 "$src")
    if [ "${r:-0}" -ge 2 ]; then echo -e "${G}ok${N}"; return 0; fi
    echo -e "${R}fail${N}"; return 1
  }
  probe_step "$lo" || return 1
  best=$lo
  if probe_step "$hi"; then BS_RESULT=$hi; return 0; fi
  lo=$((lo+1)); hi=$((hi-1))
  while [ "$lo" -le "$hi" ]; do
    mid=$(( (lo+hi)/2 ))
    if probe_step "$mid"; then best=$mid; lo=$((mid+1)); else hi=$((mid-1)); fi
  done
  BS_RESULT=$best
}

probe_mtu() { # local4 remote4 [tunnel-name; load_conf must have been called for it]
  local l4=$1 r4=$2 name=${3:-} fam dst src off restore="" mtu pay n
  PROBE_MTU=""; PROBE_METHOD=""
  if ping -4 -c3 -W2 -I "$l4" "$r4" >/dev/null 2>&1; then
    PROBE_METHOD="underlay"; fam=4; dst=$r4; src=$l4; off=4
    info "MTU test: DF-bit ping to $r4 (tunnel MTU = path MTU - 24 for GRE)"
  elif [ -n "$name" ] && ip link show "$name" >/dev/null 2>&1 \
       && ping -6 -c3 -W2 "$RIP6" >/dev/null 2>&1; then
    PROBE_METHOD="tunnel"; fam=6; dst=$RIP6; src=""; off=48
    warn "$r4 does not answer ping; testing through the tunnel instead."
    warn "The result is limited by the MTU currently set on the other server."
    restore=$(cat "/sys/class/net/$name/mtu" 2>/dev/null)
    ip link set "$name" mtu "$MTU_MAX"
  else
    err "No way to test: $r4 does not answer ping and the tunnel is not working yet."
    return 1
  fi

  bsearch_payload "$fam" "$dst" "$((MTU_MIN-off))" "$((MTU_MAX-off))" "$src" "$off"
  if [ -z "$BS_RESULT" ]; then
    [ -n "$restore" ] && ip link set "$name" mtu "$restore"
    PROBE_MTU=$MTU_MIN
    warn "Even MTU $MTU_MIN does not pass; using the minimum. The path may need fragmentation."
    return 0
  fi

  # final check: 20 packets at the chosen size; step down by 8 until it is clean
  mtu=$((BS_RESULT+off))
  info "Verifying MTU $mtu with 20 packets..."
  while [ "$mtu" -ge "$MTU_MIN" ]; do
    pay=$((mtu-off))
    n=$(ping_rcv "$fam" "$dst" "$pay" 20 0.2 "$src")
    [ "${n:-0}" -ge 19 ] && break
    warn "MTU $mtu got ${n:-0}/20 replies, trying $((mtu-8))"
    mtu=$((mtu-8))
  done
  [ "$mtu" -lt "$MTU_MIN" ] && mtu=$MTU_MIN
  [ -n "$restore" ] && ip link set "$name" mtu "$restore"
  PROBE_MTU=$mtu
  return 0
}

set_conf_mtu() { sed -i "s/^MTU=.*/MTU=\"$2\"/" "$CONF_DIR/$1.conf"; }

apply_mtu() { # name mtu
  valid_mtu "$2" || { err "Bad MTU: $2"; return 1; }
  set_conf_mtu "$1" "$2"
  ip link set "$1" mtu "$2" 2>/dev/null
  ok "MTU of $1 is now $2 (saved, survives reboot)."
  warn "Run the MTU test (option 9) on the other server too, so both sides match."
}

# second opinion through the live tunnel itself (needs both sides up)
verify_live() { # after load_conf and probe_mtu
  [ "$PROBE_METHOD" = "underlay" ] || return 0
  [ "$(tunnel_state "$NAME")" = up ] || return 0
  ping -6 -c2 -W2 "$RIP6" >/dev/null 2>&1 || { warn "Peer not reachable through the tunnel yet; skipping live check."; return 0; }
  local cur n
  cur=$(cat "/sys/class/net/$NAME/mtu" 2>/dev/null)
  info "Live check through the tunnel at MTU $PROBE_MTU..."
  ip link set "$NAME" mtu "$PROBE_MTU"
  n=$(ping_rcv 6 "$RIP6" "$((PROBE_MTU-48))" 10 0.2)
  [ -n "$cur" ] && ip link set "$NAME" mtu "$cur"
  if [ "${n:-0}" -ge 9 ]; then
    ok "Confirmed through the tunnel: ${n}/10 replies."
  else
    warn "Only ${n:-0}/10 replies through the tunnel at MTU $PROBE_MTU."
    warn "The other server may have a lower MTU (apply it there too and test again), or GRE is treated differently from ping on this path."
  fi
}

mtu_run() { # name  (test, live-check, offer to apply)
  load_conf "$1" || return 1
  echo; info "Tunnel $NAME | current MTU: $MTU"
  probe_mtu "$LOCAL4" "$REMOTE4" "$NAME" || return 1
  echo; ok "Best MTU: ${G}$PROBE_MTU${N}  (method: $PROBE_METHOD)"
  verify_live
  if [ "$PROBE_MTU" = "$MTU" ]; then ok "Already using the best MTU."; return 0; fi
  local y
  read -rp "Apply MTU $PROBE_MTU to tunnel $NAME now? [Y/n]: " y
  [[ "$y" =~ ^[Nn]$ ]] || apply_mtu "$NAME" "$PROBE_MTU"
}

mtu_test() {
  pick_tunnel || return
  mtu_run "$SEL"
}

mtu_cli() { # gre6 mtu NAME [apply]   (non-interactive, e.g. for cron)
  load_conf "$1" || return 1
  probe_mtu "$LOCAL4" "$REMOTE4" "$NAME" || return 1
  ok "Best MTU for $NAME: $PROBE_MTU (current: $MTU, method: $PROBE_METHOD)"
  [ "${2:-}" = "apply" ] && [ "$PROBE_MTU" != "$MTU" ] && apply_mtu "$NAME" "$PROBE_MTU"
  return 0
}

# ---------------------------------------------------------- menu actions
rand_name() { # a fresh, unused tunnel name like gre6k3x9
  local n
  while :; do
    n="gre6$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c4)"
    [ ${#n} -eq 8 ] && [ ! -f "$CONF_DIR/$n.conf" ] && { printf '%s' "$n"; return; }
  done
}

ask() { # prompt default -> REPLY
  local d="${2:-}" a
  if [ -n "$d" ]; then read -rp "$1 [$d]: " a; REPLY="${a:-$d}"; else read -rp "$1: " a; REPLY="$a"; fi
}

show_addrs() { # after load_conf
  info "Your IPv6   : ${G}$LIP6${N}$( [ "$EXTRA" -gt 0 ] && echo "  (+$EXTRA extra: $LPFX::2 ...)" )"
  info "Peer IPv6   : ${G}$RIP6${N}"
}

setup_iran() {
  echo; info "=== IRAN server setup ==="
  local name ir4 kh4 extra mtu w sla
  ask "Tunnel name (letters/digits, max 15)" "$(rand_name)"; name="$REPLY"
  valid_name "$name" || { err "Bad name."; return; }
  [ -f "$CONF_DIR/$name.conf" ] && { err "Tunnel $name already exists. Remove it first."; return; }
  ask "IRAN IPv4 address (this server)" "$(detect_v4)"; ir4="$REPLY"
  valid_v4 "$ir4" || { err "Invalid IPv4."; return; }
  ask "KHAREJ IPv4 address" ""; kh4="$REPLY"
  valid_v4 "$kh4" || { err "Invalid IPv4."; return; }
  [ "$ir4" != "$kh4" ] || { err "The two IPv4 addresses must differ."; return; }
  sla="$(next_sla "$ir4" "$kh4")"
  if [ "$sla" -gt 0 ]; then
    info "A tunnel between these two servers already exists: this one gets its own"
    info "GRE key and IPv6 subnet (id $sla), so both can run side by side."
  fi
  ask "Number of additional IPv6 addresses" "1"; extra="$REPLY"
  valid_extra "$extra" || { err "Enter a number from 0 to 50."; return; }
  info "The Kharej side is not configured yet, so 'auto' only ESTIMATES the MTU"
  info "from a DF ping to its public IP. Run the real test (option 9) once both sides are up."
  ask "MTU (${MTU_MIN}-${MTU_MAX}, or 'auto' for a quick estimate)" "$MTU_DEFAULT"; mtu="$REPLY"
  if [ "$mtu" = "auto" ]; then
    if probe_mtu "$ir4" "$kh4"; then
      mtu="$PROBE_MTU"; ok "Estimated MTU: $mtu"
    else
      mtu=$MTU_DEFAULT; warn "Estimate not possible, using the default MTU $mtu (run option 9 later)."
    fi
  fi
  valid_mtu "$mtu" || { err "Bad MTU."; return; }

  make_conf iran "$name" "$ir4" "$kh4" "$extra" "$mtu" "$sla"
  self_install || { rm -f "$CONF_DIR/$name.conf"; return; }
  tunnel_up "$name" || { rm -f "$CONF_DIR/$name.conf"; return; }
  enable_service "$name"
  read -rp "Enable ping keepalive / auto-restart (recommended)? [Y/n]: " w
  [[ "$w" =~ ^[Nn]$ ]] || { enable_watch "$name"; ok "Keepalive enabled."; }
  load_conf "$name"
  ok "Iran side is up."
  show_addrs
  echo
  echo -e "${Y}Copy this HASH CODE and use option 2 on the KHAREJ server:${N}"
  echo
  encode_code "$name" "$ir4" "$kh4" "$extra" "$mtu" "$sla"; echo; echo
  [ "$sla" -gt 0 ] && warn "This code needs the new gre6 version (v$VERSION or later) on the Kharej server too."
}

setup_foreign() {
  echo; info "=== KHAREJ (foreign) server setup ==="
  read -rp "Paste hash code: " code
  if ! decode_code "$code"; then err "Invalid or corrupted hash code."; return; fi
  [ -f "$CONF_DIR/$DEC_NAME.conf" ] && { err "Tunnel $DEC_NAME already exists here. Remove it first."; return; }
  if sla_in_use "$DEC_IR4" "$DEC_KH4" "$DEC_SLA"; then
    err "A tunnel for this server pair with the same subnet id already exists here. Remove it first."; return
  fi
  info "Tunnel: $DEC_NAME | Iran: $DEC_IR4 | Kharej: $DEC_KH4 | extra IPv6: $DEC_EXTRA | MTU: $DEC_MTU$([ "$DEC_SLA" -gt 0 ] && echo " | subnet/key: $DEC_SLA")"
  local mine w y; mine="$(detect_v4)"
  if [ -n "$mine" ] && [ "$mine" != "$DEC_KH4" ]; then
    warn "This server's IPv4 ($mine) differs from the Kharej IPv4 in the code ($DEC_KH4)."
    read -rp "Continue anyway? [y/N]: " y; [[ "$y" =~ ^[Yy]$ ]] || return
  fi
  make_conf foreign "$DEC_NAME" "$DEC_IR4" "$DEC_KH4" "$DEC_EXTRA" "$DEC_MTU" "$DEC_SLA"
  self_install || { rm -f "$CONF_DIR/$DEC_NAME.conf"; return; }
  tunnel_up "$DEC_NAME" || { rm -f "$CONF_DIR/$DEC_NAME.conf"; return; }
  enable_service "$DEC_NAME"
  read -rp "Enable ping keepalive / auto-restart (recommended)? [Y/n]: " w
  [[ "$w" =~ ^[Nn]$ ]] || { enable_watch "$DEC_NAME"; ok "Keepalive enabled."; }
  load_conf "$DEC_NAME"
  ok "Kharej side is up."
  show_addrs
  echo; info "Ping $RIP6 ..."
  if ping -6 -c3 -W2 "$RIP6"; then ok "Tunnel is working."
  else warn "No reply yet. Make sure the Iran side is up and GRE (protocol 47) is allowed by both firewalls."; fi
  echo
  info "Both sides exist now, so the MTU can be tested for real."
  read -rp "Run the MTU test on the live tunnel now? [Y/n]: " w
  [[ "$w" =~ ^[Nn]$ ]] || mtu_run "$DEC_NAME"
}

show_code() {
  pick_tunnel || return
  load_conf "$SEL" || return
  echo; echo -e "${Y}Hash code for $SEL:${N}"
  encode_code "$NAME" "$IRAN4" "$FOREIGN4" "$EXTRA" "$MTU" "$SLA"; echo; echo
}

show_status() {
  pick_tunnel || return
  load_conf "$SEL" || return
  echo
  ip -d addr show "$NAME" 2>/dev/null || warn "Interface $NAME not present."
  echo
  info "Role: $ROLE | local IPv4: $LOCAL4 | remote IPv4: $REMOTE4 | MTU: $MTU$([ "${SLA:-0}" -gt 0 ] && echo " | subnet/key: $SLA")"
  show_addrs
  echo; info "Ping $RIP6 ..."
  ping -6 -c4 -W2 "$RIP6" && ok "Tunnel is working." || err "No reply from the other side."
}

watchdog() {
  pick_tunnel || return
  echo "  1) Enable ping keepalive / auto-restart"
  echo "  2) Disable"
  read -rp "Choice: " c
  write_units
  case "$c" in
    1) enable_watch "$SEL" && ok "Enabled." ;;
    2) systemctl disable --now "gre6-watch@$SEL.timer" >/dev/null 2>&1 && ok "Disabled." ;;
    *) err "Invalid." ;;
  esac
}

restart_tunnel() {
  pick_tunnel || return
  tunnel_up "$SEL" && ok "Tunnel $SEL restarted."
}

remove_tunnel() {
  pick_tunnel || return
  read -rp "Remove tunnel $SEL? [y/N]: " y; [[ "$y" =~ ^[Yy]$ ]] || return
  systemctl disable --now "gre6-watch@$SEL.timer" >/dev/null 2>&1
  systemctl disable --now "gre6@$SEL.service" >/dev/null 2>&1
  tunnel_down "$SEL"
  rm -f "$CONF_DIR/$SEL.conf"
  ok "Tunnel $SEL removed."
}

# ---------------------------------------------------------- tunnel management
tunnel_state() { # name -> up|down
  if ip link show "$1" 2>/dev/null | grep -q '[<,]UP[,>]'; then echo up; else echo down; fi
}

ensure_units() { [ -f "$SYSTEMD_DIR/gre6@.service" ] || write_units; }

list_tunnels_status() {
  local t found=0
  echo
  printf '  %-12s %-8s %-6s %-6s %-9s %-7s %s\n' NAME ROLE STATE MTU BOOT WATCH PEER
  for t in $(list_tunnels); do
    found=1
    (
      load_conf "$t" >/dev/null 2>&1 || exit 0
      st=$(tunnel_state "$NAME")
      mtu=$(cat "/sys/class/net/$NAME/mtu" 2>/dev/null || echo "-")
      boot=$(systemctl is-enabled "gre6@$NAME.service" 2>/dev/null); boot=${boot%%$'\n'*}
      wd=$(systemctl is-active "gre6-watch@$NAME.timer" 2>/dev/null); wd=${wd%%$'\n'*}
      [ -n "$boot" ] || boot="no"; [ -n "$wd" ] || wd="no"
      if [ "$st" = "up" ] && ping -6 -c1 -W1 "$RIP6" >/dev/null 2>&1; then peer="${G}reply${N}"; else peer="${R}no reply${N}"; fi
      printf '  %-12s %-8s %-6s %-6s %-9s %-7s %b\n' "$NAME" "$ROLE" "$st" "$mtu" "$boot" "$wd" "$peer"
    )
  done
  [ "$found" -eq 1 ] || warn "No tunnel configured yet."
}

start_tunnel() {
  pick_tunnel || return
  ensure_units
  systemctl start "gre6@$SEL.service" && ok "Tunnel $SEL started."
  systemctl is-enabled "gre6-watch@$SEL.timer" >/dev/null 2>&1 && systemctl start "gre6-watch@$SEL.timer"
}

stop_tunnel() {
  pick_tunnel || return
  ensure_units
  # stop the watchdog first, otherwise it would bring the tunnel back within a minute
  systemctl stop "gre6-watch@$SEL.timer" >/dev/null 2>&1
  systemctl stop "gre6@$SEL.service" && ok "Tunnel $SEL stopped (config kept; use Start to bring it back)."
}

toggle_boot() {
  pick_tunnel || return
  ensure_units
  if systemctl is-enabled "gre6@$SEL.service" >/dev/null 2>&1; then
    systemctl disable "gre6@$SEL.service" >/dev/null 2>&1 && ok "$SEL will NOT start on boot."
  else
    systemctl enable "gre6@$SEL.service" >/dev/null 2>&1 && ok "$SEL will start on boot."
  fi
}

set_mtu_manual() {
  pick_tunnel || return
  load_conf "$SEL" || return
  ask "New MTU (${MTU_MIN}-${MTU_MAX})" "$MTU"
  valid_mtu "$REPLY" || { err "Bad MTU."; return; }
  apply_mtu "$SEL" "$REPLY"
}

set_extra() {
  pick_tunnel || return
  load_conf "$SEL" || return
  local old=$EXTRA
  ask "Number of additional IPv6 addresses (0-50)" "$old"
  valid_extra "$REPLY" || { err "Enter a number from 0 to 50."; return; }
  [ "$REPLY" = "$old" ] && { info "No change."; return; }
  sed -i "s/^EXTRA=.*/EXTRA=\"$REPLY\"/" "$CONF_DIR/$SEL.conf"
  info "Re-creating the tunnel (a short interruption)..."
  tunnel_up "$SEL" || return
  load_conf "$SEL"; ok "Extra IPv6 addresses: $EXTRA"; show_addrs
}

show_logs() {
  pick_tunnel || return
  echo; journalctl -u "gre6@$SEL.service" -u "gre6-watch@$SEL.service" -n 40 --no-pager 2>/dev/null \
    || warn "journalctl is not available."
}

uninstall_all() {
  local t y
  warn "This removes ALL tunnels, their services, configs and the gre6 command."
  read -rp "Type 'yes' to continue: " y
  [ "$y" = "yes" ] || { info "Cancelled."; return; }
  for t in $(list_tunnels); do
    systemctl disable --now "gre6-watch@$t.timer" >/dev/null 2>&1
    systemctl disable --now "gre6@$t.service" >/dev/null 2>&1
    tunnel_down "$t"
    rm -f "$CONF_DIR/$t.conf"
  done
  rm -f "$SYSTEMD_DIR/gre6@.service" "$SYSTEMD_DIR/gre6-watch@.service" "$SYSTEMD_DIR/gre6-watch@.timer"
  systemctl daemon-reload
  rmdir "$CONF_DIR" 2>/dev/null
  rm -f "$BIN"
  ok "Everything removed."
  exit 0
}

# ---------------------------------------------------------- menu look & feel
ui_rep() { local i o=""; for ((i=0; i<$2; i++)); do o+="$1"; done; printf '%s' "$o"; }

ui_banner() { # title subtitle
  local t=$1 s=${2:-} l r
  printf '%s╔%s╗%s\n' "$C" "$(ui_rep '═' "$UI_W")" "$N"
  l=$(( (UI_W-${#t})/2 )); r=$(( UI_W-${#t}-l ))
  printf '%s║%s%s%s%s%s%s║%s\n' "$C" "$B" "$(ui_rep ' ' "$l")" "$t" "$(ui_rep ' ' "$r")" "$N" "$C" "$N"
  if [ -n "$s" ]; then
    l=$(( (UI_W-${#s})/2 )); r=$(( UI_W-${#s}-l ))
    printf '%s║%s%s%s%s%s║%s\n' "$C" "$D" "$(ui_rep ' ' "$l")" "$s" "$(ui_rep ' ' "$r")$N$C" "$N"
  fi
  printf '%s╚%s╝%s\n' "$C" "$(ui_rep '═' "$UI_W")" "$N"
}

ui_section() { printf '\n  %s── %s %s%s\n' "$Y" "$1" "$(ui_rep '─' $((UI_W-5-${#1})))" "$N"; }

ui_item() { # key text [hint]
  if [ -n "${3:-}" ]; then
    printf '   %s%3s%s  %-25s %s%s%s\n' "$G" "$1" "$N" "$2" "$D" "$3" "$N"
  else
    printf '   %s%3s%s  %s\n' "$G" "$1" "$N" "$2"
  fi
}

ui_summary() {
  local t n=0 up=0
  for t in $(list_tunnels); do
    n=$((n+1)); [ "$(tunnel_state "$t")" = up ] && up=$((up+1))
  done
  if [ "$n" -eq 0 ]; then
    printf '  %sTunnels:%s none configured yet\n' "$B" "$N"
  else
    printf '  %sTunnels:%s %s configured, %s%s up%s' "$B" "$N" "$n" "$G" "$up" "$N"
    [ "$up" -lt "$n" ] && printf ', %s%s down%s' "$R" "$((n-up))" "$N"
    printf '\n'
  fi
}

ui_kv() { printf '  %s%-9s%s %s\n' "$B" "$1" "$N" "$2"; }

ui_server_info() {
  local os cpu cores mem up ip gre
  os=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-$(uname -s)}")
  cpu=$(awk -F: '/model name/ {gsub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)
  cores=$(nproc 2>/dev/null || echo "?")
  mem=$(awk '/MemTotal/ {t=$2} /MemAvailable/ {a=$2} END {if (t) printf "%d / %d MB used", (t-a)/1024, t/1024}' /proc/meminfo 2>/dev/null)
  up=$(uptime -p 2>/dev/null | sed 's/^up //')
  ip=$(detect_v4)
  if lsmod 2>/dev/null | grep -q '^ip_gre'; then gre="${G}loaded${N}"; else gre="${Y}not loaded${N}"; fi
  ui_section "Server"
  ui_kv "Host"    "$(hostname 2>/dev/null) (${ip:-no IPv4})"
  ui_kv "OS"      "$os"
  ui_kv "Kernel"  "$(uname -r)"
  ui_kv "CPU"     "${cpu:0:34} x$cores"
  ui_kv "RAM"     "${mem:-n/a}"
  ui_kv "Uptime"  "${up:-n/a}"
  ui_kv "GRE mod" "$gre"
}

ui_prompt() { printf '\n  %sSelect%s %s>%s ' "$B" "$N" "$C" "$N"; read -r o; }
ui_pause()  { echo; read -rp "  Press Enter to continue..." _; }
ui_clear()  { [ -t 1 ] && clear; return 0; }

manage_menu() {
  local o
  while true; do
    ui_clear
    ui_banner "MANAGE TUNNELS  v$VERSION" "status and control of every tunnel"
    list_tunnels_status
    ui_section "Control"
    ui_item 1 "Start tunnel"
    ui_item 2 "Stop tunnel"        "(watchdog is paused too)"
    ui_item 3 "Restart tunnel"
    ui_item 4 "Start on boot"      "(enable / disable)"
    ui_section "Settings"
    ui_item 5 "Set MTU manually"
    ui_item 6 "Extra IPv6 addresses" "(change count)"
    ui_item 7 "View logs"
    ui_section "Danger zone"
    ui_item 8 "Remove a tunnel"
    ui_item 9 "Uninstall everything"
    echo; ui_item 0 "Back"
    ui_prompt
    case "$o" in
      1) start_tunnel ;;
      2) stop_tunnel ;;
      3) restart_tunnel ;;
      4) toggle_boot ;;
      5) set_mtu_manual ;;
      6) set_extra ;;
      7) show_logs ;;
      8) remove_tunnel ;;
      9) uninstall_all ;;
      0) return ;;
      *) err "Invalid option." ;;
    esac
    ui_pause
  done
}

menu() {
  local o
  while true; do
    ui_clear
    ui_banner "GRE6 TUNNEL MANAGER  v$VERSION" "GRE over IPv4  |  IPv6 inside the tunnel"
    ui_summary
    ui_server_info
    ui_section "Setup"
    ui_item 1 "Setup IRAN server"    "(creates a hash code)"
    ui_item 2 "Setup KHAREJ server"  "(paste the hash code)"
    ui_item 3 "Show hash code"
    ui_section "Operate"
    ui_item 4 "Status / ping test"
    ui_item 5 "Ping keepalive"       "(auto-restart)"
    ui_item 6 "Restart tunnel"
    ui_item 7 "Remove tunnel"
    ui_section "Tools"
    ui_item 8  "Reinstall prerequisites"
    ui_item 9  "MTU test"            "(find & apply the best MTU)"
    ui_item 10 "Manage tunnels"      "(list, start, stop, boot, logs)"
    echo; ui_item 0 "Exit"
    ui_prompt
    case "$o" in
      1) setup_iran ;;
      2) setup_foreign ;;
      3) show_code ;;
      4) show_status ;;
      5) watchdog ;;
      6) restart_tunnel ;;
      7) remove_tunnel ;;
      8) install_deps force ;;
      9) mtu_test ;;
      10) manage_menu; continue ;;
      0) echo; exit 0 ;;
      *) err "Invalid option." ;;
    esac
    ui_pause
  done
}

# ---------------------------------------------------------- entry
# allow sourcing for tests
[ "${GRE6_SOURCE_ONLY:-0}" = "1" ] && return 0 2>/dev/null

need_root
case "${1:-}" in
  up)    tunnel_up "${2:?name}" ;;
  down)  tunnel_down "${2:?name}" ;;
  watch) tunnel_watch "${2:?name}" ;;
  mtu)   mtu_cli "${2:?name}" "${3:-}" ;;
  list)  list_tunnels_status ;;
  version|-v|--version) echo "gre6 $VERSION" ;;
  manage) manage_menu ;;
  *)     install_deps; menu ;;
esac
