#!/system/bin/sh

# DHCPv6 Start Script

scripts_dir=$(dirname "$(realpath "$0")")
. "$scripts_dir/common.sh"

LOCK_DIR="$run_dir/.start.lock"

acquire_lock() {
  local i=0 holder
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    if [ -f "$LOCK_DIR/pid" ]; then
      holder=$(cat "$LOCK_DIR/pid" 2>/dev/null)
      if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
        rm -rf "$LOCK_DIR"
        continue
      fi
    fi
    i=$((i + 1))
    if [ "$i" -ge 50 ]; then
      return 1
    fi
    sleep 0.1
  done
  echo "$$" > "$LOCK_DIR/pid"
  return 0
}

release_lock() {
  rm -rf "$LOCK_DIR"
}

read_duid_hex() {
  [ -s "$duid_file" ] || return 1
  local raw_hex hex_len tail4 b01 b0 b1 le_len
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
}

start_dhcp6c() {
  rotate_log

  local selected
  selected=$(allowed_wifi_link)
  stop_dhcp6c_proc
  if [ -z "$selected" ] || ! is_wifi_connected; then
    campus_locked clear_session
    log_info "Outside selected Wi-Fi; DHCPv6 idle"
    return 0
  fi
  DHCP6_OWNER_SESSION=$(cat /proc/sys/kernel/random/uuid) || return 1
  export DHCP6_OWNER_SESSION
  campus_locked open_session "$selected" || return 1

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
  local duid_size=0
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

  local duid_hex=""
  duid_hex=$(read_duid_hex) || duid_hex=""

  chmod 0755 "$dhcpv6_data" 2>/dev/null
  chmod 0644 "$duid_file" 2>/dev/null

  local log_level=5
  [ "$debug_mode" = "1" ] && log_level=7

  local pd_arg=""
  if [ -n "$ia_pd_len" ]; then
    pd_arg="-P $ia_pd_len"
  elif [ -f "$dhcpv6_data/dhcp6c.conf" ] && grep -Eq '^[[:space:]]*send[[:space:]]+ia-pd\b' "$dhcpv6_data/dhcp6c.conf" 2>/dev/null; then
    pd_arg="-P 0"
  fi

  log_info "Starting odhcp6c on $wifi_interface (mode=$ia_na_mode, debug=${debug_mode:-0})"

  if [ -f "$dhcp6c_shim" ]; then
    chmod 0755 "$dhcp6c_shim" 2>/dev/null
    DHCP6_IFACE="$wifi_interface" LD_PRELOAD="$dhcp6c_shim" \
      "$odhcp6c_bin" -e -l "$log_level" -N "$ia_na_mode" $pd_arg \
      ${duid_hex:+-c "$duid_hex"} -s "$odhcp6c_script" $extra_args \
      "$wifi_interface" >> "$log_file" 2>&1 &
  else
    "$odhcp6c_bin" -e -l "$log_level" -N "$ia_na_mode" $pd_arg \
      ${duid_hex:+-c "$duid_hex"} -s "$odhcp6c_script" $extra_args \
      "$wifi_interface" >> "$log_file" 2>&1 &
  fi
  local bg_pid=$!

  local i=0
  while [ "$i" -lt 15 ]; do
    if is_dhcp6c_pid "$bg_pid"; then
      if [ "$i" -ge 2 ]; then
        echo "$bg_pid" > "$pid_file"
        get_wifi_link_state > "$run_dir/.wifi_state"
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
    get_wifi_link_state > "$run_dir/.wifi_state"
    log_info "odhcp6c started successfully (PID: $bg_pid)"
    return 0
  fi

  rm -f "$pid_file"
  log_error "odhcp6c failed to start (check $log_file)"
  return 1
}

main() {
  ensure_root "$@"
  mkdir -p "$run_dir"
  acquire_lock || {
    log_error "Could not acquire start lock"
    exit 1
  }
  trap 'release_lock' EXIT INT TERM
  start_dhcp6c
}

main "$@"
