#!/bin/bash
set -euo pipefail

# PiAWG Docker Entrypoint
# - Auto-initializes keys, obfuscation params, awg0.conf, and setupVars.conf on first boot
# - Preserves server keys, obfuscation params (H1-H4), and [Peer] blocks across restarts
# - Syncs explicitly provided runtime environment variables (.env) and egress NIC on restart
# - Auto-falls back to iptables-legacy on hosts lacking nf_tables kernel support (e.g. Synology DSM)

HAS_ENV_HOST="${PIAWG_HOST+1}"
HAS_ENV_PORT="${PIAWG_PORT+1}"
HAS_ENV_ENDPOINT_PORT="${PIAWG_ENDPOINT_PORT+1}"
HAS_ENV_DNS1="${PIAWG_DNS1+1}"
HAS_ENV_DNS2="${PIAWG_DNS2+1}"
HAS_ENV_SUBNET="${PIAWG_SUBNET+1}"
HAS_ENV_MTU="${PIAWG_MTU+1}"
HAS_ENV_ALLOWED_IPS="${PIAWG_ALLOWED_IPS+1}"
HAS_ENV_KEEPALIVE="${PIAWG_KEEPALIVE+1}"
HAS_ENV_USE_PSK="${PIAWG_USE_PSK+1}"
HAS_ENV_LAN_BYPASS="${PIAWG_LAN_BYPASS+1}"
HAS_ENV_IPV6_BLOCK="${PIAWG_IPV6_BLOCK+1}"

DIR="${PIAWG_DIR:-/etc/amnezia/amneziawg}"
IFACE="${PIAWG_IFACE:-awg0}"
REAL_AWG="${REAL_AWG:-/usr/bin/awg}"
AWG_QUICK="${AWG_QUICK:-/usr/bin/awg-quick}"

log() {
  echo "[piawg-docker] $*"
}

if [[ ! "$IFACE" =~ ^[a-zA-Z0-9_]{1,15}$ ]]; then
  log "ERROR: Invalid PIAWG_IFACE '${IFACE}'. Use 1-15 alphanumeric or '_' characters."
  exit 1
fi

CONF="${DIR}/${IFACE}.conf"
KEYS_DIR="${DIR}/keys"
CONFIGS_DIR="${DIR}/configs"
BACKUP_DIR="${PIAWG_BACKUP_DIR:-${DIR}/backups}"
SETUP_VARS="${DIR}/setupVars.conf"
LAN_CONF="${DIR}/lan-access.conf"
if [[ -z "${PIAWG_CLI_BIN:-}" ]]; then
  _ep_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo "")"
  if [[ -n "$_ep_dir" && -x "${_ep_dir}/../bin/piawg" ]]; then
    PIAWG_CLI_BIN="${_ep_dir}/../bin/piawg"
  elif [[ -n "$_ep_dir" && -x "${_ep_dir}/piawg" ]]; then
    PIAWG_CLI_BIN="${_ep_dir}/piawg"
  else
    PIAWG_CLI_BIN="/usr/local/bin/piawg"
  fi
  unset _ep_dir
fi

normalize_subnet() {
  local s="${1:-10.8.1}"
  s="${s//[[:space:]]/}"
  s="${s%%/*}"
  s="${s%.}"
  if [[ "$s" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.[0-9]{1,3}$ ]]; then
    s="${BASH_REMATCH[1]}"
  fi
  printf '%s\n' "$s"
}

normalize_host() {
  local h="${1:-}"
  h="${h//[[:space:]]/}"
  h="${h#http://}"
  h="${h#https://}"
  h="${h%%/*}"
  if [[ "$h" =~ ^\[([^\]]+)\](:[0-9]+)?$ ]]; then
    h="${BASH_REMATCH[1]}"
  elif [[ "$h" != *:*:* && "$h" =~ ^([^:]+):[0-9]+$ ]]; then
    h="${BASH_REMATCH[1]}"
  fi
  printf '%s\n' "$h"
}

normalize_bool() {
  local b="${1:-1}"
  case "${b,,}" in
    1|true|yes|on)  printf '1\n' ;;
    0|false|no|off) printf '0\n' ;;
    *)              printf '%s\n' "$b" ;;
  esac
}

reject_symlinks() {
  local p
  for p in "$@"; do
    if [[ -L "$p" ]]; then
      log "ERROR: Refusing to follow symlink '${p}'."
      exit 1
    fi
  done
}

escape_dq() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

is_valid_subnet() {
  local s="$1"
  [[ "$s" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  local o1 o2 o3
  IFS='.' read -r o1 o2 o3 <<< "$s"
  (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 ))
}

is_valid_ipv4_cidr() {
  local cidr="$1"
  [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] || return 1
  local ip="${cidr%%/*}" mask="${cidr#*/}"
  if [[ "$cidr" == */* ]]; then
    [[ "$mask" =~ ^0[0-9]+$ ]] && return 1
    (( 10#$mask >= 1 && 10#$mask <= 32 )) || return 1
  fi
  local o1 o2 o3 o4 o
  IFS='.' read -r o1 o2 o3 o4 <<< "$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    [[ "$o" =~ ^0[0-9]+$ ]] && return 1
  done
  (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

canonical_ipv4_cidr() {
  local input="$1" o1 o2 o3 o4 pfx ip_int mask_int net_int
  input="${input//[[:space:]]/}"
  if [[ "$input" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1=$((10#${BASH_REMATCH[1]}))
    o2=$((10#${BASH_REMATCH[2]}))
    o3=$((10#${BASH_REMATCH[3]}))
    (( o1 <= 255 && o2 <= 255 && o3 <= 255 )) || return 1
    printf '%d.%d.%d.0/24\n' "$o1" "$o2" "$o3"
    return 0
  fi
  if [[ "$input" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?$ ]]; then
    o1=$((10#${BASH_REMATCH[1]}))
    o2=$((10#${BASH_REMATCH[2]}))
    o3=$((10#${BASH_REMATCH[3]}))
    o4=$((10#${BASH_REMATCH[4]}))
    pfx="${BASH_REMATCH[6]:-24}"
    pfx=$((10#$pfx))
    (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 && pfx <= 32 )) || return 1
    ip_int=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
    if (( pfx == 0 )); then
      mask_int=0
    else
      mask_int=$(( (0xFFFFFFFF << (32 - pfx)) & 0xFFFFFFFF ))
    fi
    net_int=$(( ip_int & mask_int ))
    printf '%d.%d.%d.%d/%d\n' \
      "$(( (net_int >> 24) & 255 ))" \
      "$(( (net_int >> 16) & 255 ))" \
      "$(( (net_int >> 8) & 255 ))" \
      "$(( net_int & 255 ))" \
      "$pfx"
    return 0
  fi
  return 1
}

detect_egress_dev() {
  local raw="${PIAWG_EGRESS_DEV:-}" dev="" _tok
  if [[ -n "$raw" ]]; then
    local -a _cand=()
    IFS=',' read -ra _cand <<< "$raw"
    for _tok in "${_cand[@]}"; do
      _tok="${_tok//[[:space:]]/}"
      if [[ -n "$_tok" && "$_tok" =~ ^[a-zA-Z0-9_.:@-]{1,15}$ ]]; then
        dev="$_tok"
        break
      fi
    done
  fi
  if [[ -z "$dev" ]]; then
    dev=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  fi
  dev="${dev:-eth0}"
  if [[ ! "$dev" =~ ^[a-zA-Z0-9_.:@-]{1,15}$ ]]; then
    dev="eth0"
  fi
  printf '%s\n' "$dev"
}

detect_net_mode() {
  if [[ "${PIAWG_ENTRYPOINT_INIT_ONLY:-0}" == "1" && -n "${PIAWG_TEST_NET_MODE:-}" ]]; then
    printf '%s\n' "$PIAWG_TEST_NET_MODE"
    return 0
  fi
  if ip link show docker0 &>/dev/null; then
    printf 'host\n'
    return 0
  fi
  local dev detail=""
  dev=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  if [[ -n "$dev" ]]; then
    detail=$(ip -d -o link show "$dev" 2>/dev/null || true)
    if [[ "$detail" =~ [[:space:]](macvlan|ipvlan)[[:space:]] && "$detail" =~ [[:space:]]link-netnsid[[:space:]] ]]; then
      printf 'br0/macvlan\n'; return 0
    elif [[ "$detail" =~ [[:space:]]veth[[:space:]] ]]; then
      printf 'bridge\n'; return 0
    fi
    printf 'host\n'
    return 0
  fi
  printf 'unknown\n'
}

CTSCRUB_ACTIVE=0
CTSCRUB_DEV=""
CTSCRUB_IP=""
CTSCRUB_SRV_CIDR=""

is_container_custom_l2() {
  local dev="$1" detail=""
  [[ -n "$dev" ]] || return 1
  ip link show docker0 &>/dev/null && return 1
  detail=$(ip -d -o link show "$dev" 2>/dev/null || true)
  [[ "$detail" =~ [[:space:]](ipvlan|macvlan)[[:space:]] && "$detail" =~ [[:space:]]link-netnsid[[:space:]] ]]
}

is_container_ipvlan() {
  local dev="$1" detail=""
  [[ -n "$dev" ]] || return 1
  ip link show docker0 &>/dev/null && return 1
  detail=$(ip -d -o link show "$dev" 2>/dev/null || true)
  [[ "$detail" =~ [[:space:]]ipvlan[[:space:]] && "$detail" =~ [[:space:]]link-netnsid[[:space:]] ]]
}

extract_conf_ipv4_net() {
  # Prints "<srv_ip> <srv_prefix> <srv_cidr>" from [Interface] Address in $CONF
  local raw_addr tok ip_part
  raw_addr="$(read_iface_key "$CONF" "Address")"
  IFS=',' read -r tok _ <<< "$raw_addr"
  tok="${tok//[[:space:]]/}"
  ip_part="${tok%%/*}"
  if [[ "$ip_part" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.[0-9]{1,3}$ ]]; then
    printf '%s %s %s.0/24\n' "$ip_part" "${BASH_REMATCH[1]}" "${BASH_REMATCH[1]}"
  fi
}

cleanup_ipvlan_lan_bypass() {
  local egress_dev="$1" srv_cidr="$2"
  local state_file="${PIAWG_IPVLAN_STATE:-/run/piawg-ipvlan-ips}"
  local old_ip _i
  if [[ -f "$state_file" && -n "$egress_dev" ]]; then
    while IFS= read -r old_ip; do
      [[ -n "$old_ip" ]] || continue
      ip -4 addr del "${old_ip}/32" dev "$egress_dev" 2>/dev/null || true
    done < "$state_file"
  fi
  rm -f "$state_file" 2>/dev/null || true
  if [[ -n "$egress_dev" && -n "$srv_cidr" ]]; then
    for (( _i=0; _i<10; _i++ )); do
      iptables -w 5 -t mangle -D PREROUTING -i "$egress_dev" -d "$srv_cidr" -j MARK --set-xmark 0x51a/0xfff 2>/dev/null || break
    done
  fi
  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="70:" && /lookup local/{f=1} END{exit !f}' || break
    ip -4 rule del pref 70 2>/dev/null || break
  done
  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="80:" && /lookup 201/{f=1} END{exit !f}' || break
    ip -4 rule del pref 80 2>/dev/null || break
  done
  ip -4 route flush table 201 2>/dev/null || true
}

sync_ipvlan_lan_bypass() {
  local egress_dev="$1" egress_ip="$2"
  local state_file="${PIAWG_IPVLAN_STATE:-/run/piawg-ipvlan-ips}"
  local srv_ip="" srv_prefix="" srv_cidr="" _i
  read -r srv_ip srv_prefix srv_cidr <<< "$(extract_conf_ipv4_net)"

  if [[ ! -f "$CONF" ]] || ! awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*\[/{i=0} i && /^[ \t]*PostUp[ \t]*=.*-j[ \t]+RETURN([ \t;]|$)/{f=1} END{exit !f}' "$CONF"; then
    cleanup_ipvlan_lan_bypass "$egress_dev" "${srv_cidr:-$CTSCRUB_SRV_CIDR}"
    CTSCRUB_SRV_CIDR=""
    return 0
  fi

  [[ -n "$srv_ip" && -n "$srv_cidr" ]] || return 0
  CTSCRUB_SRV_CIDR="$srv_cidr"

  ip -4 route replace "$srv_cidr" dev "$IFACE" table 201
  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="70:" && /lookup local/{f=1} END{exit !f}' || break
    ip -4 rule del pref 70 2>/dev/null || break
  done
  ip -4 rule add pref 70 to "${srv_ip}/32" lookup local

  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="80:" && /lookup 201/{f=1} END{exit !f}' || break
    ip -4 rule del pref 80 2>/dev/null || break
  done
  ip -4 rule add pref 80 to "$srv_cidr" lookup 201

  for (( _i=0; _i<10; _i++ )); do
    iptables -w 5 -t mangle -D PREROUTING -i "$egress_dev" -d "$srv_cidr" -j MARK --set-xmark 0x51a/0xfff 2>/dev/null || break
  done
  iptables -w 5 -t mangle -I PREROUTING 2 -i "$egress_dev" -d "$srv_cidr" -j MARK --set-xmark 0x51a/0xfff 2>/dev/null || \
    iptables -w 5 -t mangle -A PREROUTING -i "$egress_dev" -d "$srv_cidr" -j MARK --set-xmark 0x51a/0xfff

  # macvlan already demultiplexes by its dedicated container MAC; only ipvlan requires
  # registering active peer /32s on egress_dev to populate the kernel ipvlan L2 IP hash table.
  if ! is_container_ipvlan "$egress_dev"; then
    return 0
  fi

  local active_ips old_ip peer_ip tmp_state
  active_ips=$(awk -v pfx="${srv_prefix}." -v skip1="$egress_ip" -v skip2="$srv_ip" '
    /^[ \t]*\[Peer\][ \t]*(#.*)?$/ { in_p=1; next }
    /^[ \t]*\[/ { in_p=0; next }
    in_p && /^[ \t]*AllowedIPs[ \t]*=/ {
      line = $0
      sub(/#.*$/, "", line)
      sub(/^[ \t]*AllowedIPs[ \t]*=[ \t]*/, "", line)
      n = split(line, arr, ",")
      for (i = 1; i <= n; i++) {
        tok = arr[i]
        gsub(/^[ \t]+|[ \t\r]+$/, "", tok)
        mask = "32"
        if (tok ~ /\//) {
          mask = tok
          sub(/^.*\//, "", mask)
          sub(/\/.*$/, "", tok)
        }
        if (mask != "32") continue
        if (pfx != "." && index(tok, pfx) != 1) continue
        if (tok ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && tok != skip1 && tok != skip2) {
          m = split(tok, o, ".")
          if (o[1]+0 <= 255 && o[2]+0 <= 255 && o[3]+0 <= 255 && o[4]+0 >= 1 && o[4]+0 <= 254) print tok
        }
      }
    }
  ' "$CONF" | sort -u)

  if [[ -f "$state_file" ]]; then
    while IFS= read -r old_ip; do
      [[ -n "$old_ip" ]] || continue
      if ! printf '%s\n' "$active_ips" | grep -qxF "$old_ip"; then
        ip -4 addr del "${old_ip}/32" dev "$egress_dev" 2>/dev/null || true
      fi
    done < "$state_file"
  fi

  while IFS= read -r peer_ip; do
    [[ -n "$peer_ip" ]] || continue
    ip -4 addr replace "${peer_ip}/32" dev "$egress_dev" noprefixroute
  done <<< "$active_ips"

  mkdir -p "$(dirname "$state_file")" 2>/dev/null || true
  tmp_state=$(mktemp "${state_file}.XXXXXX")
  if [[ -n "$active_ips" ]]; then
    printf '%s\n' "$active_ips" > "$tmp_state"
  else
    : > "$tmp_state"
  fi
  chmod 600 "$tmp_state" 2>/dev/null || true
  mv -f "$tmp_state" "$state_file"
}

teardown_ipvlan_ct_scrubber() {
  (( CTSCRUB_ACTIVE == 1 )) || return 0
  local _i
  cleanup_ipvlan_lan_bypass "$CTSCRUB_DEV" "$CTSCRUB_SRV_CIDR"
  CTSCRUB_SRV_CIDR=""
  if [[ -n "$CTSCRUB_DEV" && -n "$CTSCRUB_IP" ]]; then
    for (( _i=0; _i<10; _i++ )); do
      iptables -w 5 -t mangle -D PREROUTING -i "$CTSCRUB_DEV" -d "$CTSCRUB_IP" -j PIAWG_CTSCRUB 2>/dev/null || break
    done
  fi
  iptables -w 5 -t mangle -F PIAWG_CTSCRUB 2>/dev/null || true
  iptables -w 5 -t mangle -X PIAWG_CTSCRUB 2>/dev/null || true
  if [[ -n "$CTSCRUB_DEV" ]]; then
    for (( _i=0; _i<10; _i++ )); do
      iptables -w 5 -t filter -D FORWARD -i "$CTSCRUB_DEV" -o ctscrub0 -j ACCEPT 2>/dev/null || break
    done
  fi
  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="50:" && /lookup 200/{f=1} END{exit !f}' || break
    ip -4 rule del pref 50 2>/dev/null || break
  done
  ip -4 route flush table 200 2>/dev/null || true
  if ! ip -4 rule show 2>/dev/null | awk '$1=="0:" && /lookup local/{f=1} END{exit !f}'; then
    ip -4 rule add pref 0 lookup local 2>/dev/null || true
  fi
  for (( _i=0; _i<10; _i++ )); do
    ip -4 rule show 2>/dev/null | awk '$1=="100:" && /lookup local/{f=1} END{exit !f}' || break
    ip -4 rule del pref 100 lookup local 2>/dev/null || break
  done
  ip link del ctscrub0 2>/dev/null || true
  CTSCRUB_ACTIVE=0
}

setup_ipvlan_ct_scrubber() {
  local egress_dev egress_ip egress_mtu listen_port sys_net mac1 rp1 rp_all rp_egress sysctl_egress srv_ip="" srv_prefix="" srv_cidr="" _i
  egress_dev="$(detect_egress_dev)"
  is_container_custom_l2 "$egress_dev" || return 0
  sysctl_egress="${egress_dev//./\/}"

  sys_net="${PIAWG_SYS_CLASS_NET:-/sys/class/net}"
  read -r srv_ip srv_prefix srv_cidr <<< "$(extract_conf_ipv4_net)"
  egress_ip=$(ip -4 -o addr show dev "$egress_dev" scope global 2>/dev/null | awk -v pfx="${srv_prefix}." '
    {
      split($4, a, "/")
      if (pfx != "." && index(a[1], pfx) == 1) next
      print a[1]
      exit
    }
  ')
  if [[ -z "$egress_ip" ]]; then
    log "WARNING: Could not determine IPv4 address on ipvlan interface ${egress_dev}; skipping conntrack scrubber."
    return 0
  fi

  listen_port="$(read_iface_key "$CONF" "ListenPort")"
  listen_port="${listen_port:-$PORT}"
  [[ "$listen_port" =~ ^[0-9]+$ ]] || listen_port="443"

  egress_mtu=$(cat "${sys_net}/${egress_dev}/mtu" 2>/dev/null || echo "1500")
  [[ "$egress_mtu" =~ ^[0-9]+$ ]] || egress_mtu="1500"

  CTSCRUB_ACTIVE=1
  CTSCRUB_DEV="$egress_dev"
  CTSCRUB_IP="$egress_ip"

  if ! (
    set -e
    if ! ip link show ctscrub0 &>/dev/null; then
      ip link add ctscrub0 type veth peer name ctscrub1
    fi
    ip -4 addr replace 169.254.254.1/30 dev ctscrub0
    ip -4 addr replace 169.254.254.2/30 dev ctscrub1
    ip link set ctscrub0 mtu "$egress_mtu" up
    ip link set ctscrub1 mtu "$egress_mtu" up

    sysctl -w net.ipv4.conf.all.rp_filter=0 \
              net.ipv4.conf.ctscrub0.rp_filter=0 \
              net.ipv4.conf.ctscrub1.rp_filter=0 \
              "net.ipv4.conf.${sysctl_egress}.rp_filter=0" >/dev/null 2>&1 || true

    mac1=$(cat "${sys_net}/ctscrub1/address")
    ip neigh replace 169.254.254.2 lladdr "$mac1" nud permanent dev ctscrub0

    if ! ip -4 rule show | awk '$1=="100:" && /lookup local/{f=1} END{exit !f}'; then
      ip -4 rule add pref 100 lookup local
    fi
    for (( _i=0; _i<10; _i++ )); do
      ip -4 rule show | awk '$1=="0:" && /lookup local/{f=1} END{exit !f}' || break
      ip -4 rule del pref 0 lookup local
    done

    ip -4 route replace default via 169.254.254.2 dev ctscrub0 table 200
    for (( _i=0; _i<10; _i++ )); do
      ip -4 rule show | awk '$1=="50:" && /lookup 200/{f=1} END{exit !f}' || break
      ip -4 rule del pref 50
    done
    ip -4 rule add pref 50 fwmark 0x51a/0xfff iif "$egress_dev" lookup 200

    iptables -w 5 -t mangle -N PIAWG_CTSCRUB 2>/dev/null || iptables -w 5 -t mangle -F PIAWG_CTSCRUB
    iptables -w 5 -t mangle -A PIAWG_CTSCRUB -p udp --dport "$listen_port" -j RETURN
    iptables -w 5 -t mangle -A PIAWG_CTSCRUB -j MARK --set-xmark 0x51a/0xfff
    for (( _i=0; _i<10; _i++ )); do
      iptables -w 5 -t mangle -D PREROUTING -i "$egress_dev" -d "$egress_ip" -j PIAWG_CTSCRUB 2>/dev/null || break
    done
    iptables -w 5 -t mangle -I PREROUTING 1 -i "$egress_dev" -d "$egress_ip" -j PIAWG_CTSCRUB

    iptables -w 5 -t filter -C FORWARD -i "$egress_dev" -o ctscrub0 -j ACCEPT 2>/dev/null || \
      iptables -w 5 -t filter -I FORWARD 1 -i "$egress_dev" -o ctscrub0 -j ACCEPT
  ); then
    teardown_ipvlan_ct_scrubber
    log "WARNING: Failed to enable ipvlan conntrack scrubber on ${egress_dev}; VPN clients may connect without internet access."
    return 0
  fi

  sync_ipvlan_lan_bypass "$egress_dev" "$egress_ip" || \
    log "WARNING: Failed to sync ipvlan PIAWG_LAN_BYPASS peer routes on ${egress_dev}."

  rp1=$(sysctl -n net.ipv4.conf.ctscrub1.rp_filter 2>/dev/null || echo "0")
  rp_all=$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || echo "0")
  rp_egress=$(sysctl -n "net.ipv4.conf.${sysctl_egress}.rp_filter" 2>/dev/null || echo "0")
  if [[ "$rp1" == "1" || "$rp_all" == "1" || "$rp_egress" == "1" ]]; then
    log "WARNING: Strict rp_filter=1 detected (all=${rp_all}, ctscrub1=${rp1}, ${egress_dev}=${rp_egress}); reverse-NAT replies may be dropped — pass '--sysctl net.ipv4.conf.all.rp_filter=0 --sysctl net.ipv4.conf.default.rp_filter=0' to the container."
  fi
}

HOST="$(normalize_host "${PIAWG_HOST:-}")"
PORT="${PIAWG_PORT:-443}"
PORT="${PORT//[[:space:]]/}"
ENDPOINT_PORT="${PIAWG_ENDPOINT_PORT:-}"
ENDPOINT_PORT="${ENDPOINT_PORT//[[:space:]]/}"
DNS1="${PIAWG_DNS1:-1.1.1.1}"
DNS2="${PIAWG_DNS2:-}"
SUBNET="$(normalize_subnet "${PIAWG_SUBNET:-10.8.1}")"
MTU="${PIAWG_MTU:-1280}"
MTU="${MTU//[[:space:]]/}"
ALLOWED_IPS="${PIAWG_ALLOWED_IPS:-0.0.0.0/0}"
KEEPALIVE="${PIAWG_KEEPALIVE:-25}"
KEEPALIVE="${KEEPALIVE//[[:space:]]/}"
USE_PSK="$(normalize_bool "${PIAWG_USE_PSK:-1}")"
LAN_BYPASS="${PIAWG_LAN_BYPASS:-}"
IPV6_BLOCK="$(normalize_bool "${PIAWG_IPV6_BLOCK:-1}")"

if [[ -n "$HOST" && ! "$HOST" =~ ^[a-zA-Z0-9.:_-]+$ ]]; then
  log "ERROR: Invalid PIAWG_HOST '${HOST}'. Only hostname, IPv4, or IPv6 characters are allowed."
  exit 1
fi
if ! is_valid_subnet "$SUBNET"; then
  log "ERROR: Invalid PIAWG_SUBNET '${PIAWG_SUBNET:-}'. Use a valid 3-octet IPv4 prefix (e.g. 10.8.1) or /24 CIDR (e.g. 10.8.1.0/24)."
  exit 1
fi
if [[ ! "$PORT" =~ ^[0-9]+$ ]] || (( 10#$PORT < 1 || 10#$PORT > 65535 )); then
  log "ERROR: Invalid PIAWG_PORT '${PORT}'. Must be an integer between 1 and 65535."
  exit 1
fi
PORT="$((10#$PORT))"
if [[ -n "$ENDPOINT_PORT" ]]; then
  if [[ ! "$ENDPOINT_PORT" =~ ^[0-9]+$ ]] || (( 10#$ENDPOINT_PORT < 1 || 10#$ENDPOINT_PORT > 65535 )); then
    log "ERROR: Invalid PIAWG_ENDPOINT_PORT '${ENDPOINT_PORT}'. Must be an integer between 1 and 65535."
    exit 1
  fi
  ENDPOINT_PORT="$((10#$ENDPOINT_PORT))"
fi
if [[ ! "$MTU" =~ ^[0-9]+$ ]] || (( 10#$MTU < 576 || 10#$MTU > 9000 )); then
  log "ERROR: Invalid PIAWG_MTU '${MTU}'. Must be an integer between 576 and 9000."
  exit 1
fi
MTU="$((10#$MTU))"
DNS_RE=$'^[a-zA-Z0-9.:, \t_-]+$'
AIPS_RE=$'^[0-9a-fA-F.:/, \t]+$'
if [[ "$DNS1" == *$'\n'* || "$DNS1" == *$'\r'* || "$DNS2" == *$'\n'* || "$DNS2" == *$'\r'* ]] || \
   [[ -z "$DNS1" || ! "$DNS1" =~ $DNS_RE ]] || \
   [[ -n "$DNS2" && ! "$DNS2" =~ $DNS_RE ]]; then
  log "ERROR: Invalid PIAWG_DNS1 or PIAWG_DNS2 format."
  exit 1
fi
if [[ "$ALLOWED_IPS" == *$'\n'* || "$ALLOWED_IPS" == *$'\r'* ]] || \
   [[ -z "$ALLOWED_IPS" || ! "$ALLOWED_IPS" =~ $AIPS_RE ]]; then
  log "ERROR: Invalid PIAWG_ALLOWED_IPS '${ALLOWED_IPS}'."
  exit 1
fi
if [[ ! "$KEEPALIVE" =~ ^[0-9]+$ ]] || (( 10#$KEEPALIVE > 65535 )); then
  log "ERROR: Invalid PIAWG_KEEPALIVE '${KEEPALIVE}'. Must be an integer between 0 and 65535."
  exit 1
fi
KEEPALIVE="$((10#$KEEPALIVE))"
if [[ "$USE_PSK" != "0" && "$USE_PSK" != "1" ]]; then
  log "ERROR: Invalid PIAWG_USE_PSK '${PIAWG_USE_PSK:-}'. Expected 1/true/yes or 0/false/no."
  exit 1
fi
if [[ "$IPV6_BLOCK" != "0" && "$IPV6_BLOCK" != "1" ]]; then
  log "ERROR: Invalid PIAWG_IPV6_BLOCK '${PIAWG_IPV6_BLOCK:-}'. Expected 1/true/yes or 0/false/no."
  exit 1
fi

NAT_EGRESS_DESC=""

build_nat_rules() {
  local sub="$1" egress_dev="$2" bypass_list="$3" net_mode="${4:-}"
  local vpn_cidr up down cidr norm_cidr
  vpn_cidr="$(canonical_ipv4_cidr "$sub")"
  [[ -n "$net_mode" ]] || net_mode="$(detect_net_mode)"

  up="iptables -w 5 -C FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -w 5 -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  up="${up}; iptables -w 5 -C FORWARD -i %i -j ACCEPT 2>/dev/null || iptables -w 5 -A FORWARD -i %i -j ACCEPT"
  down="while iptables -w 5 -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done"
  down="${down}; while iptables -w 5 -D FORWARD -i %i -j ACCEPT 2>/dev/null; do :; done"

  if [[ -n "$bypass_list" ]]; then
    local -a cidrs=()
    IFS=',' read -ra cidrs <<< "$bypass_list"
    for cidr in "${cidrs[@]}"; do
      cidr="${cidr#"${cidr%%[![:space:]]*}"}"
      cidr="${cidr%"${cidr##*[![:space:]]}"}"
      [[ -z "$cidr" ]] && continue
      if ! is_valid_ipv4_cidr "$cidr"; then
        log "WARNING: Skipping invalid CIDR '${cidr}' in PIAWG_LAN_BYPASS"
        continue
      fi
      if [[ "$cidr" == */* ]]; then
        norm_cidr="$(canonical_ipv4_cidr "$cidr")"
      else
        norm_cidr="${cidr}/32"
      fi
      up="${up}; iptables -w 5 -t nat -C POSTROUTING -s ${vpn_cidr} -d ${norm_cidr} -j RETURN 2>/dev/null || iptables -w 5 -t nat -I POSTROUTING -s ${vpn_cidr} -d ${norm_cidr} -j RETURN"
      down="${down}; while iptables -w 5 -t nat -D POSTROUTING -s ${vpn_cidr} -d ${norm_cidr} -j RETURN 2>/dev/null; do :; done"
    done
  fi

  local raw_override="${PIAWG_EGRESS_DEV:-}" _tok _seen_devs=""
  local -a override_devs=() _raw_devs=()
  if [[ -n "${raw_override//[[:space:],]/}" ]]; then
    IFS=',' read -ra _raw_devs <<< "$raw_override"
    for _tok in "${_raw_devs[@]}"; do
      _tok="${_tok//[[:space:]]/}"
      [[ -z "$_tok" ]] && continue
      if [[ ! "$_tok" =~ ^[a-zA-Z0-9_.:@-]{1,15}$ ]]; then
        log "WARNING: Skipping invalid interface '${_tok}' in PIAWG_EGRESS_DEV"
        continue
      fi
      if [[ ",${_seen_devs}," != *",${_tok},"* ]]; then
        override_devs+=("$_tok")
        _seen_devs="${_seen_devs:+${_seen_devs},}${_tok}"
      fi
    done
  fi

  if (( ${#override_devs[@]} > 0 )); then
    for _tok in "${override_devs[@]}"; do
      up="${up}; iptables -w 5 -t nat -C POSTROUTING -s ${vpn_cidr} -o ${_tok} -j MASQUERADE 2>/dev/null || iptables -w 5 -t nat -A POSTROUTING -s ${vpn_cidr} -o ${_tok} -j MASQUERADE"
      down="${down}; while iptables -w 5 -t nat -D POSTROUTING -s ${vpn_cidr} -o ${_tok} -j MASQUERADE 2>/dev/null; do :; done"
    done
    NAT_EGRESS_DESC="$_seen_devs"
  elif [[ "$net_mode" == "host" ]]; then
    up="${up}; iptables -w 5 -t nat -C POSTROUTING -s ${vpn_cidr} ! -o %i -j MASQUERADE 2>/dev/null || iptables -w 5 -t nat -A POSTROUTING -s ${vpn_cidr} ! -o %i -j MASQUERADE"
    down="${down}; while iptables -w 5 -t nat -D POSTROUTING -s ${vpn_cidr} ! -o %i -j MASQUERADE 2>/dev/null; do :; done"
    NAT_EGRESS_DESC="!${IFACE}"
  else
    up="${up}; iptables -w 5 -t nat -C POSTROUTING -s ${vpn_cidr} -o ${egress_dev} -j MASQUERADE 2>/dev/null || iptables -w 5 -t nat -A POSTROUTING -s ${vpn_cidr} -o ${egress_dev} -j MASQUERADE"
    down="${down}; while iptables -w 5 -t nat -D POSTROUTING -s ${vpn_cidr} -o ${egress_dev} -j MASQUERADE 2>/dev/null; do :; done"
    NAT_EGRESS_DESC="$egress_dev"
  fi
  POST_UP_RULE="$up"
  POST_DOWN_RULE="$down"
}

TCPMSS_POST_UP_RULE="iptables -w 5 -C FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -w 5 -I FORWARD 1 -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -w 5 -C FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -w 5 -I FORWARD 1 -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
TCPMSS_POST_DOWN_RULE="while iptables -w 5 -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done; while iptables -w 5 -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done"

IPV6_BLOCK_ACTIVE=0
IPV6_ULA_PREFIX=""
IPV6_POST_UP_RULE="ip6tables -w 5 -C FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || ip6tables -w 5 -I FORWARD 1 -i %i -j REJECT --reject-with icmp6-adm-prohibited"
IPV6_POST_DOWN_RULE="while ip6tables -w 5 -D FORWARD -i %i -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; do :; done"

derive_ula_prefix() {
  local sub="$1" o1 o2 o3
  IFS='.' read -r o1 o2 o3 <<< "$sub"
  printf 'fd00:%d:%d:%d\n' "$((10#$o1))" "$((10#$o2))" "$((10#$o3))"
}

probe_ipv6_block() {
  local eff_sub="$1" eff_mtu="$2" eff_enabled="$3"
  IPV6_BLOCK_ACTIVE=0
  IPV6_ULA_PREFIX=""

  if [[ "$eff_enabled" != "1" ]]; then
    log "IPv6 leak prevention disabled (PIAWG_IPV6_BLOCK=0); running in IPv4-only mode."
    return 0
  fi

  local proc_v6_dir="${PIAWG_PROC_IPV6_DIR:-/proc/sys/net/ipv6/conf/all}"
  local -a other_failures=()
  local need_fwd_hint=0 need_mtu_hint=0 need_v6_hint=0

  local v6_disabled=""
  if [[ -r "${proc_v6_dir}/disable_ipv6" ]]; then
    v6_disabled=$(cat "${proc_v6_dir}/disable_ipv6" 2>/dev/null || true)
    v6_disabled="${v6_disabled//[[:space:]]/}"
  fi
  if [[ "$v6_disabled" != "0" ]]; then
    other_failures+=("IPv6 disabled")
    need_v6_hint=1
  fi

  local v6_fwd=""
  if [[ -r "${proc_v6_dir}/forwarding" ]]; then
    v6_fwd=$(cat "${proc_v6_dir}/forwarding" 2>/dev/null || true)
    v6_fwd="${v6_fwd//[[:space:]]/}"
  fi
  if [[ "$v6_fwd" != "1" ]]; then
    need_fwd_hint=1
  fi

  if ! command -v ip6tables &>/dev/null || ! ip6tables -w 5 -L FORWARD >/dev/null 2>&1; then
    other_failures+=("ip6tables unavailable")
  else
    local _pid_tag="$$"
    _pid_tag="${_pid_tag: -7}"
    local probe_chain="PWG6_${IFACE:0:15}_${_pid_tag}"
    local reject_ok=0
    if ip6tables -w 5 -N "$probe_chain" >/dev/null 2>&1; then
      if ip6tables -w 5 -A "$probe_chain" -j REJECT --reject-with icmp6-adm-prohibited >/dev/null 2>&1; then
        reject_ok=1
      fi
      ip6tables -w 5 -F "$probe_chain" >/dev/null 2>&1 || true
      ip6tables -w 5 -X "$probe_chain" >/dev/null 2>&1 || true
    fi
    if (( reject_ok == 0 )); then
      other_failures+=("ip6tables REJECT unsupported")
    fi
  fi

  if [[ ! "$eff_mtu" =~ ^[0-9]+$ ]] || (( 10#$eff_mtu < 1280 )); then
    other_failures+=("PIAWG_MTU=${eff_mtu} < 1280")
    need_mtu_hint=1
  fi

  if (( need_fwd_hint == 1 || ${#other_failures[@]} > 0 )); then
    if (( need_fwd_hint == 1 && ${#other_failures[@]} == 0 )); then
      log "WARNING: IPv6 leak protection is off — clients with IPv6 may leak their real IP."
      log "HINT: For bridge/ipvlan containers add '--sysctl net.ipv6.conf.all.forwarding=1'; for network_mode: host set 'net.ipv6.conf.all.forwarding=1' on the host OS (e.g. /etc/sysctl.d/)."
    else
      local reason_str="" f
      if (( need_fwd_hint == 1 )); then
        other_failures=("IPv6 forwarding off" "${other_failures[@]}")
      fi
      for f in "${other_failures[@]}"; do
        reason_str="${reason_str:+${reason_str}; }${f}"
      done
      log "WARNING: IPv6 leak protection is off — clients with IPv6 may leak their real IP (${reason_str})."
      if (( need_fwd_hint == 1 )); then
        log "HINT: For bridge/ipvlan containers add '--sysctl net.ipv6.conf.all.forwarding=1'; for network_mode: host set 'net.ipv6.conf.all.forwarding=1' on the host OS (e.g. /etc/sysctl.d/)."
      fi
      if (( need_mtu_hint == 1 )); then
        log "HINT: Set PIAWG_MTU=1280 (minimum required for IPv6) to enable it."
      fi
      if (( need_v6_hint == 1 )); then
        log "HINT: Enable IPv6 on the container (net.ipv6.conf.all.disable_ipv6=0) to fix this."
      fi
    fi
    return 0
  fi

  IPV6_BLOCK_ACTIVE=1
  IPV6_ULA_PREFIX="$(derive_ula_prefix "$eff_sub")"
  log "IPv6 leak prevention active (ULA: ${IPV6_ULA_PREFIX}::/64, ip6tables FORWARD REJECT)."
  return 0
}

extract_client_conf_ula() {
  local cf="$1"
  [[ -f "$cf" && ! -L "$cf" ]] || return 0
  awk '
    /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; next }
    /^[ \t]*\[/ { in_i = 0; next }
    in_i {
      line = $0
      sub(/[ \t]*#.*$/, "", line)
      if (line ~ /^[ \t]*Address[ \t]*=/) {
        sub(/^[ \t]*Address[ \t]*=[ \t]*/, "", line)
        n = split(line, arr, ",")
        for (i = 1; i <= n; i++) {
          tok = arr[i]
          gsub(/^[ \t]+|[ \t\r]+$/, "", tok)
          if (index(tok, ":") > 0) {
            print tok
            exit
          }
        }
      }
    }
  ' "$cf"
}

sync_ipv6_block_conf() {
  local file="$1" eff_sub="$2"
  local cur_addr tmp_conf
  cur_addr="$(read_iface_key "$file" "Address")"

  if (( IPV6_BLOCK_ACTIVE == 1 )); then
    local ula_addr="${IPV6_ULA_PREFIX}::1/64"
    if [[ -n "$cur_addr" && "$cur_addr" != *:* ]]; then
      upsert_iface_key "$file" "Address" "${cur_addr}, ${ula_addr}"
    fi
    local cur_v6_postup cur_v6_postdown v6_up_cnt v6_down_cnt
    cur_v6_postup=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostUp[ \t]*=.*ip6tables.*icmp6-adm-prohibited/{sub(/^[ \t]*PostUp[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$file")
    cur_v6_postdown=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostDown[ \t]*=.*ip6tables.*icmp6-adm-prohibited/{sub(/^[ \t]*PostDown[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$file")
    v6_up_cnt=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostUp[ \t]*=.*ip6tables.*icmp6-adm-prohibited/{c++} END{print c+0}' "$file")
    v6_down_cnt=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostDown[ \t]*=.*ip6tables.*icmp6-adm-prohibited/{c++} END{print c+0}' "$file")
    if [[ -z "$cur_v6_postup" ]]; then
      tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
      V6_UP="$IPV6_POST_UP_RULE" V6_DOWN="$IPV6_POST_DOWN_RULE" awk '
        BEGIN { up = ENVIRON["V6_UP"]; down = ENVIRON["V6_DOWN"]; in_i = 0; inserted = 0 }
        /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; print; next }
        /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ {
          if (in_i && !inserted) {
            print "PostUp = " up
            print "PostDown = " down
            inserted = 1
          }
          in_i = 0; print; next
        }
        in_i && /^[ \t]*Post(Up|Down)[ \t]*=.*ip6tables.*icmp6-adm-prohibited/ { next }
        { print }
        END {
          if (in_i && !inserted) {
            print "PostUp = " up
            print "PostDown = " down
          }
        }
      ' "$file" > "$tmp_conf"
      chmod 600 "$tmp_conf" 2>/dev/null || true
      mv -f "$tmp_conf" "$file"
    elif [[ "$cur_v6_postup" != "$IPV6_POST_UP_RULE" || "$cur_v6_postdown" != "$IPV6_POST_DOWN_RULE" || "$v6_up_cnt" != "1" || "$v6_down_cnt" != "1" ]]; then
      tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
      V6_UP="$IPV6_POST_UP_RULE" V6_DOWN="$IPV6_POST_DOWN_RULE" awk '
        BEGIN { up = ENVIRON["V6_UP"]; down = ENVIRON["V6_DOWN"]; in_i = 0; replaced = 0 }
        /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; print; next }
        /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ { in_i = 0; print; next }
        in_i && /^[ \t]*PostUp[ \t]*=.*ip6tables.*icmp6-adm-prohibited/ {
          if (!replaced) {
            print "PostUp = " up
            print "PostDown = " down
            replaced = 1
          }
          next
        }
        in_i && /^[ \t]*PostDown[ \t]*=.*ip6tables.*icmp6-adm-prohibited/ { next }
        { print }
      ' "$file" > "$tmp_conf"
      chmod 600 "$tmp_conf" 2>/dev/null || true
      mv -f "$tmp_conf" "$file"
      log "Updated ip6tables FORWARD REJECT rules in ${file}"
    fi

    # Restore dual-stack peer ULA /128 AllowedIPs if previously stripped during an IPv6-off fallback
    local peer_ula_map="" pname pcf pula
    while IFS= read -r pname; do
      [[ -n "$pname" ]] || continue
      [[ "${pname,,}" == "setupvars" || "${pname,,}" == "${IFACE,,}" ]] && continue
      pcf=""
      if [[ -f "$CONFIGS_DIR/${pname}.conf" ]]; then
        pcf="$CONFIGS_DIR/${pname}.conf"
      elif [[ -f "$DIR/${pname}.conf" && "$DIR/${pname}.conf" != "$SETUP_VARS" && "$DIR/${pname}.conf" != "$CONF" ]]; then
        pcf="$DIR/${pname}.conf"
      fi
      [[ -n "$pcf" ]] || continue
      pula="$(extract_client_conf_ula "$pcf")"
      if [[ -n "$pula" ]]; then
        peer_ula_map="${peer_ula_map}${pname}=${pula}"$'\n'
      fi
    done < <(list_registered_peer_names "$file")

    if [[ -n "$peer_ula_map" ]]; then
      tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
      PEER_ULA_MAP="$peer_ula_map" awk '
        BEGIN {
          n = split(ENVIRON["PEER_ULA_MAP"], lines, "\n")
          for (i = 1; i <= n; i++) {
            eq = index(lines[i], "=")
            if (eq > 1) ula[substr(lines[i], 1, eq - 1)] = substr(lines[i], eq + 1)
          }
          cur_p = ""; cand = ""
        }
        /^### begin [A-Za-z0-9_-]+ ###[ \t]*$/ {
          cur_p = $0; sub(/^### begin /, "", cur_p); sub(/ ###[ \t]*$/, "", cur_p); cand = ""; print; next
        }
        /^#\[disabled\] ### begin [A-Za-z0-9_-]+ ###[ \t]*$/ {
          cur_p = $0; sub(/^#\[disabled\] ### begin /, "", cur_p); sub(/ ###[ \t]*$/, "", cur_p); cand = ""; print; next
        }
        /^### end / || /^#\[disabled\] ### end / { cur_p = ""; cand = ""; print; next }
        cur_p == "" && /^# [A-Za-z0-9_-]+[ \t]*$/ && !/^# \[DISABLED\] / {
          cand = $0; sub(/^# /, "", cand); gsub(/[ \t\r]+$/, "", cand); print; next
        }
        cur_p == "" && /^# \[DISABLED\] [A-Za-z0-9_-]+[ \t]*$/ {
          cand = $0; sub(/^# \[DISABLED\] /, "", cand); gsub(/[ \t\r]+$/, "", cand); print; next
        }
        /^(\[Peer\]|#\[disabled\] \[Peer\]|#DISABLED# \[Peer\])[ \t]*(#.*)?$/ {
          if (cand != "") { cur_p = cand; cand = "" }
          print; next
        }
        /^[ \t]*\[/ { cur_p = ""; cand = ""; print; next }
        /^[ \t]*$/ {
          if (cand != "") cand = ""
          print; next
        }
        cur_p != "" && (cur_p in ula) && /^((#\[disabled\] |#DISABLED# )?[ \t]*AllowedIPs[ \t]*=)/ {
          if (index($0, ":") == 0) {
            line = $0; prefix = ""; cmt = ""
            if (match(line, /^(#\[disabled\] |#DISABLED# )?[ \t]*AllowedIPs[ \t]*=[ \t]*/)) {
              prefix = substr(line, 1, RLENGTH)
              rest = substr(line, RLENGTH + 1)
            } else {
              print; next
            }
            if (match(rest, /[ \t]*#.*$/)) {
              cmt = substr(rest, RSTART)
              rest = substr(rest, 1, RSTART - 1)
            }
            gsub(/[ \t\r]+$/, "", rest)
            print prefix rest ", " ula[cur_p] cmt
            next
          }
        }
        { cand = ""; print }
      ' "$file" > "$tmp_conf"
      chmod 600 "$tmp_conf" 2>/dev/null || true
      mv -f "$tmp_conf" "$file"
    fi
  else
    if [[ "$cur_addr" == *:* ]]; then
      local v4_only="" tok
      local -a addrs=()
      IFS=',' read -ra addrs <<< "$cur_addr"
      for tok in "${addrs[@]}"; do
        tok="${tok#"${tok%%[![:space:]]*}"}"
        tok="${tok%"${tok##*[![:space:]]}"}"
        [[ -z "$tok" || "$tok" == *:* ]] && continue
        v4_only="${v4_only:+${v4_only}, }${tok}"
      done
      if [[ -n "$v4_only" ]]; then
        upsert_iface_key "$file" "Address" "$v4_only"
      fi
    fi
    if awk '
      /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { sec = "i"; next }
      /^((#\[disabled\] |#DISABLED# )?[ \t]*\[Peer\])[ \t]*(#.*)?$/ { sec = "p"; next }
      /^[ \t]*\[/ { sec = ""; next }
      sec == "i" && /^[ \t]*Post(Up|Down)[ \t]*=.*ip6tables.*icmp6-adm-prohibited/ { f = 1 }
      sec == "p" && /^((#\[disabled\] |#DISABLED# )?[ \t]*AllowedIPs[ \t]*=)/ && index($0, ":") > 0 { f = 1 }
      END { exit !f }
    ' "$file"; then
      tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
      awk '
        /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { sec = "i"; print; next }
        /^((#\[disabled\] |#DISABLED# )?[ \t]*\[Peer\])[ \t]*(#.*)?$/ { sec = "p"; print; next }
        /^[ \t]*\[/ { sec = ""; print; next }
        sec == "i" && /^[ \t]*Post(Up|Down)[ \t]*=.*ip6tables.*icmp6-adm-prohibited/ { next }
        sec == "p" && /^((#\[disabled\] |#DISABLED# )?[ \t]*AllowedIPs[ \t]*=)/ && index($0, ":") > 0 {
          line = $0; prefix = ""; cmt = ""
          if (match(line, /^(#\[disabled\] |#DISABLED# )?[ \t]*AllowedIPs[ \t]*=[ \t]*/)) {
            prefix = substr(line, 1, RLENGTH)
            rest = substr(line, RLENGTH + 1)
          } else {
            print; next
          }
          if (match(rest, /[ \t]*#.*$/)) {
            cmt = substr(rest, RSTART)
            rest = substr(rest, 1, RSTART - 1)
          }
          n = split(rest, arr, ",")
          out = ""
          for (i = 1; i <= n; i++) {
            t = arr[i]
            gsub(/^[ \t]+|[ \t\r]+$/, "", t)
            if (t == "" || index(t, ":") > 0) continue
            out = (out == "" ? t : out ", " t)
          }
          if (out != "") {
            print prefix out cmt
            next
          }
        }
        { print }
      ' "$file" > "$tmp_conf"
      chmod 600 "$tmp_conf" 2>/dev/null || true
      mv -f "$tmp_conf" "$file"
    fi
  fi
}

generate_obfs_params() {
  python3 - << 'PY'
import secrets

def gen_stun_i1() -> str:
    # RFC 5780 Section 7.6 PADDING (0x0026) with 4-byte aligned random length:
    # pad_len in {8, 12, 16, 20, 24, 28, 32} bytes -> total STUN packet 32..56 bytes
    pad_len = (secrets.randbelow(7) + 2) * 4
    msg_len = 4 + pad_len  # attribute header (4B) + padding value (pad_len B)
    hdr = b"\x00\x01" + msg_len.to_bytes(2, "big") + b"\x21\x12\xa4\x42"
    attr_hdr = b"\x00\x26" + pad_len.to_bytes(2, "big")
    return f"<b 0x{hdr.hex()}><r 12><b 0x{attr_hdr.hex()}><r {pad_len}>"

# Default initial boot profile: Pure AmneziaWG 2.0
# 4 completely non-overlapping 32-bit min-max ranges (> 4 and <= 4294967295)
bands = [
    (100000, 999999999),
    (1000000000, 1999999999),
    (2000000000, 2999999999),
    (3000000000, 4294967295),
]
h_ranges = []
for b_min, b_max in bands:
    span = b_max - b_min
    lo = b_min + secrets.randbelow(span // 2)
    width = secrets.randbelow(span // 2) + 1000
    hi = min(b_max, lo + width)
    if hi <= lo:
        hi = lo + 1
    h_ranges.append(f"{lo}-{hi}")

jc = secrets.randbelow(4) + 3          # 3..6
jmin = secrets.randbelow(41) + 10                        # 10..50
jmax = secrets.randbelow(120 - (jmin + 10) + 1) + jmin + 10  # (jmin+10)..120

while True:
    s1 = secrets.randbelow(101) + 15   # 15..115
    s2 = secrets.randbelow(101) + 15   # 15..115
    s3 = secrets.randbelow(50) + 15    # 15..64
    if len({148 + s1, 92 + s2, 64 + s3}) == 3:
        break
s4 = secrets.randbelow(21) + 12        # 12..32

print(f"Jc = {jc}")
print(f"Jmin = {jmin}")
print(f"Jmax = {jmax}")
print(f"S1 = {s1}")
print(f"S2 = {s2}")
print(f"S3 = {s3}")
print(f"S4 = {s4}")
print(f"H1 = {h_ranges[0]}")
print(f"H2 = {h_ranges[1]}")
print(f"H3 = {h_ranges[2]}")
print(f"H4 = {h_ranges[3]}")
print(f"I1 = {gen_stun_i1()}")
PY
}

upsert_setup_var() {
  local file="$1" key="$2" raw_val="$3"
  reject_symlinks "$file"
  local esc_val tmp_sv
  esc_val="$(escape_dq "$raw_val")"
  tmp_sv=$(mktemp "${DIR}/.setupVars.XXXXXX")
  KEY="$key" VAL="$esc_val" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; found = 0 }
    index($0, k "=") == 1 {
      print k "=\"" v "\""
      found = 1
      next
    }
    { print }
    END {
      if (!found) print k "=\"" v "\""
    }
  ' "$file" > "$tmp_sv"
  chown 0:0 "$tmp_sv" 2>/dev/null || true
  chmod 600 "$tmp_sv" 2>/dev/null || true
  mv -f "$tmp_sv" "$file"
}

read_setup_var() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  KEY="$key" awk '
    BEGIN { k = ENVIRON["KEY"] }
    index($0, k "=") == 1 {
      v = substr($0, length(k) + 2)
      sub(/\r$/, "", v)
      gsub(/^[ \t]+|[ \t]+$/, "", v)
      if ((substr(v, 1, 1) == "\"" && substr(v, length(v), 1) == "\"") || (substr(v, 1, 1) == "\x27" && substr(v, length(v), 1) == "\x27")) {
        v = substr(v, 2, length(v) - 2)
      }
      print v
      exit
    }
  ' "$file"
}

format_endpoint() {
  local h="$1" p="$2"
  if [[ "$h" == *:* ]]; then
    printf '[%s]:%s\n' "$h" "$p"
  else
    printf '%s:%s\n' "$h" "$p"
  fi
}

read_iface_key() {
  local file="$1" key="$2"
  KEY="$key" awk '
    BEGIN { k = ENVIRON["KEY"] }
    /^\[Interface\][ \t]*(#.*)?$/ { in_i=1; next }
    /^\[/ { in_i=0; next }
    in_i {
      line = $0
      sub(/[ \t]*#.*$/, "", line)
      if (line ~ "^[ \t]*" k "[ \t]*=") {
        sub("^[ \t]*" k "[ \t]*=[ \t]*", "", line)
        gsub(/[ \t\r]+$/, "", line)
        print line
        exit
      }
    }
  ' "$file"
}

upsert_iface_key() {
  local file="$1" key="$2" val="$3"
  reject_symlinks "$file"
  local tmp_conf
  tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
  KEY="$key" VAL="$val" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; in_i = 0; replaced = 0 }
    /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; print; next }
    /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ {
      if (in_i && !replaced) { print k " = " v; replaced = 1 }
      in_i = 0; print; next
    }
    in_i && $0 ~ "^[ \t]*" k "[ \t]*=" {
      if (!replaced) { print k " = " v; replaced = 1 }
      next
    }
    { print }
    END {
      if (in_i && !replaced) print k " = " v
    }
  ' "$file" > "$tmp_conf"
  chmod 600 "$tmp_conf" 2>/dev/null || true
  mv -f "$tmp_conf" "$file"
}

SYNC_NOTICES=()

emit_sync_notices() {
  local msg
  for msg in "${SYNC_NOTICES[@]}"; do
    log "$msg"
  done
}

extract_obfs_fingerprint() {
  local file="$1"
  awk '
    /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i=1; next }
    /^[ \t]*\[/ { in_i=0; next }
    in_i {
      line = $0
      sub(/[ \t]*#.*$/, "", line)
      if (line ~ /^[ \t]*(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey|RandomTrailers|ContentPaddingAddition|DisableCookies|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts)[ \t]*=/) {
        eq = index(line, "=")
        k = substr(line, 1, eq - 1)
        v = substr(line, eq + 1)
        gsub(/^[ \t]+|[ \t]+$/, "", k)
        sub(/^[ \t]+/, "", v)
        gsub(/[ \t\r]+$/, "", v)
        print k "=" v
      }
    }
  ' "$file" | LC_ALL=C sort
}

list_registered_peer_names() {
  local file="$1"
  awk '
    function flush_p() {
      if (in_p && name != "") print name
      in_p=0; name=""; cand=""
    }
    /^### begin [A-Za-z0-9_-]+ ###[ \t]*$/ {
      flush_p(); in_p=1; name=$0
      sub(/^### begin /, "", name); sub(/ ###[ \t]*$/, "", name); next
    }
    /^#\[disabled\] ### begin [A-Za-z0-9_-]+ ###[ \t]*$/ {
      flush_p(); in_p=1; name=$0
      sub(/^#\[disabled\] ### begin /, "", name); sub(/ ###[ \t]*$/, "", name); next
    }
    /^### end / || /^#\[disabled\] ### end / { flush_p(); next }
    !in_p && /^# [A-Za-z0-9_-]+[ \t]*$/ {
      cand=$0; sub(/^# /, "", cand); sub(/[ \t]*$/, "", cand); next
    }
    !in_p && /^# \[DISABLED\] [A-Za-z0-9_-]+[ \t]*$/ {
      cand=$0; sub(/^# \[DISABLED\] /, "", cand); sub(/[ \t]*$/, "", cand); next
    }
    !in_p && cand != "" && /^(\[Peer\]|#DISABLED# \[Peer\])[ \t]*$/ {
      in_p=1; name=cand; cand=""; next
    }
    !in_p && cand != "" { cand="" }
    END { flush_p() }
  ' "$file"
}

check_outdated_clients() {
  [[ -d "$CONFIGS_DIR" && -f "$CONF" && -f "$SETUP_VARS" ]] || return 0
  local cur_host cur_listen cur_ep_port cur_pub_port cur_ep="" cur_mtu cur_obfs
  cur_host="$(read_setup_var "$SETUP_VARS" "PIAWG_HOST")"
  cur_listen="$(read_iface_key "$CONF" "ListenPort")"
  cur_listen="${cur_listen:-443}"
  cur_ep_port="$(read_setup_var "$SETUP_VARS" "PIAWG_ENDPOINT_PORT")"
  cur_pub_port="${cur_ep_port:-$cur_listen}"
  if [[ -n "$cur_host" ]]; then
    cur_ep="$(format_endpoint "$cur_host" "$cur_pub_port")"
  fi
  cur_mtu="$(read_iface_key "$CONF" "MTU")"
  cur_obfs="$(extract_obfs_fingerprint "$CONF")"

  local outdated=0 bad_ep=0 bad_mtu=0 bad_obfs=0 v6_mismatch=0 pname cf c_ep c_mtu c_obfs is_bad
  while IFS= read -r pname; do
    [[ -n "$pname" ]] || continue
    [[ "${pname,,}" == "setupvars" || "${pname,,}" == "${IFACE,,}" ]] && continue
    if [[ -f "$CONFIGS_DIR/${pname}.conf" ]]; then
      cf="$CONFIGS_DIR/${pname}.conf"
    elif [[ -f "$DIR/${pname}.conf" && "$DIR/${pname}.conf" != "$SETUP_VARS" && "$DIR/${pname}.conf" != "$CONF" ]]; then
      cf="$DIR/${pname}.conf"
    else
      continue
    fi
    [[ ! -L "$cf" ]] || continue
    is_bad=0
    c_ep=$(awk '/^[ \t]*Endpoint[ \t]*=/{sub(/^[ \t]*Endpoint[ \t]*=[ \t]*/,""); sub(/[ \t]*#.*$/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$cf")
    c_mtu=$(awk '/^[ \t]*MTU[ \t]*=/{sub(/^[ \t]*MTU[ \t]*=[ \t]*/,""); sub(/[ \t]*#.*$/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$cf")
    c_obfs="$(extract_obfs_fingerprint "$cf")"
    if [[ -n "$cur_ep" && "$c_ep" != "$cur_ep" ]]; then
      bad_ep=1; is_bad=1
    fi
    if [[ -n "$cur_mtu" && "$c_mtu" != "$cur_mtu" ]]; then
      bad_mtu=1; is_bad=1
    fi
    if [[ "$c_obfs" != "$cur_obfs" ]]; then
      bad_obfs=1; is_bad=1
    fi
    (( is_bad == 1 )) && outdated=$((outdated + 1))
    if (( IPV6_BLOCK_ACTIVE == 0 )) && [[ -n "$(extract_client_conf_ula "$cf")" ]]; then
      v6_mismatch=$((v6_mismatch + 1))
    fi
  done < <(list_registered_peer_names "$CONF")

  if (( outdated > 0 )); then
    local -a reasons=()
    (( bad_ep == 1 )) && reasons+=("Endpoint")
    (( bad_mtu == 1 )) && reasons+=("MTU")
    (( bad_obfs == 1 )) && reasons+=("Obfuscation")
    local reason_str="" r
    for r in "${reasons[@]}"; do
      reason_str="${reason_str:+${reason_str}, }${r}"
    done
    SYNC_NOTICES+=("NOTICE: ${outdated} client config(s) outdated (${reason_str}) — run 'piawg -sync' to update.")
  fi
  if (( v6_mismatch > 0 )); then
    SYNC_NOTICES+=("WARNING: ${v6_mismatch} dual-stack client config(s) include IPv6 (::/0) while IPv6 leak protection is off — enable IPv6 leak protection or recreate IPv4-only profiles ('piawg -a <name> -ipv4').")
  fi
}

EFFECTIVE_SUBNET="$SUBNET"

sync_existing_server_conf() {
  local egress_dev cur_port cur_mtu cur_addr cur_sub tmp_conf
  cur_port="$(read_iface_key "$CONF" "ListenPort")"
  cur_mtu="$(read_iface_key "$CONF" "MTU")"
  cur_addr="$(read_iface_key "$CONF" "Address")"
  cur_sub="${cur_addr%%,*}"
  cur_sub="${cur_sub%%/*}"
  if [[ "$cur_sub" =~ ^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\.[0-9]{1,3}$ ]]; then
    cur_sub="${BASH_REMATCH[1]}"
  else
    cur_sub=""
  fi
  cur_sub="${cur_sub:-$SUBNET}"
  EFFECTIVE_SUBNET="$cur_sub"

  if [[ "$HAS_ENV_SUBNET" == "1" && -n "${PIAWG_SUBNET:-}" && "$SUBNET" != "$cur_sub" ]]; then
    if [[ "$SUBNET" == "10.8.1" ]]; then
      log "INFO: PIAWG_SUBNET (${SUBNET}.0/24, default) differs from existing ${CONF} (${cur_sub}.0/24); keeping ${cur_sub}.0/24 so existing peers stay reachable."
    else
      log "WARNING: PIAWG_SUBNET (${SUBNET}.0/24) differs from existing ${CONF} (${cur_sub}.0/24); keeping ${cur_sub}.0/24 so existing peers stay reachable."
    fi
  fi

  if [[ "$HAS_ENV_PORT" == "1" && -n "${PIAWG_PORT:-}" && "$PORT" != "$cur_port" ]]; then
    upsert_iface_key "$CONF" "ListenPort" "$PORT"
    log "Updated ListenPort in ${CONF}: ${cur_port:-unset} -> ${PORT}"
  fi

  if [[ "$HAS_ENV_MTU" == "1" && -n "${PIAWG_MTU:-}" && "$MTU" != "$cur_mtu" ]]; then
    upsert_iface_key "$CONF" "MTU" "$MTU"
    SYNC_NOTICES+=("Updated MTU in ${CONF}: ${cur_mtu:-unset} -> ${MTU}")
    cur_mtu="$MTU"
  fi

  local eff_mtu="${cur_mtu:-$MTU}"
  local eff_ipv6_block="$IPV6_BLOCK"
  if [[ "$HAS_ENV_IPV6_BLOCK" != "1" && -f "$SETUP_VARS" ]]; then
    local saved_v6
    saved_v6="$(read_setup_var "$SETUP_VARS" "PIAWG_IPV6_BLOCK")"
    if [[ -n "$saved_v6" ]]; then
      eff_ipv6_block="$(normalize_bool "$saved_v6")"
    fi
  fi
  probe_ipv6_block "$cur_sub" "$eff_mtu" "$eff_ipv6_block"
  sync_ipv6_block_conf "$CONF" "$cur_sub"

  egress_dev="$(detect_egress_dev)"
  local cur_v4_addr="${cur_addr%%,*}"
  cur_v4_addr="${cur_v4_addr//[[:space:]]/}"
  local cur_vpn_cidr
  cur_vpn_cidr="$(canonical_ipv4_cidr "$cur_v4_addr" 2>/dev/null || canonical_ipv4_cidr "$cur_sub")"

  local eff_lan_bypass="$LAN_BYPASS"
  if [[ "$HAS_ENV_LAN_BYPASS" != "1" ]]; then
    if [[ -f "$SETUP_VARS" ]] && grep -q '^PIAWG_LAN_BYPASS=' "$SETUP_VARS" 2>/dev/null; then
      eff_lan_bypass="$(read_setup_var "$SETUP_VARS" "PIAWG_LAN_BYPASS")"
    else
      eff_lan_bypass=$(awk '
        /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i=1; next }
        /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ { in_i=0; next }
        in_i && /^[ \t]*PostUp[ \t]*=.*-j[ \t]+RETURN/ {
          n = split($0, cmds, ";")
          out = ""
          for (c = 1; c <= n; c++) {
            if (cmds[c] ~ /-j[ \t]+RETURN/) {
              m = split(cmds[c], tok, /[ \t]+/)
              for (j = 1; j < m; j++) {
                if (tok[j] == "-d") {
                  out = (out == "" ? tok[j+1] : out "," tok[j+1])
                  break
                }
              }
            }
          }
          if (out != "") { print out; exit }
        }
      ' "$CONF")
    fi
  fi

  POST_UP_RULE=""
  POST_DOWN_RULE=""
  build_nat_rules "$cur_vpn_cidr" "$egress_dev" "$eff_lan_bypass"

  local cur_nat_postup cur_nat_postdown
  cur_nat_postup=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostUp[ \t]*=.*MASQUERADE/{sub(/^[ \t]*PostUp[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$CONF")
  cur_nat_postdown=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostDown[ \t]*=.*MASQUERADE/{sub(/^[ \t]*PostDown[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$CONF")

  if [[ -z "$cur_nat_postup" ]]; then
    tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
    NEW_UP="$POST_UP_RULE" NEW_DOWN="$POST_DOWN_RULE" awk '
      BEGIN { up = ENVIRON["NEW_UP"]; down = ENVIRON["NEW_DOWN"]; in_i = 0; inserted = 0 }
      /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; print; next }
      /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ {
        if (in_i && !inserted) {
          print "PostUp = " up
          print "PostDown = " down
          inserted = 1
        }
        in_i = 0; print; next
      }
      in_i && /^[ \t]*PostDown[ \t]*=.*MASQUERADE/ { next }
      { print }
      END {
        if (in_i && !inserted) {
          print "PostUp = " up
          print "PostDown = " down
        }
      }
    ' "$CONF" > "$tmp_conf"
    chmod 600 "$tmp_conf" 2>/dev/null || true
    mv -f "$tmp_conf" "$CONF"
    log "Inserted missing NAT / egress (${NAT_EGRESS_DESC:-$egress_dev}) rules into ${CONF}"
  elif [[ "$cur_nat_postup" != "$POST_UP_RULE" || "$cur_nat_postdown" != "$POST_DOWN_RULE" ]]; then
    if [[ "${PIAWG_ENTRYPOINT_INIT_ONLY:-0}" != "1" ]] && command -v iptables &>/dev/null; then
      local _nat_line
      while IFS= read -r _nat_line; do
        [[ -n "$_nat_line" ]] || continue
        local -a _del_args=()
        read -ra _del_args <<< "${_nat_line#-A POSTROUTING }"
        if (( ${#_del_args[@]} > 0 )); then
          iptables -w 5 -t nat -D POSTROUTING "${_del_args[@]}" 2>/dev/null || true
        fi
      done < <(iptables -w 5 -t nat -S POSTROUTING 2>/dev/null | awk -v cidr="$cur_vpn_cidr" '
        /^-A POSTROUTING / && / -j (MASQUERADE|RETURN)([ \t]|$)/ {
          m = split($0, t, /[ \t]+/)
          for (i = 1; i < m; i++) if (t[i] == "-s" && t[i+1] == cidr) { print; break }
        }
      ' || true)
    fi
    tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
    NEW_UP="$POST_UP_RULE" NEW_DOWN="$POST_DOWN_RULE" awk '
      BEGIN { up = ENVIRON["NEW_UP"]; down = ENVIRON["NEW_DOWN"]; in_i = 0; replaced = 0 }
      /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i=1; print; next }
      /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ { in_i=0; print; next }
      in_i && /^[ \t]*PostUp[ \t]*=.*MASQUERADE/ {
        if (!replaced) {
          print "PostUp = " up
          print "PostDown = " down
          replaced = 1
        }
        next
      }
      in_i && /^[ \t]*PostDown[ \t]*=.*MASQUERADE/ { next }
      { print }
    ' "$CONF" > "$tmp_conf"
    chmod 600 "$tmp_conf" 2>/dev/null || true
    mv -f "$tmp_conf" "$CONF"
    log "Updated NAT / egress (${NAT_EGRESS_DESC:-$egress_dev}) rules in ${CONF}"
  fi

  # Independently verify scoped bidirectional TCPMSS clamp rules; upgrade legacy/orphan lines cleanly
  local cur_mss_postup cur_mss_postdown
  cur_mss_postup=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostUp[ \t]*=.*--clamp-mss-to-pmtu/{sub(/^[ \t]*PostUp[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$CONF")
  cur_mss_postdown=$(awk '/^[ \t]*\[Interface\][ \t]*(#.*)?$/{i=1;next}/^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/{i=0} i && /^[ \t]*PostDown[ \t]*=.*--clamp-mss-to-pmtu/{sub(/^[ \t]*PostDown[ \t]*=[ \t]*/,""); gsub(/[ \t\r]+$/,""); print; exit}' "$CONF")

  if [[ -z "$cur_mss_postup" ]]; then
    tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
    NEW_UP="$TCPMSS_POST_UP_RULE" NEW_DOWN="$TCPMSS_POST_DOWN_RULE" awk '
      BEGIN {
        up = ENVIRON["NEW_UP"]
        down = ENVIRON["NEW_DOWN"]
        in_i = 0; inserted = 0
      }
      /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i = 1; print; next }
      /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ {
        if (in_i && !inserted) {
          print "PostUp = " up
          print "PostDown = " down
          inserted = 1
        }
        in_i = 0; print; next
      }
      in_i && /^[ \t]*PostDown[ \t]*=.*--clamp-mss-to-pmtu/ { next }
      { print }
      END {
        if (in_i && !inserted) {
          print "PostUp = " up
          print "PostDown = " down
        }
      }
    ' "$CONF" > "$tmp_conf"
    chmod 600 "$tmp_conf" 2>/dev/null || true
    mv -f "$tmp_conf" "$CONF"
    log "Inserted missing TCPMSS clamp rules into ${CONF}"
  elif [[ "$cur_mss_postup" != "$TCPMSS_POST_UP_RULE" || "$cur_mss_postdown" != "$TCPMSS_POST_DOWN_RULE" ]]; then
    tmp_conf=$(mktemp "${DIR}/.${IFACE}.conf.XXXXXX")
    NEW_UP="$TCPMSS_POST_UP_RULE" NEW_DOWN="$TCPMSS_POST_DOWN_RULE" awk '
      BEGIN { up = ENVIRON["NEW_UP"]; down = ENVIRON["NEW_DOWN"]; in_i = 0; replaced = 0 }
      /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i=1; print; next }
      /^[ \t]*(\[|### begin |#\[disabled\] ### begin |# \[DISABLED\] )/ { in_i=0; print; next }
      in_i && /^[ \t]*PostUp[ \t]*=.*--clamp-mss-to-pmtu/ {
        if (!replaced) {
          print "PostUp = " up
          print "PostDown = " down
          replaced = 1
        }
        next
      }
      in_i && /^[ \t]*PostDown[ \t]*=.*--clamp-mss-to-pmtu/ { next }
      { print }
    ' "$CONF" > "$tmp_conf"
    chmod 600 "$tmp_conf" 2>/dev/null || true
    mv -f "$tmp_conf" "$CONF"
    log "Updated TCPMSS clamp rules in ${CONF}"
  fi
}

sync_existing_setup_vars() {
  local eff_sub="${1:-$EFFECTIVE_SUBNET}"
  upsert_setup_var "$SETUP_VARS" "PIAWG_IFACE" "$IFACE"
  upsert_setup_var "$SETUP_VARS" "PIAWG_SUBNET" "$eff_sub"
  if [[ "$HAS_ENV_HOST" == "1" && -n "$HOST" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_HOST" "$HOST"; fi
  if [[ "$HAS_ENV_PORT" == "1" && -n "${PIAWG_PORT:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_PORT" "$PORT"; fi
  if [[ "$HAS_ENV_ENDPOINT_PORT" == "1" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_ENDPOINT_PORT" "$ENDPOINT_PORT"; fi
  if [[ "$HAS_ENV_DNS1" == "1" && -n "${PIAWG_DNS1:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_DNS1" "$DNS1"; fi
  if [[ "$HAS_ENV_DNS2" == "1" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_DNS2" "$DNS2"; fi
  if [[ "$HAS_ENV_MTU" == "1" && -n "${PIAWG_MTU:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_MTU" "$MTU"; fi
  if [[ "$HAS_ENV_ALLOWED_IPS" == "1" && -n "${PIAWG_ALLOWED_IPS:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_ALLOWED_IPS" "$ALLOWED_IPS"; fi
  if [[ "$HAS_ENV_KEEPALIVE" == "1" && -n "${PIAWG_KEEPALIVE:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_KEEPALIVE" "$KEEPALIVE"; fi
  if [[ "$HAS_ENV_USE_PSK" == "1" && -n "${PIAWG_USE_PSK:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_USE_PSK" "$USE_PSK"; fi
  if [[ "$HAS_ENV_IPV6_BLOCK" == "1" && -n "${PIAWG_IPV6_BLOCK:-}" ]]; then upsert_setup_var "$SETUP_VARS" "PIAWG_IPV6_BLOCK" "$IPV6_BLOCK"; fi
  if [[ "$HAS_ENV_LAN_BYPASS" == "1" ]]; then
    upsert_setup_var "$SETUP_VARS" "PIAWG_LAN_BYPASS" "$LAN_BYPASS"
  elif ! grep -q '^PIAWG_LAN_BYPASS=' "$SETUP_VARS" 2>/dev/null; then
    local existing_bypass=""
    if [[ -f "$CONF" ]]; then
      existing_bypass=$(awk '
        /^[ \t]*\[Interface\][ \t]*(#.*)?$/ { in_i=1; next }
        /^[ \t]*\[/ { in_i=0; next }
        in_i && /^[ \t]*PostUp[ \t]*=.*-j[ \t]+RETURN/ {
          n = split($0, cmds, ";")
          out = ""
          for (c = 1; c <= n; c++) {
            if (cmds[c] ~ /-j[ \t]+RETURN/) {
              m = split(cmds[c], tok, /[ \t]+/)
              for (j = 1; j < m; j++) {
                if (tok[j] == "-d") {
                  out = (out == "" ? tok[j+1] : out "," tok[j+1])
                  break
                }
              }
            }
          }
          if (out != "") { print out; exit }
        }
      ' "$CONF")
    fi
    upsert_setup_var "$SETUP_VARS" "PIAWG_LAN_BYPASS" "$existing_bypass"
  fi
  upsert_setup_var "$SETUP_VARS" "PIAWG_DIR" "$DIR"
  upsert_setup_var "$SETUP_VARS" "PIAWG_BACKUP_DIR" "$BACKUP_DIR"
  if [[ -f /etc/piawg-docker ]]; then
    upsert_setup_var "$SETUP_VARS" "PIAWG_EXPORT_USER" ""
    upsert_setup_var "$SETUP_VARS" "PIAWG_EXPORT_DIR" ""
  else
    local exp_user
    exp_user=$(awk -F'=' '/^PIAWG_EXPORT_USER=/{v=substr($0,19); gsub(/^["'\'' \t]+|["'\'' \t\r]+$/,"",v); print v; exit}' "$SETUP_VARS" 2>/dev/null || true)
    if [[ -n "$exp_user" ]] && ! id "$exp_user" &>/dev/null; then
      upsert_setup_var "$SETUP_VARS" "PIAWG_EXPORT_USER" ""
      upsert_setup_var "$SETUP_VARS" "PIAWG_EXPORT_DIR" ""
    fi
  fi
  local cur_net_mode
  cur_net_mode="$(detect_net_mode)"
  if [[ "$cur_net_mode" != "unknown" ]]; then
    upsert_setup_var "$SETUP_VARS" "PIAWG_NET_MODE" "$cur_net_mode"
  fi
  chown 0:0 "$SETUP_VARS" 2>/dev/null || true
  chmod 600 "$SETUP_VARS" 2>/dev/null || true
}

_count_iptables_rules() {
  local bin="$1" tbl out count=0 n
  command -v "$bin" &>/dev/null || { printf '0\n'; return 0; }
  for tbl in filter nat; do
    out=$("$bin" -w 5 -t "$tbl" -S 2>/dev/null) || continue
    n=$(printf '%s\n' "$out" | awk '!/^-P / && NF { c++ } END { print c+0 }')
    count=$((count + n))
  done
  printf '%d\n' "$count"
}

_detect_iptables_family() {
  local base="$1" proc_file="$2"
  local nft_bin="${base}-nft" leg_bin="${base}-legacy"
  local has_nft=0 has_leg=0 proc_tables=""
  command -v "$nft_bin" &>/dev/null && has_nft=1
  command -v "$leg_bin" &>/dev/null && has_leg=1

  if [[ -r "$proc_file" ]]; then
    proc_tables=$(tr -d '[:space:]' < "$proc_file" 2>/dev/null || true)
  fi

  if [[ -z "$proc_tables" ]]; then
    if (( has_nft == 1 )) && "$nft_bin" -w 5 -t filter -L -n >/dev/null 2>&1; then
      printf 'nft\n'
      return 0
    elif (( has_leg == 1 )) && "$leg_bin" -w 5 -t filter -L -n >/dev/null 2>&1; then
      printf 'legacy\n'
      return 0
    fi
    printf 'unavailable\n'
    return 0
  fi

  local nft_du=0 leg_du=0
  if (( has_nft == 1 )) && "$nft_bin" -w 5 -t filter -nL DOCKER-USER >/dev/null 2>&1; then
    nft_du=1
  fi
  if (( has_leg == 1 )) && "$leg_bin" -w 5 -t filter -nL DOCKER-USER >/dev/null 2>&1; then
    leg_du=1
  fi
  if (( nft_du == 1 && leg_du == 0 )); then
    printf 'nft\n'
    return 0
  elif (( leg_du == 1 && nft_du == 0 )); then
    printf 'legacy\n'
    return 0
  fi

  local nft_cnt leg_cnt
  nft_cnt=$(_count_iptables_rules "$nft_bin")
  leg_cnt=$(_count_iptables_rules "$leg_bin")
  if (( nft_cnt > 0 && leg_cnt == 0 )); then
    printf 'nft\n'
    return 0
  elif (( leg_cnt > 0 && nft_cnt == 0 )); then
    printf 'legacy\n'
    return 0
  fi

  if (( has_nft == 1 )) && "$nft_bin" -w 5 -t filter -L -n >/dev/null 2>&1; then
    printf 'nft\n'
    return 0
  elif (( has_leg == 1 )) && "$leg_bin" -w 5 -t filter -L -n >/dev/null 2>&1; then
    printf 'legacy\n'
    return 0
  fi
  printf 'unavailable\n'
}

_apply_iptables_family() {
  local base="$1" backend="$2"
  [[ "$backend" == "nft" || "$backend" == "legacy" ]] || return 0
  local target="/usr/sbin/${base}-${backend}" cur_alt=""
  cur_alt=$(readlink "/etc/alternatives/${base}" 2>/dev/null || true)
  if [[ "$cur_alt" != "$target" ]]; then
    if ! update-alternatives --set "$base" "$target" >/dev/null 2>&1; then
      log "[WARN] Failed to set ${base} backend to ${backend} via update-alternatives."
    fi
  fi
}

configure_iptables_backend() {
  local v4_backend v6_backend
  v4_backend=$(_detect_iptables_family "iptables" "/proc/net/ip_tables_names")
  v6_backend=$(_detect_iptables_family "ip6tables" "/proc/net/ip6_tables_names")
  _apply_iptables_family "iptables" "$v4_backend"
  _apply_iptables_family "ip6tables" "$v6_backend"
  log "iptables: ${v4_backend}, ip6tables: ${v6_backend}"
}

init_if_needed() {
  reject_symlinks "$DIR" "$KEYS_DIR" "$CONFIGS_DIR" "$BACKUP_DIR" "$CONF" "$SETUP_VARS" "$LAN_CONF" "$KEYS_DIR/server_priv" "$KEYS_DIR/server_pub"
  mkdir -p "$DIR" "$KEYS_DIR" "$CONFIGS_DIR" "$BACKUP_DIR"
  chown 0:0 "$DIR" "$KEYS_DIR" "$CONFIGS_DIR" "$BACKUP_DIR" 2>/dev/null || true
  chmod 700 "$DIR" "$KEYS_DIR" "$CONFIGS_DIR" "$BACKUP_DIR" 2>/dev/null || true

  local had_server_conf=0
  [[ -f "$CONF" ]] && had_server_conf=1

  # Snapshot existing effective external Endpoint before syncing so we can warn if it changed
  local had_existing=0 old_host="" old_listen_port="" old_ep_port="" old_pub_port="" old_endpoint=""
  if [[ -f "$CONF" && -f "$SETUP_VARS" ]]; then
    had_existing=1
    old_host="$(read_setup_var "$SETUP_VARS" "PIAWG_HOST")"
    old_listen_port="$(read_iface_key "$CONF" "ListenPort")"
    old_listen_port="${old_listen_port:-$(read_setup_var "$SETUP_VARS" "PIAWG_PORT")}"
    old_listen_port="${old_listen_port:-443}"
    old_ep_port="$(read_setup_var "$SETUP_VARS" "PIAWG_ENDPOINT_PORT")"
    old_pub_port="${old_ep_port:-$old_listen_port}"
    if [[ -n "$old_host" ]]; then
      old_endpoint="$(format_endpoint "$old_host" "$old_pub_port")"
    fi
  fi

  # 1. Server keys
  if [[ ! -f "$KEYS_DIR/server_priv" || ! -f "$KEYS_DIR/server_pub" ]]; then
    local existing_priv=""
    if [[ -f "$CONF" ]]; then
      existing_priv="$(read_iface_key "$CONF" "PrivateKey")"
    fi
    if [[ -z "$existing_priv" && -f "$KEYS_DIR/server_priv" ]]; then
      existing_priv="$(tr -d '[:space:]' < "$KEYS_DIR/server_priv")"
    fi
    if [[ -n "$existing_priv" ]]; then
      log "Reconstructing missing server key file(s) from existing configuration..."
      (
        umask 077
        local pub
        pub=$(printf '%s\n' "$existing_priv" | "$REAL_AWG" pubkey)
        printf '%s\n' "$existing_priv" > "$KEYS_DIR/server_priv"
        printf '%s\n' "$pub" > "$KEYS_DIR/server_pub"
      )
    else
      log "Generating server keypair..."
      (
        umask 077
        local priv pub
        priv=$("$REAL_AWG" genkey)
        pub=$(printf '%s\n' "$priv" | "$REAL_AWG" pubkey)
        printf '%s\n' "$priv" > "$KEYS_DIR/server_priv"
        printf '%s\n' "$pub" > "$KEYS_DIR/server_pub"
      )
    fi
    chown 0:0 "$KEYS_DIR/server_priv" "$KEYS_DIR/server_pub" 2>/dev/null || true
    chmod 600 "$KEYS_DIR/server_priv" "$KEYS_DIR/server_pub" 2>/dev/null || true
  fi

  # 2. Server awg0.conf
  if [[ ! -f "$CONF" ]]; then
    log "Initializing ${CONF}..."
    local srv_priv egress_dev obfs_block
    srv_priv=$(cat "$KEYS_DIR/server_priv")
    egress_dev="$(detect_egress_dev)"
    obfs_block=$(generate_obfs_params)
    POST_UP_RULE=""
    POST_DOWN_RULE=""
    build_nat_rules "$SUBNET" "$egress_dev" "$LAN_BYPASS"
    probe_ipv6_block "$SUBNET" "$MTU" "$IPV6_BLOCK"
    local srv_addr="${SUBNET}.1/24"
    if (( IPV6_BLOCK_ACTIVE == 1 )); then
      srv_addr="${srv_addr}, ${IPV6_ULA_PREFIX}::1/64"
    fi

    (
      umask 077
      cat << EOF > "$CONF"
[Interface]
Address = ${srv_addr}
ListenPort = ${PORT}
MTU = ${MTU}
PrivateKey = ${srv_priv}
${obfs_block}

PostUp = ${POST_UP_RULE}
PostDown = ${POST_DOWN_RULE}
PostUp = ${TCPMSS_POST_UP_RULE}
PostDown = ${TCPMSS_POST_DOWN_RULE}
EOF
      if (( IPV6_BLOCK_ACTIVE == 1 )); then
        cat << EOF >> "$CONF"
PostUp = ${IPV6_POST_UP_RULE}
PostDown = ${IPV6_POST_DOWN_RULE}
EOF
      fi
    )
    chown 0:0 "$CONF" 2>/dev/null || true
    chmod 600 "$CONF" 2>/dev/null || true
    log "Created ${CONF} (egress=${NAT_EGRESS_DESC:-$egress_dev}, port=${PORT}/udp, subnet=${SUBNET}.0/24, mtu=${MTU})"
  else
    sync_existing_server_conf
  fi

  # 3. setupVars.conf
  if [[ ! -f "$SETUP_VARS" ]]; then
    log "Initializing ${SETUP_VARS}..."
    (
      umask 077
      cat << EOF > "$SETUP_VARS"
# PiAWG Configuration (auto-generated by Docker entrypoint)
PIAWG_IFACE="$(escape_dq "$IFACE")"
PIAWG_DIR="$(escape_dq "$DIR")"
PIAWG_HOST="$(escape_dq "$HOST")"
PIAWG_PORT="$(escape_dq "$PORT")"
PIAWG_ENDPOINT_PORT="$(escape_dq "$ENDPOINT_PORT")"
PIAWG_DNS1="$(escape_dq "$DNS1")"
PIAWG_DNS2="$(escape_dq "$DNS2")"
PIAWG_SUBNET="$(escape_dq "$EFFECTIVE_SUBNET")"
PIAWG_MTU="$(escape_dq "$MTU")"
PIAWG_ALLOWED_IPS="$(escape_dq "$ALLOWED_IPS")"
PIAWG_KEEPALIVE="$(escape_dq "$KEEPALIVE")"
PIAWG_USE_PSK="$(escape_dq "$USE_PSK")"
PIAWG_IPV6_BLOCK="$(escape_dq "$IPV6_BLOCK")"
PIAWG_LAN_BYPASS="$(escape_dq "$LAN_BYPASS")"
PIAWG_BACKUP_DIR="$(escape_dq "$BACKUP_DIR")"
PIAWG_NET_MODE="$(escape_dq "$(detect_net_mode)")"
PIAWG_EXPORT_DIR=""
PIAWG_EXPORT_USER=""
EOF
    )
    chown 0:0 "$SETUP_VARS" 2>/dev/null || true
    chmod 600 "$SETUP_VARS" 2>/dev/null || true
    if [[ -z "$HOST" ]]; then
      log "WARNING: PIAWG_HOST is empty! Set PIAWG_HOST in container environment or edit ${SETUP_VARS} before running 'piawg -a'."
    fi
  else
    sync_existing_setup_vars "$EFFECTIVE_SUBNET"
  fi

  # 4. lan-access.conf (Zero Trust LAN isolation single source of truth)
  if [[ ! -f "$LAN_CONF" ]]; then
    if (( had_server_conf == 0 )); then
      (
        umask 077
        printf 'default=deny\n' > "$LAN_CONF"
      )
      chown 0:0 "$LAN_CONF" 2>/dev/null || true
      chmod 600 "$LAN_CONF" 2>/dev/null || true
      log "Initialized ${LAN_CONF} (default=deny, Zero Trust LAN isolation enabled)"
    else
      (
        umask 077
        printf 'default=allow\n' > "$LAN_CONF"
      )
      chown 0:0 "$LAN_CONF" 2>/dev/null || true
      chmod 600 "$LAN_CONF" 2>/dev/null || true
      log "Initialized ${LAN_CONF} (default=allow, transition mode for existing server config)"
      SYNC_NOTICES+=("NOTICE: Upgraded from v1.x — LAN isolation is paused (default=allow) to prevent lockout. Run 'piawg -lan -full <client>' then 'piawg -lan -default deny' to enable Zero Trust.")
    fi
  else
    chown 0:0 "$LAN_CONF" 2>/dev/null || true
    chmod 600 "$LAN_CONF" 2>/dev/null || true
    if awk '
      BEGIN { ans = 1 }
      /^[ \t]*(#|$)/ { next }
      /^default=/ {
        v = tolower(substr($0, 9))
        gsub(/^[ \t]+|[ \t\r]+$/, "", v)
        ans = (v == "allow" ? 0 : 1)
        exit ans
      }
      { ans = 1; exit 1 }
      END { exit ans }
    ' "$LAN_CONF"; then
      SYNC_NOTICES+=("NOTICE: LAN isolation is paused (default=allow in ${LAN_CONF}) — run 'piawg -lan -full <client>' then 'piawg -lan -default deny' to enable Zero Trust.")
    fi
  fi

  if (( had_existing == 1 )) && [[ -n "$old_endpoint" ]]; then
    local new_host new_listen_port new_ep_port new_pub_port new_endpoint=""
    new_host="$(read_setup_var "$SETUP_VARS" "PIAWG_HOST")"
    new_listen_port="$(read_iface_key "$CONF" "ListenPort")"
    new_listen_port="${new_listen_port:-443}"
    new_ep_port="$(read_setup_var "$SETUP_VARS" "PIAWG_ENDPOINT_PORT")"
    new_pub_port="${new_ep_port:-$new_listen_port}"
    if [[ -n "$new_host" ]]; then
      new_endpoint="$(format_endpoint "$new_host" "$new_pub_port")"
      if [[ "$new_endpoint" != "$old_endpoint" ]]; then
        SYNC_NOTICES+=("Updated Client Endpoint: ${old_endpoint} -> ${new_endpoint}")
      fi
    fi
  fi
}

run_awg_quick_up() {
  # When LOG_LEVEL is set for verbose amneziawg-go debugging, stream directly without capturing.
  if [[ -n "${LOG_LEVEL:-}" ]]; then
    "$AWG_QUICK" up "$IFACE"
    return $?
  fi

  local up_log rc=0
  up_log=$(mktemp "${TMPDIR:-/tmp}/piawg-up.XXXXXX")
  "$AWG_QUICK" up "$IFACE" >"$up_log" 2>&1 || rc=$?

  # Filter expected userspace-fallback boilerplate on hosts without amneziawg kmod
  # (using byte-safe index() for full mawk/gawk compatibility), while preserving all real errors.
  awk -v iface="$IFACE" '
    $0 == "[#] ip link add " iface " type amneziawg" { next }
    $0 == "Error: Unknown device type." { next }
    index($0, "[!] Missing WireGuard (Amnezia VPN) kernel module.") == 1 { next }
    index($0, "┌───") == 1 { in_box = 1; next }
    in_box && index($0, "└───") == 1 { in_box = 0; next }
    in_box { next }
    { print }
  ' "$up_log"
  rm -f "$up_log"
  return "$rc"
}

# Allow unit testing init, iptables fallback & startup log filter without a live TUN interface
if [[ "${PIAWG_ENTRYPOINT_INIT_ONLY:-0}" == "1" ]]; then
  if [[ "${PIAWG_TEST_IPTABLES_FALLBACK:-0}" == "1" ]]; then
    configure_iptables_backend
  fi
  init_if_needed
  check_outdated_clients
  if [[ "${PIAWG_TEST_UP_FILTER:-0}" == "1" ]]; then
    run_awg_quick_up
  fi
  if [[ "${PIAWG_TEST_IPVLAN_SCRUBBER:-0}" == "1" ]]; then
    setup_ipvlan_ct_scrubber
    if [[ "${PIAWG_TEST_IPVLAN_TEARDOWN:-0}" == "1" ]]; then
      teardown_ipvlan_ct_scrubber
    fi
  fi
  if [[ "${PIAWG_TEST_LAN_FIREWALL:-0}" == "1" && -x "$PIAWG_CLI_BIN" ]]; then
    PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_DIR="$DIR" PIAWG_IFACE="$IFACE" PIAWG_CONF="$CONF" PIAWG_SETUP_VARS="$SETUP_VARS" \
      "$PIAWG_CLI_BIN" --internal-lan-apply
    if [[ "${PIAWG_TEST_LAN_TEARDOWN:-0}" == "1" ]]; then
      PIAWG_NO_SUDO=1 PIAWG_SKIP_SYNC=0 PIAWG_DIR="$DIR" PIAWG_IFACE="$IFACE" PIAWG_CONF="$CONF" PIAWG_SETUP_VARS="$SETUP_VARS" \
        "$PIAWG_CLI_BIN" --internal-lan-teardown
    fi
  fi
  emit_sync_notices
  exit 0
fi

# Verify TUN device availability
if [[ ! -c /dev/net/tun ]]; then
  log "ERROR: /dev/net/tun is missing. Pass '--device /dev/net/tun' and '--cap-add NET_ADMIN' to Docker."
  exit 1
fi

# Enable IPv4 forwarding if container has permission
if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)" != "1" ]]; then
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || \
    log "WARNING: Could not set net.ipv4.ip_forward=1 (set sysctl net.ipv4.ip_forward=1 in Docker config)."
fi

configure_iptables_backend
init_if_needed
check_outdated_clients

SLEEP_PID=""
COLLECTOR_PID=""
PIAWG_STAT_BIN="${PIAWG_STAT_BIN:-/usr/local/bin/piawg-stat}"

start_traffic_collector() {
  if [[ -x "$PIAWG_STAT_BIN" ]]; then
    "$PIAWG_STAT_BIN" --daemon --dir "$DIR" --iface "$IFACE" --conf "$CONF" --awg "$REAL_AWG" &
    COLLECTOR_PID=$!
  fi
}

apply_startup_lan_firewall() {
  if [[ -x "$PIAWG_CLI_BIN" ]]; then
    PIAWG_DIR="$DIR" PIAWG_IFACE="$IFACE" PIAWG_CONF="$CONF" PIAWG_SETUP_VARS="$SETUP_VARS" \
      "$PIAWG_CLI_BIN" --internal-lan-apply
  fi
}

teardown_startup_lan_firewall() {
  if [[ -x "$PIAWG_CLI_BIN" ]]; then
    PIAWG_DIR="$DIR" PIAWG_IFACE="$IFACE" PIAWG_CONF="$CONF" PIAWG_SETUP_VARS="$SETUP_VARS" \
      "$PIAWG_CLI_BIN" --internal-lan-teardown || true
  fi
}

cleanup() {
  log "Stopping ${IFACE}..."
  if [[ -n "$SLEEP_PID" ]]; then
    kill "$SLEEP_PID" 2>/dev/null || true
  fi
  if [[ -n "$COLLECTOR_PID" ]]; then
    kill "$COLLECTOR_PID" 2>/dev/null || true
    wait "$COLLECTOR_PID" 2>/dev/null || true
    COLLECTOR_PID=""
  fi
  "$AWG_QUICK" down "$IFACE" || true
  teardown_startup_lan_firewall
  teardown_ipvlan_ct_scrubber
  exit 0
}
trap cleanup SIGTERM SIGINT

# Pre-populate PIAWG_LAN_<iface> before bringing up TUN interface for zero fail-open startup gap
apply_startup_lan_firewall

# Bring up AmneziaWG interface
log "Starting AmneziaWG interface ${IFACE} (userspace: amneziawg-go)..."
run_awg_quick_up
setup_ipvlan_ct_scrubber
# Ensure PIAWG_LAN_<iface> jump hooks remain positioned ahead of PostUp FORWARD rules
apply_startup_lan_firewall
start_traffic_collector
log "PiAWG is ready! Run 'docker exec -it piawg piawg -a' to create clients or 'piawg -d' for diagnostics."
emit_sync_notices

# Monitor interface & amneziawg-go process
if [[ -d /run && -w /run ]]; then
  _DEFAULT_RELOAD_LOCK="/run/piawg.reloading"
else
  _DEFAULT_RELOAD_LOCK="${DIR}/.piawg.reloading"
fi
RELOAD_LOCK="${PIAWG_RELOAD_LOCK:-$_DEFAULT_RELOAD_LOCK}"
is_reload_lock_active() {
  [[ -f "$RELOAD_LOCK" && ! -L "$RELOAD_LOCK" ]] || return 1
  local rl_pid
  rl_pid=$(cat "$RELOAD_LOCK" 2>/dev/null || true)
  if [[ -z "$rl_pid" || ( "$rl_pid" =~ ^[0-9]+$ && -d "/proc/${rl_pid}" ) ]]; then
    return 0
  fi
  rm -f "$RELOAD_LOCK" 2>/dev/null || true
  return 1
}

while true; do
  if ! ip link show "$IFACE" &>/dev/null; then
    if is_reload_lock_active; then
      sleep 2 &
      SLEEP_PID=$!
      wait "$SLEEP_PID" || true
      SLEEP_PID=""
      continue
    fi
    # Grace re-check after 2s to guard against TOCTOU around reload lock creation/removal
    sleep 2 &
    SLEEP_PID=$!
    wait "$SLEEP_PID" || true
    SLEEP_PID=""
    if is_reload_lock_active || ip link show "$IFACE" &>/dev/null; then
      continue
    fi
    log "ERROR: Interface ${IFACE} disappeared. Exiting so Docker can restart."
    exit 1
  fi
  if [[ -n "$COLLECTOR_PID" ]] && ! kill -0 "$COLLECTOR_PID" 2>/dev/null; then
    if ! is_reload_lock_active; then
      wait "$COLLECTOR_PID" 2>/dev/null || true
      start_traffic_collector
    fi
  fi
  sleep 10 &
  SLEEP_PID=$!
  wait "$SLEEP_PID" || true
  SLEEP_PID=""
done
