#!/system/bin/sh

# Module Action Script (APatch / KernelSU / Magisk v28+)
# Starts/restarts DHCPv6 client (and watchers if needed) and prints status.

dhcpv6_data="/data/adb/dhcpv6"
scripts_dir="$dhcpv6_data/scripts"

if [ ! -f "$scripts_dir/common.sh" ]; then
  echo "Error: $scripts_dir/common.sh not found"
  exit 1
fi

# shellcheck source=dhcpv6/scripts/common.sh
. "$scripts_dir/common.sh"

has_dhcpv6_watcher() (
  for pid in $(pidof inotifyd 2>/dev/null); do
    [ -r "/proc/$pid/cmdline" ] || continue
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmdline" in
      *dhcpv6*) return 0 ;;
    esac
  done
  return 1
)

echo "=== DHCPv6 Client Action ==="

# Ensure inotifyd watchers are running (useful right after fresh install without reboot)
if ! has_dhcpv6_watcher; then
  for svc in /data/adb/service.d/dhcpv6_service.sh /data/adb/ksu/service.d/dhcpv6_service.sh; do
    if [ -x "$svc" ]; then
      sh "$svc"
      sleep 1
      break
    fi
  done
fi

if ! is_wifi_connected; then
  sh "$scripts_dir/stop.sh" --if-ineligible || exit 1
  echo "WiFi ($wifi_interface) is not connected."
  exit 0
fi

ssid=$(get_wifi_ssid_wait)
printf 'SSID: %s\n' "${ssid:-unknown}"
if ! is_target_ssid "$ssid"; then
  sh "$scripts_dir/stop.sh" --if-ineligible || exit 1
  echo "Skipped: non-target or unknown SSID."
  exit 0
fi

echo "Restarting odhcp6c on $wifi_interface..."
if sh "$scripts_dir/start.sh"; then
  i=0
  while [ "$i" -lt 6 ]; do
    [ -n "$( "$ip_bin" -6 -o addr show dev "$wifi_interface" scope global 2>/dev/null)" ] && break
    sleep 0.5
    i=$((i + 1))
  done
  pid=$(get_running_dhcp6c_pid)
  [ -n "$pid" ] || { echo "Not running (check current WiFi/SSID and log)"; exit 0; }
  echo "Status: RUNNING (PID: ${pid:-unknown})"
  echo "Global IPv6 addresses on $wifi_interface:"
  "$ip_bin" -6 addr show dev "$wifi_interface" scope global 2>/dev/null || true
  echo "IPv6 default route in WiFi table $wifi_interface:"
  { has_rt_table "$wifi_interface" && "$ip_bin" -6 route show dev "$wifi_interface" table "$wifi_interface" default; } || true
else
  echo "Status: FAILED (check $log_file)"
  tail -n 15 "$log_file" 2>/dev/null || true
  exit 1
fi
