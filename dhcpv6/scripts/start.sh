#!/system/bin/sh

# DHCPv6 Start Script

scripts_dir=$(dirname "$(realpath "$0")")
# shellcheck source=dhcpv6/scripts/common.sh
. "$scripts_dir/common.sh"

read_duid_hex() (
  [ -s "$duid_file" ] || return 1
  raw_hex=$(od -An -tx1 "$duid_file" 2>/dev/null | tr -d ' \r\n' | tr 'A-F' 'a-f')
  hex_len=${#raw_hex}
  [ "$hex_len" -ge 8 ] || return 1

  # wide-dhcpv6 stores a 2-byte little-endian length prefix before the DUID bytes.
  tail4="${raw_hex#????}"
  b01="${raw_hex%"$tail4"}"
  b0="${b01%??}"
  b1="${b01#??}"
  le_len=$((0x${b1}${b0}))
  if [ "$(((2 + le_len) * 2))" -eq "$hex_len" ]; then
    echo "$tail4"
    return 0
  fi

  if [ "$((hex_len % 2))" -eq 0 ]; then
    echo "$raw_hex"
    return 0
  fi

  return 1
)

start_dhcp6c() (
  set -f
  rotate_log

  if ! is_wifi_connected; then
    log_info "WiFi not connected, skipping DHCPv6"
    clear_wifi_session || log_error "Could not finish DHCPv6 cleanup on disconnected WiFi"
    return 0
  fi
  ssid=$(get_wifi_ssid_wait)
  if ! is_target_ssid "$ssid"; then
    log_info "Non-target or unknown WiFi, skipping DHCPv6"
    clear_wifi_session || log_error "Could not finish DHCPv6 cleanup on non-target WiFi"
    return 0
  fi
  state=$(get_wifi_link_state "$ssid")
  DHCP6_SESSION_KEY=${state%\|*}
  export DHCP6_SESSION_KEY
  if [ "${1-}" = --if-needed ] && get_running_dhcp6c_pid >/dev/null; then
    prev=$(cat "$run_dir/.wifi_state" 2>/dev/null)
    if same_wifi_session "${prev%\|*}" "$DHCP6_SESSION_KEY"; then
      # Preserve an existing lease when its initial link-local finishes DAD;
      # remember the now-ready address for subsequent reconnect detection.
      if [ "${prev%\|*}" != "$DHCP6_SESSION_KEY" ]; then
        printf '%s\n' "$state" > "$run_dir/.wifi_state.$$" && mv -f "$run_dir/.wifi_state.$$" "$run_dir/.wifi_state" || return 1
      fi
      repair_default_route_if_needed "$wifi_interface"
      return $?
    fi
  fi

  clear_wifi_session || return 1

  if [ ! -f "$odhcp6c_bin" ]; then
    log_error "odhcp6c binary not found at: $odhcp6c_bin"
    return 1
  fi
  [ -x "$odhcp6c_bin" ] || chmod 0755 "$odhcp6c_bin"

  if [ ! -f "$odhcp6c_script" ]; then
    log_error "State script not found at: $odhcp6c_script"
    return 1
  fi
  [ -x "$odhcp6c_script" ] || chmod 0755 "$odhcp6c_script"

  # Ensure a valid DUID exists
  duid_size=0
  if [ -f "$duid_file" ]; then
    duid_size=$(stat -c%s "$duid_file" 2>/dev/null || wc -c < "$duid_file" 2>/dev/null || echo 0)
  fi
  if [ "$duid_size" -lt 4 ] 2>/dev/null; then
    log_info "DUID missing or invalid, generating new DUID"
    sh "$scripts_dir/create_duid.sh" >> "$log_file" 2>&1 || {
      log_error "Failed to generate DUID"
      return 1
    }
  fi

  duid_hex=""
  duid_hex=$(read_duid_hex) || duid_hex=""

  chmod 0755 "$dhcpv6_data" 2>/dev/null
  chmod 0644 "$duid_file" 2>/dev/null

  log_level=5
  [ "$debug_mode" = "1" ] && log_level=7

  pd_arg=""
  if [ -n "$ia_pd_len" ]; then
    pd_arg="-P $ia_pd_len"
  elif [ -f "$dhcpv6_data/dhcp6c.conf" ] && grep -Eq '^[[:space:]]*send[[:space:]]+ia-pd\b' "$dhcpv6_data/dhcp6c.conf" 2>/dev/null; then
    pd_arg="-P 0"
  fi

  log_info "Starting odhcp6c on $wifi_interface (mode=$ia_na_mode, debug=${debug_mode:-0})"

  DHCP6_RUN_GENERATION="$$-$(date +%s)"
  export DHCP6_RUN_GENERATION
  printf '%s\n' "$DHCP6_RUN_GENERATION" > "$run_dir/.client_generation.$$" && mv -f "$run_dir/.client_generation.$$" "$run_dir/.client_generation" || return 1
  if [ -f "$dhcp6c_shim" ]; then
    chmod 0755 "$dhcp6c_shim" 2>/dev/null
    DHCP6_IFACE="$wifi_interface" LD_PRELOAD="$dhcp6c_shim" \
      "$odhcp6c_bin" -e -l "$log_level" -N "$ia_na_mode" $pd_arg \
      ${duid_hex:+-c "$duid_hex"} -s "$odhcp6c_script" $extra_args \
      "$wifi_interface" >> "$log_file" 2>&1 9>&- &
  else
    "$odhcp6c_bin" -e -l "$log_level" -N "$ia_na_mode" $pd_arg \
      ${duid_hex:+-c "$duid_hex"} -s "$odhcp6c_script" $extra_args \
      "$wifi_interface" >> "$log_file" 2>&1 9>&- &
  fi
  bg_pid=$!

  i=0
  while [ "$i" -lt 15 ]; do
    if is_dhcp6c_pid "$bg_pid"; then
      if [ "$i" -ge 2 ]; then
        echo "$bg_pid" > "$pid_file"
        printf '%s\n' "$state" > "$run_dir/.wifi_state.$$" && mv -f "$run_dir/.wifi_state.$$" "$run_dir/.wifi_state"
        log_info "odhcp6c started successfully (PID: $bg_pid)"
        return 0
      fi
    elif ! kill -0 "$bg_pid" 2>/dev/null; then
      break
    fi
    sleep 0.2
    i=$((i + 1))
  done

  if is_dhcp6c_pid "$bg_pid"; then
    echo "$bg_pid" > "$pid_file"
    printf '%s\n' "$state" > "$run_dir/.wifi_state.$$" && mv -f "$run_dir/.wifi_state.$$" "$run_dir/.wifi_state"
    log_info "odhcp6c started successfully (PID: $bg_pid)"
    return 0
  fi

  rm -f "$pid_file"
  log_error "odhcp6c failed to start (check $log_file)"
  return 1
)

main() {
  ensure_root "$@" || exit 1
  mkdir -p "$run_dir"
  acquire_lock || exit 1
  # A queued watcher may have passed its first check just before uninstall.
  if [ "${1-}" = --if-needed ]; then
    module_dir=$(get_module_dir)
    if [ -f "$dhcpv6_data/manual" ] || [ -f "$module_dir/disable" ] || [ -f "$module_dir/remove" ]; then return 0; fi
  fi
  start_dhcp6c "$@"
}

main "$@"
