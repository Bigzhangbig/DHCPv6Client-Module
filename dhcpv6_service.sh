#!/system/bin/sh

# DHCPv6 Service Script
# Installed to /data/adb/service.d/ so module enable/disable works across reboots.

dhcpv6_data="/data/adb/dhcpv6"
scripts_dir="$dhcpv6_data/scripts"
run_dir="$dhcpv6_data/run"

[ -d "$scripts_dir" ] || exit 0

module_dir="/data/adb/modules/dhcpv6"
[ -n "$(magisk -v 2>/dev/null | grep lite)" ] && module_dir="/data/adb/lite_modules/dhcpv6"

stop_existing_watchers() {
  local pid cmdline
  for pid in $(pidof inotifyd 2>/dev/null); do
    [ -r "/proc/$pid/cmdline" ] || continue
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmdline" in
      *dhcpv6*)
        kill "$pid" 2>/dev/null
        ;;
    esac
  done
}

(
  until [ "$(getprop sys.boot_completed)" = "1" ]; do
    sleep 3
  done

  # Wait briefly for network stack initialization
  sleep 3

  mkdir -p "$run_dir"
  boot=$(cat /proc/sys/kernel/random/boot_id) || exit 1
  if [ "$boot" != "$(cat "$run_dir/.last-boot" 2>/dev/null)" ]; then
    rm -f "$run_dir/odhcp6c.wlan0.addrs" "$run_dir/.owned-gw" "$run_dir/.ra-gw" "$run_dir/.session-id" "$run_dir/.link-session"
    printf '%s\n' "$boot" > "$run_dir/.last-boot"
  fi
  stop_existing_watchers

  if [ -d "$module_dir" ]; then
    inotifyd "$scripts_dir/module.inotify" "$module_dir:nd" >/dev/null 2>&1 &
  fi

  if [ ! -f "$dhcpv6_data/manual" ] && [ ! -f "$module_dir/disable" ] && [ ! -f "$module_dir/remove" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') [Info] DHCPv6 service starting" >> "$run_dir/dhcpv6.log"
    "$scripts_dir/start.sh" >> "$run_dir/dhcpv6.log" 2>&1
  fi

  while [ ! -f /data/misc/net/rt_tables ]; do
    sleep 3
  done

  inotifyd "$scripts_dir/wifi.inotify" "/data/misc/net:wcmn" >/dev/null 2>&1 &
  watcher=$!
  # An SSID/AP change need not rewrite rt_tables. Sleep is not a wakeup alarm.
  while sleep 60 && kill -0 "$watcher" 2>/dev/null; do
    "$scripts_dir/wifi.inotify" w /data/misc/net rt_tables
  done
) >/dev/null 2>&1 &
