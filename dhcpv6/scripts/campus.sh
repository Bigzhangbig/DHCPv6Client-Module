# Sourced by common.sh. Never log SSIDs, BSSIDs, leased addresses or gateways.
# The allow-list is a data file, not executable configuration.
allowed_wifi_link() {
  [ "$wifi_interface" = wlan0 ] || return 1
  [ -s "$dhcpv6_data/allowed-ssids" ] || return 1
  local status ssid bssid
  status=$(cmd wifi status 2>/dev/null) || return 1
  # AOSP Android 14 and derivatives. Reject disconnected, redacted and
  # multi-STA/ambiguous output rather than guessing which link is wlan0.
  ssid=$(printf '%s\n' "$status" | sed -n 's/^[[:space:]]*Wifi is connected to "\(.*\)"[[:space:]]*$/\1/p')
  case "$ssid" in ''|'<unknown ssid>'|*'
'*) return 1;; esac
  grep -Fxq -e "$ssid" "$dhcpv6_data/allowed-ssids" || return 1
  bssid=$(printf '%s\n' "$status" | sed -n 's/^.*WifiInfo:.* BSSID: \([0-9A-Fa-f:]*\),.*/\1/p' | tr A-F a-f)
  case "$bssid" in *'
'*|02:00:00:00:00:00|00:00:00:00:00:00) return 1;; esac
  printf '%s\n' "$bssid" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || return 1
  printf '%s\n' "$bssid"
}

link_gateway() {
  case "$1" in *[!0-9a-fA-F:]*|'') return 1;; esac
  case "$1" in [fF][eE][89aAbB][0-9a-fA-F]:*:*) return 0;; esac
  return 1
}

# Kernel-advertised default only. Never infer a router from a DHCP server,
# another interface, a global table, or our own (metric 4096) fallback.
kernel_ra_gateway() {
  /system/bin/ip -6 route show table wlan0 dev wlan0 proto ra 2>/dev/null | awk '
    $1=="default" && $2=="via" {
      g=$3; m=""; for(i=4;i<=NF;i++) if($i=="metric") m=$(i+1);
      if(m!="4096") { print g; exit }
    }'
}

owned_route() {
  /system/bin/ip -6 route show table wlan0 dev wlan0 proto ra 2>/dev/null | awk -v g="$1" '
    $1=="default" && $2=="via" && $3==g {
      for (i=4;i<=NF;i++) if($i=="metric" && $(i+1)=="4096") yes=1
    } END {exit !yes}'
}

remove_owned_route() {
  local gw
  if [ -f "$run_dir/.owned-gw" ] && IFS= read -r gw < "$run_dir/.owned-gw" 2>/dev/null && link_gateway "$gw" && owned_route "$gw"; then
    /system/bin/ip -6 route del default via "$gw" dev wlan0 table wlan0 metric 4096 proto ra 2>/dev/null || :
  fi
  rm -f "$run_dir/.owned-gw"
}

drop_fallback() {
  remove_owned_route
  rm -f "$run_dir/.ra-gw"
}

clear_tracked_addrs() {
  local addr_file="$run_dir/odhcp6c.wlan0.addrs"
  [ -f "$addr_file" ] || return 0
  local old_addr
  while IFS= read -r old_addr; do
    [ -n "$old_addr" ] || continue
    /system/bin/ip -6 addr del "$old_addr" dev wlan0 2>/dev/null || true
  done < "$addr_file"
  rm -f "$addr_file"
}

clear_session() {
  clear_tracked_addrs
  drop_fallback
  rm -f "$run_dir/.link-session" "$run_dir/.session-id"
}

same_session() {
  local current
  current=$(allowed_wifi_link) || return 1
  [ -n "$current" ] && [ "$current" = "$(cat "$run_dir/.link-session" 2>/dev/null)" ]
}

remember_gateway() {
  local entry fields gw next candidate withdrew
  candidate=; withdrew=
  for entry in ${RA_ROUTES:-}; do
    case "$entry" in ::/0,*) :;; *) continue;; esac
    fields=${entry#*,}; gw=${fields%%,*}; fields=${fields#*,}; next=${fields%%,*}
    link_gateway "$gw" || continue
    case "$next" in ''|*[!0-9]*) continue;; 0)
      if [ "$gw" = "$(cat "$run_dir/.ra-gw" 2>/dev/null)" ]; then drop_fallback; fi
      withdrew=1; continue;; esac
    candidate=$gw
  done
  if [ -z "$candidate" ] && [ -z "$withdrew" ]; then candidate=$(kernel_ra_gateway); fi
  link_gateway "$candidate" || return 0
  if [ "$candidate" != "$(cat "$run_dir/.ra-gw" 2>/dev/null)" ]; then
    drop_fallback
    printf '%s\n' "$candidate" > "$run_dir/.ra-gw"
  fi
}

maintain_fallback() {
  local gw operation attrs
  [ "${campus_route_fallback:-1}" = 1 ] || { drop_fallback; return; }
  same_session || return 0
  remember_gateway
  [ -s "$run_dir/odhcp6c.wlan0.addrs" ] || { remove_owned_route; return 0; }
  gw=$(cat "$run_dir/.ra-gw" 2>/dev/null)
  link_gateway "$gw" || return 0
  # Only retain a known on-link router while its neighbour and at least one
  # address actually installed for this lease are still present.
  /system/bin/ip -6 -o addr show dev wlan0 scope global | awk 'NR==FNR {a[$1]=1;next}
    ($4 in a) && $0 !~ / (tentative|dadfailed)( |$)/ {ok=1} END{exit !ok}' "$run_dir/odhcp6c.wlan0.addrs" - || return 0
  attrs=$(/system/bin/ip -6 neigh show to "$gw" dev wlan0 2>/dev/null)
  case " $attrs " in *' REACHABLE '*|*' STALE '*|*' DELAY '*|*' PROBE '*) ;; *) return 0;; esac
  operation=add
  if owned_route "$gw"; then
    [ "$(cat "$run_dir/.owned-gw" 2>/dev/null)" = "$gw" ] || return 0
    operation=change
  fi
  # add, never replace, an unrelated route. A lower-priority finite backup
  # preserves the kernel default and expires if the supervisor is not alive.
  if /system/bin/ip -6 route "$operation" default via "$gw" dev wlan0 table wlan0 metric 4096 proto ra expires 180 2>/dev/null; then
    printf '%s\n' "$gw" > "$run_dir/.owned-gw"
  fi
}


# Serialize the DHCP hook and reconciliation using the advisory lock on the
# same file descriptor. The kernel releases it on exit, including SIGKILL.
campus_locked() (
  local n=0
  while ! flock -xn 9; do
    n=$((n + 1)); [ "$n" -lt 30 ] || return 1
    sleep 0.1
  done
  "$@"
) 9>"$run_dir/.route-lock"

open_session() {
  clear_session
  printf '%s\n' "$1" > "$run_dir/.link-session"
  printf '%s\n' "$DHCP6_OWNER_SESSION" > "$run_dir/.session-id"
  remember_gateway
}
