#!/system/bin/sh

# Shared helpers for DHCPv6 module scripts

scripts_dir="${scripts_dir:-$(dirname "$(realpath "$0")")}"
# shellcheck source=dhcpv6.config
. "$scripts_dir/dhcpv6.config"

# Defaults for configs preserved from older module versions
odhcp6c_bin="${odhcp6c_bin:-$dhcpv6_data/bin/odhcp6c}"
odhcp6c_script="${odhcp6c_script:-$dhcpv6_data/scripts/odhcp6c.script}"
dhcp6c_shim="${dhcp6c_shim:-$dhcpv6_data/bin/libdhcp6c_shim.so}"
run_dir="${run_dir:-$dhcpv6_data/run}"
pid_file="${pid_file:-$run_dir/odhcp6c.pid}"
ia_na_mode="${ia_na_mode:-force}"
extra_args="${extra_args:--f}"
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
      exec su -c "sh \"$0\" $*"
    fi
    echo "Error: root privileges required" >&2
    exit 1
  fi
}

log_msg() {
  local level="$1"
  local msg="$2"
  mkdir -p "$run_dir"
  echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $msg" >> "$log_file"
}

log_info() {
  log_msg "Info" "$1"
}

log_error() {
  log_msg "Error" "$1"
}

rotate_log() {
  if [ -f "$log_file" ]; then
    local size
    size=$(stat -c%s "$log_file" 2>/dev/null || wc -c < "$log_file" 2>/dev/null || echo 0)
    if [ "$size" -gt "$max_log_size" ] 2>/dev/null; then
      mv -f "$log_file" "${log_file}.old"
      log_info "Log rotated"
    fi
  fi
}

is_wifi_connected() {
  if [ -f "/sys/class/net/$wifi_interface/carrier" ]; then
    local carrier
    carrier=$(cat "/sys/class/net/$wifi_interface/carrier" 2>/dev/null)
    [ "$carrier" = "1" ] && return 0
  fi

  if [ -f "/sys/class/net/$wifi_interface/operstate" ]; then
    local state
    state=$(cat "/sys/class/net/$wifi_interface/operstate" 2>/dev/null)
    [ "$state" = "up" ] && return 0
  fi

  return 1
}

get_wifi_link_state() {
  local mac ip4 ll6
  mac=$(cat "/sys/class/net/$wifi_interface/address" 2>/dev/null)
  ip4=$(ip -4 -o addr show dev "$wifi_interface" 2>/dev/null | awk '{print $4}' | tr '\n' ',')
  ll6=$(ip -6 -o addr show dev "$wifi_interface" scope link 2>/dev/null | awk '{print $4}' | tr '\n' ',')
  echo "${mac}|${ip4}|${ll6}"
}

is_dhcp6c_pid() {
  local pid="$1"
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  local comm
  comm=$(cat "/proc/$pid/comm" 2>/dev/null)
  [ "$comm" = "odhcp6c" ] || [ "$comm" = "dhcp6c" ]
}

find_dhcp6c_pids() {
  local pid cmdline
  for pid in $(pidof odhcp6c dhcp6c 2>/dev/null); do
    [ -r "/proc/$pid/cmdline" ] || continue
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmdline" in
      *"$odhcp6c_bin"*|*"$wifi_interface"*|*dhcp6c*)
        echo "$pid"
        ;;
    esac
  done
}

get_running_dhcp6c_pid() {
  if [ -f "$pid_file" ]; then
    local pid
    pid=$(cat "$pid_file" 2>/dev/null)
    if is_dhcp6c_pid "$pid"; then
      echo "$pid"
      return 0
    fi
  fi
  local found
  found=$(find_dhcp6c_pids | head -n 1)
  if is_dhcp6c_pid "$found"; then
    echo "$found"
    return 0
  fi
  return 1
}

kill_pid_gracefully() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  kill "$pid" 2>/dev/null
  local i=0
  while [ "$i" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  kill -9 "$pid" 2>/dev/null
}

stop_dhcp6c_proc() {
  local pid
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
}
