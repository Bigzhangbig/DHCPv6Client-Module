#!/system/bin/sh

# Shared helpers for DHCPv6 module scripts

scripts_dir="${scripts_dir:-$(dirname "$(realpath "$0")")}"
# shellcheck source=dhcpv6/scripts/dhcpv6.config
. "$scripts_dir/dhcpv6.config"

# Defaults for configs preserved from older module versions
odhcp6c_bin="${odhcp6c_bin:-$dhcpv6_data/bin/odhcp6c}"
odhcp6c_script="${odhcp6c_script:-$dhcpv6_data/scripts/odhcp6c.script}"
dhcp6c_shim="${dhcp6c_shim:-$dhcpv6_data/bin/libdhcp6c_shim.so}"
run_dir="${run_dir:-$dhcpv6_data/run}"
pid_file="${pid_file:-$run_dir/odhcp6c.pid}"
ia_na_mode="${ia_na_mode:-force}"
extra_args="${extra_args:--f -m 0}"
ip_bin="${ip_bin:-/system/bin/ip}"
[ -x "$ip_bin" ] || ip_bin=ip
target_ssids="${target_ssids-BIT-Mobile|BIT-Web}"
ssid_wait_sec="${ssid_wait_sec:-5}"
manage_default_route="${manage_default_route:-1}"
route_metric="${route_metric:-1024}"
fallback_server_as_gw="${fallback_server_as_gw:-1}"
# Refuse reserved/other Android network tables even if config was mistyped.
case "$wifi_interface" in wlan[0-9]*) ;; *) exit 1 ;; esac
case "${wifi_interface#wlan}" in ''|*[!0-9]*) exit 1 ;; esac
max_log_size="${max_log_size:-1048576}"

get_module_dir() {
  if [ -n "$(magisk -v 2>/dev/null | grep lite)" ]; then
    echo "/data/adb/lite_modules/dhcpv6"
  else
    echo "/data/adb/modules/dhcpv6"
  fi
}

ensure_root() {
  if [ "$(id -u)" != "0" ]; then
    if command -v su >/dev/null 2>&1; then
      # Only accept internal entry flags before ever invoking a root shell.
      case "$0" in *[!A-Za-z0-9_./-]*) return 1 ;; esac
      case "$#:${1-}" in
        0:) exec su -c "sh '$0'" ;;
        1:--if-needed|1:--if-ineligible) exec su -c "sh '$0' '$1'" ;;
        *) return 1 ;;
      esac
    fi
    echo "Error: root privileges required" >&2
    exit 1
  fi
}

log_msg() {
  mkdir -p "$run_dir"
  echo "$(date '+%Y-%m-%d %H:%M:%S') [$1] $2" >> "$log_file"
}

log_info() {
  log_msg "Info" "$1"
}

log_error() {
  log_msg "Error" "$1"
}

rotate_log() (
  if [ -f "$log_file" ]; then
    size=$(stat -c%s "$log_file" 2>/dev/null || wc -c < "$log_file" 2>/dev/null || echo 0)
    if [ "$size" -gt "$max_log_size" ] 2>/dev/null; then
      mv -f "$log_file" "${log_file}.old"
      log_info "Log rotated"
    fi
  fi
)

is_wifi_connected() {
  if [ -r "/sys/class/net/$wifi_interface/carrier" ]; then
    [ "$(cat "/sys/class/net/$wifi_interface/carrier" 2>/dev/null)" = 1 ]
  else
    [ "$(cat "/sys/class/net/$wifi_interface/operstate" 2>/dev/null)" = up ]
  fi
}

get_wifi_ssid() {
  cmd wifi status 2>/dev/null | awk '
    /^ *Wifi is connected to "/ {s=$0; sub(/^ *Wifi is connected to "/,"",s); sub(/"[[:space:]]*$/,"",s); if(s!="" && s!="<unknown ssid>") first=s}
    /WifiInfo: SSID: "/ {s=$0; sub(/^.*WifiInfo: SSID: "/,"",s); sub(/", BSSID:.*$/,"",s); if(s!="" && s!="<unknown ssid>") second=s}
    END {if(first!="") print first; else if(second!="") print second}'
}

get_wifi_ssid_wait() (
  case "$ssid_wait_sec" in *[!0-9]*|'') ticks=10 ;; *) ticks=$((ssid_wait_sec * 2)) ;; esac
  while is_wifi_connected; do
    ssid=$(get_wifi_ssid)
    if [ -n "$ssid" ]; then printf '%s\n' "$ssid"; return; fi
    [ "$ticks" -gt 0 ] || break
    sleep 0.5
    ticks=$((ticks - 1))
  done
  return 1
)

is_target_ssid() (
  [ -n "$target_ssids" ] || return 0
  [ -n "$1" ] || return 1
  rest=$target_ssids
  # mksh treats an unescaped pipe as an alternative in parameter patterns.
  while :; do
    [ "${rest%%\|*}" != "$1" ] || return 0
    case "$rest" in *'|'*) rest=${rest#*\|} ;; *) return 1 ;; esac
  done
)

get_wifi_session_key() (
  ssid=${1-$(get_wifi_ssid)}
  mac=$(cat "/sys/class/net/$wifi_interface/address" 2>/dev/null)
  ll6=$("$ip_bin" -6 -o addr show dev "$wifi_interface" scope link 2>/dev/null |
    awk '!/(^|[[:space:]])(tentative|dadfailed)([[:space:]]|$)/ {print $4}' | sort | tr '\n' ',')
  # Hex-encode SSID bytes: delimiters (including |) cannot alias another session.
  tag=$(printf %s "$ssid" | od -An -v -tx1 | tr -d ' \n')
  printf '%s|%s|%s\n' "$mac" "$tag" "$ll6"
)

same_wifi_session() {
  [ "$1" = "$2" ] && return 0
  # The initial link-local address can finish DAD after odhcp6c has started.
  # Only allow the one-way empty-to-ready transition on the same MAC/SSID.
  [ -z "${1##*\|}" ] && [ "${1%\|*}" = "${2%\|*}" ]
}

get_wifi_link_state() (
  key=$(get_wifi_session_key "${1-$(get_wifi_ssid)}")
  ip4=$("$ip_bin" -4 -o addr show dev "$wifi_interface" 2>/dev/null | awk '{print $4}' | tr '\n' ',')
  printf '%s|%s\n' "$key" "$ip4"
)

is_dhcp6c_pid() (
  pid="$1"
  case "$pid" in ""|*[!0-9]*|0|1) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1

  comm=$(cat "/proc/$pid/comm" 2>/dev/null)
  case "$comm" in odhcp6c|dhcp6c) ;; *) return 1 ;; esac
  [ "$(tr '\000' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -n 1)" = "$odhcp6c_bin" ] &&
    [ "$(tr '\000' '\n' < "/proc/$pid/cmdline" 2>/dev/null | tail -n 1)" = "$wifi_interface" ]
)

find_dhcp6c_pids() (
  for pid in $(pidof odhcp6c dhcp6c 2>/dev/null); do
    if is_dhcp6c_pid "$pid"; then printf '%s\n' "$pid"; fi
  done
)

get_running_dhcp6c_pid() (
  if [ -f "$pid_file" ]; then

    pid=$(cat "$pid_file" 2>/dev/null)
    if is_dhcp6c_pid "$pid"; then
      echo "$pid"
      return 0
    fi
  fi

  found=$(find_dhcp6c_pids | head -n 1)
  if is_dhcp6c_pid "$found"; then
    echo "$found"
    return 0
  fi
  return 1
)

kill_pid_gracefully() (
  pid="$1"
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  kill "$pid" 2>/dev/null
  i=0
  while [ "$i" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  if is_dhcp6c_pid "$pid"; then kill -9 "$pid" 2>/dev/null; fi
)

stop_dhcp6c_proc() (
  # Start/stop and callbacks hold the same lock. Invalidate before signaling:
  # termination may fork one last (now obsolete) callback.
  rm -f "$run_dir/.client_generation" || return 1

  if [ -f "$pid_file" ]; then
    pid=$(cat "$pid_file" 2>/dev/null)
    if is_dhcp6c_pid "$pid"; then
      log_info "Stopping DHCPv6 client (PID: $pid)"
      kill_pid_gracefully "$pid"
    fi
    rm -f "$pid_file"
  fi

  for pid in $(find_dhcp6c_pids); do
    if is_dhcp6c_pid "$pid"; then
      log_info "Stopping orphan DHCPv6 client (PID: $pid)"
      kill_pid_gracefully "$pid"
    fi
  done

  rm -f "$run_dir/dhcp6c.pid" "$run_dir/dhcp6c.stdin"
)

has_rt_table() {
  [ "$1" = "$wifi_interface" ] &&
    awk -v key="$1" '$1 ~ /^[0-9]+$/ {ids[$1+0]++} $2 == key {n++; id=$1+0; if($1 ~ /^[0-9]+$/ && id > 0 && id != 253 && id != 254 && id != 255) ok++} END {exit !(ok==1 && n==1 && ids[id]==1)}' /data/misc/net/rt_tables
}

is_valid_ll_ipv6() {
  case "$1" in *[!0123456789abcdefABCDEF:]*|'') return 1 ;; [fF][eE]80:*) ;; *) return 1 ;; esac
  printf '%s\n' "$1" | awk '
    function groups(s, a,n,i) {
      if (!length(s)) return 0
      n=split(s,a,":"); for(i=1;i<=n;i++) if(!length(a[i]) || length(a[i])>4) return 99
      return n
    }
    {i=index($0,"::"); if(!i) exit !(groups($0)==8)
     exit !(groups(substr($0,1,i-1))+groups(substr($0,i+2))<8)}'
}

route_rows() {
  has_rt_table "$1" && "$ip_bin" -6 route show dev "$1" table "$1" proto ra 2>/dev/null
}

# Exact proto (via route_rows), gateway and metric; never claim a freshly
# learned expiring route as owned during cleanup. Failure to inspect != absent.
owned_row() {
  awk -v gw="$1" -v metric="$2" '$1=="default" {
    g=""; m=""; expiry=0
    for(i=2;i<=NF;i++){if($i=="via")g=$(i+1); if($i=="metric")m=$(i+1); if($i=="expires")expiry=1}
    if(tolower(g)==tolower(gw) && m==metric && !expiry) found=1
  } END{exit !found}'
}

clear_tracked_addrs() (
  [ "$1" = "$wifi_interface" ] || return 1
  file="$run_dir/odhcp6c.$1.addrs"
  [ -f "$file" ] || return 0
  while IFS= read -r addr; do
    case "$addr" in ''|*[!0123456789abcdefABCDEF:/]*) continue ;; esac
    "$ip_bin" -6 addr del "$addr" dev "$1" 2>/dev/null || :
  done < "$file"
  rm -f "$file"
)

clear_tracked_route() (
  dev=$1
  [ "$dev" = "$wifi_interface" ] || return 1
  base="$run_dir/odhcp6c.$dev"
  if [ -f "$base.route" ]; then
    if read -r gw met < "$base.route" && is_valid_ll_ipv6 "$gw"; then
      case "$met" in ''|*[!0-9]*) gw= ;; esac
    else
      gw=
    fi
    if [ -z "$gw" ]; then
      log_error "Discarding invalid route ownership record on $dev"
    elif has_rt_table "$dev"; then
      rows=$(route_rows "$dev") || return 1
      if printf '%s\n' "$rows" | owned_row "$gw" "$met"; then
        if ! "$ip_bin" -6 route del default via "$gw" dev "$dev" table "$dev" metric "$met" proto ra; then
          # The kernel may have removed/relearned the route after inspection.
          rows=$(route_rows "$dev") || return 1
          if printf '%s\n' "$rows" | owned_row "$gw" "$met"; then return 1; fi
        fi
      fi
    fi
  fi
  rm -f "$base.route" "$base.gw"
)

clear_wifi_session() (
  stop_dhcp6c_proc || return 1
  clear_tracked_addrs "$wifi_interface"
  rc=0
  clear_tracked_route "$wifi_interface" || rc=1
  rm -f "$run_dir/.wifi_state" "$run_dir/odhcp6c.$wifi_interface.withdrawn" || rc=1
  return "$rc"
)

record_ra_changes() (
  set -f
  file="$run_dir/odhcp6c.$1.withdrawn"
  [ "$1" = "$wifi_interface" ] || return 1
  case "${RA_ROUTES-}" in *::/0,*) ;; *) return 0 ;; esac
  { if [ -r "$file" ]; then cat "$file"; fi
    for entry in ${RA_ROUTES-}; do
      case "$entry" in ::/0,*,*,*) ;; *) continue ;; esac
      rest=${entry#*,}; gw=${rest%%,*}; rest=${rest#*,}; valid=${rest%%,*}
      is_valid_ll_ipv6 "$gw" || continue
      case "$valid" in ''|*[!0-9]*) continue ;; esac
      printf '%s %s\n' "$gw" "$valid"
    done
  } | awk 'NF==1 {ban[tolower($1)]=1} NF==2 {ban[tolower($1)]=($2+0==0)}
    END {for(g in ban) if(ban[g]) print g}' > "$file.$$" || return 1
  if [ -s "$file.$$" ]; then mv -f "$file.$$" "$file"; else rm -f "$file.$$" "$file"; fi
)

eligible_gw() {
  is_valid_ll_ipv6 "$2" || return 1
  [ ! -f "$run_dir/odhcp6c.$1.withdrawn" ] ||
    ! grep -Fxiq "$2" "$run_dir/odhcp6c.$1.withdrawn"
}

resolve_default_gw() (
  set -f
  dev=$1
  [ "$1" = "$wifi_interface" ] || return 1
  for entry in ${RA_ROUTES-}; do
    case "$entry" in ::/0,*,*,*) ;; *) continue ;; esac
    rest=${entry#*,}; gw=${rest%%,*}; rest=${rest#*,}; valid=${rest%%,*}
    case "$valid" in ''|*[!0-9]*) continue ;; esac
    [ "$valid" -gt 0 ] 2>/dev/null && eligible_gw "$dev" "$gw" && { printf '%s\n' "$gw"; return; }
  done
  for gw in $(route_rows "$1" | awk '$1=="default" && $2=="via"{print $3}'); do
    eligible_gw "$dev" "$gw" && { printf '%s\n' "$gw"; return; }
  done
  file="$run_dir/odhcp6c.$1.gw"
  if [ -r "$file" ] && IFS= read -r gw < "$file" && eligible_gw "$dev" "$gw"; then printf '%s\n' "$gw"; return; fi
  if [ "$fallback_server_as_gw" = 1 ]; then
    for gw in ${SERVER-}; do
      eligible_gw "$dev" "$gw" && { printf '%s\n' "$gw"; return; }
    done
  fi
  return 1
)

apply_default_route() (
  dev=$1; gw=$2; met=$route_metric; base="$run_dir/odhcp6c.$dev"
  [ "$manage_default_route" = 1 ] && is_valid_ll_ipv6 "$gw" && has_rt_table "$dev" || return 1
  case "$met" in ''|*[!0-9]*) return 1 ;; esac
  rows=$(route_rows "$dev") || return 1
  if [ -f "$base.route" ] && [ "$(cat "$base.route")" != "$gw $met" ]; then
    clear_tracked_route "$dev" || return 1
  fi
  if printf '%s\n' "$rows" | owned_row "$gw" "$met"; then
    # Matching permanent route already exists: use it but don't claim ownership.
    if [ "$(cat "$base.gw" 2>/dev/null)" != "$gw" ]; then
      printf '%s\n' "$gw" > "$base.gw.$$" && mv -f "$base.gw.$$" "$base.gw" || return 1
    fi
    return 0
  fi
  "$ip_bin" -6 route replace default via "$gw" dev "$dev" table "$dev" metric "$met" proto ra || return 1
  printf '%s %s\n' "$gw" "$met" > "$base.route.$$" && mv -f "$base.route.$$" "$base.route" &&
    printf '%s\n' "$gw" > "$base.gw.$$" && mv -f "$base.gw.$$" "$base.gw" || return 1
  log_info "Installed or repaired WiFi IPv6 default in table $dev"
)

repair_default_route_if_needed() (
  [ "$manage_default_route" = 1 ] || return 0
  # The first kernel RA may arrive after the lease, before a cache exists.
  resolved=$(resolve_default_gw "$1") || return 0
  apply_default_route "$1" "$resolved"
)

tracked_state_exists() {
  [ -f "$run_dir/odhcp6c.$wifi_interface.route" ] ||
    [ -f "$run_dir/odhcp6c.$wifi_interface.addrs" ] ||
    [ -f "$run_dir/odhcp6c.$wifi_interface.gw" ]
}

# Android toybox and BusyBox both support flock on an open descriptor.
# Never unlink this inode while working: the kernel owns the lock, not the
# filename or a PID record. It cannot survive a reboot or the last fd closing.
acquire_lock() {
  command -v flock >/dev/null 2>&1 || { log_error "flock is required for DHCPv6 state changes"; return 1; }
  exec 9>>"$run_dir/.state.flock" || return 1
  remaining=120
  # mksh marks exec-opened descriptors above 2 close-on-exec by default.
  until flock -n 9 9>&9; do
    remaining=$((remaining - 1))
    [ "$remaining" -gt 0 ] || { log_error "Timed out waiting for DHCPv6 state lock"; return 1; }
    sleep 0.1
  done
}
