#!/system/bin/sh

export PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:/data/adb/ap/bin:$PATH"

# DHCPv6 Service Script
# Installed to /data/adb/service.d/ so module enable/disable works across reboots.

dhcpv6_data="/data/adb/dhcpv6"
scripts_dir="$dhcpv6_data/scripts"
run_dir="$dhcpv6_data/run"

[ -d "$scripts_dir" ] || exit 0

module_dir="/data/adb/modules/dhcpv6"
[ -n "$(magisk -v 2>/dev/null | grep lite)" ] && module_dir="/data/adb/lite_modules/dhcpv6"

stop_existing_watchers() (
  for pid in $(pidof inotifyd 2>/dev/null); do
    [ -r "/proc/$pid/cmdline" ] || continue
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    case "$cmdline" in
      *dhcpv6*)
        kill "$pid" 2>/dev/null
        ;;
    esac
  done
)

(
  until [ "$(getprop sys.boot_completed)" = "1" ]; do
    sleep 3
  done

  # Wait briefly for network stack initialization
  sleep 3

  mkdir -p "$run_dir"
  # Retire the old mkdir lock only when safely disposable. A remaining legacy
  # PID file is never consulted by the kernel lock used by the new scripts.
  legacy_pid=$(cat "$run_dir/.start.lock/pid" 2>/dev/null)
  case "$legacy_pid" in
    ''|*[!0-9]*|0|1) ;;
    *) kill -0 "$legacy_pid" 2>/dev/null || rm -f "$run_dir/.start.lock/pid" ;;
  esac
  rmdir "$run_dir/.start.lock" 2>/dev/null || :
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
) >/dev/null 2>&1 &
