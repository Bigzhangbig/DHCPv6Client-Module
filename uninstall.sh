#!/system/bin/sh

# DHCPv6 Uninstall Script
# Removes all data and background watchers created by the module

dhcpv6_data="/data/adb/dhcpv6"
service_dir="/data/adb/service.d"
ksu_service_dir="/data/adb/ksu/service.d"

# Prevent the module's watchers from spawning a new client during cleanup.
if [ -d "$dhcpv6_data" ]; then
  : > "$dhcpv6_data/manual" || echo "Warning: could not set the DHCPv6 manual marker" >&2
fi

# Stop dhcp6c cleanly if stop.sh is present
if [ -x "$dhcpv6_data/scripts/stop.sh" ]; then
  sh "$dhcpv6_data/scripts/stop.sh" || echo "Warning: DHCPv6 cleanup incomplete; continuing uninstall" >&2
elif [ -f "$dhcpv6_data/run/odhcp6c.pid" ]; then
  pid=$(cat "$dhcpv6_data/run/odhcp6c.pid" 2>/dev/null)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null
elif [ -f "$dhcpv6_data/run/dhcp6c.pid" ]; then
  pid=$(cat "$dhcpv6_data/run/dhcp6c.pid" 2>/dev/null)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null
fi

# Stop any remaining odhcp6c, dhcp6c or dhcpv6 inotifyd processes
for pid in $(pidof odhcp6c dhcp6c inotifyd 2>/dev/null); do
  [ -r "/proc/$pid/cmdline" ] || continue
  cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
  case "$cmdline" in
    *"$dhcpv6_data"*|*dhcpv6*)
      kill "$pid" 2>/dev/null
      ;;
  esac
done

# Remove service script
rm -f "$service_dir/dhcpv6_service.sh" "$ksu_service_dir/dhcpv6_service.sh"

# Remove data directory
rm -rf "$dhcpv6_data"

echo "DHCPv6 module uninstalled and data cleaned up"
