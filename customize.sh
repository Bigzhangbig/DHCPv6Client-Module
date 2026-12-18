#!/sbin/sh

SKIPUNZIP=1
ASH_STANDALONE=1

if [ "$BOOTMODE" != true ]; then
  abort "Error: Please install in Magisk Manager, KernelSU Manager or APatch"
fi

if [ "$ARCH" != "arm64" ]; then
  abort "Error: Unsupported architecture '$ARCH' (arm64 required)"
fi

if [ "$KSU" = true ] && [ "$KSU_VER_CODE" -lt 10670 ]; then
  abort "Error: Please update your KernelSU"
fi

# Determine service.d directory
if [ "$KSU" = true ] && [ "$KSU_VER_CODE" -lt 10683 ]; then
  service_dir="/data/adb/ksu/service.d"
else
  service_dir="/data/adb/service.d"
fi

mkdir -p "$service_dir"

# Extract module files
ui_print "- Extracting module files"
unzip -qo "${ZIPFILE}" -x 'META-INF/*' 'src/*' -d "$MODPATH"

dhcpv6_data="/data/adb/dhcpv6"

# Stop running DHCPv6 client before updating binaries to avoid ETXTBSY
if [ -x "$dhcpv6_data/scripts/stop.sh" ]; then
  ui_print "- Stopping existing DHCPv6 service"
  sh "$dhcpv6_data/scripts/stop.sh" >/dev/null 2>&1 || true
fi

mkdir -p "$dhcpv6_data/bin" "$dhcpv6_data/scripts" "$dhcpv6_data/run"

# Install/update binaries
rm -f "$dhcpv6_data/bin/"*
cp -af "$MODPATH/dhcpv6/bin/"* "$dhcpv6_data/bin/"

# Preserve existing dhcpv6.config if present
if [ -f "$dhcpv6_data/scripts/dhcpv6.config" ]; then
  ui_print "- Preserving existing dhcpv6.config"
else
  cp -af "$MODPATH/dhcpv6/scripts/dhcpv6.config" "$dhcpv6_data/scripts/dhcpv6.config"
fi

# Update script files (excluding dhcpv6.config which was handled above)
for f in "$MODPATH/dhcpv6/scripts/"*; do
  [ -f "$f" ] || continue
  base=$(basename "$f")
  [ "$base" = "dhcpv6.config" ] && continue
  cp -af "$f" "$dhcpv6_data/scripts/$base"
done

# Remove extracted staging directory from $MODPATH
rm -rf "$MODPATH/dhcpv6"

# Generate DUID if missing or empty
if [ ! -s "$dhcpv6_data/dhcp6c-duid" ]; then
  ui_print "- Generating DUID"
  sh "$dhcpv6_data/scripts/create_duid.sh"
else
  ui_print "- Preserving existing DUID"
fi

# Update module name suffix based on manager
if [ "$APATCH" = true ]; then
  sed -i 's/^name=DHCPv6 Client$/name=DHCPv6 Client (APatch)/' "$MODPATH/module.prop"
elif [ "$KSU" = true ]; then
  sed -i 's/^name=DHCPv6 Client$/name=DHCPv6 Client (KernelSU)/' "$MODPATH/module.prop"
fi

# Install service script
mv -f "$MODPATH/dhcpv6_service.sh" "$service_dir/dhcpv6_service.sh"

# Cleanup installer script
rm -f "$MODPATH/customize.sh"

# Set permissions
set_perm_recursive "$MODPATH" 0 0 0755 0644
[ -f "$MODPATH/action.sh" ] && set_perm "$MODPATH/action.sh" 0 0 0755
[ -f "$MODPATH/uninstall.sh" ] && set_perm "$MODPATH/uninstall.sh" 0 0 0755

set_perm_recursive "$dhcpv6_data" 0 0 0755 0644
set_perm_recursive "$dhcpv6_data/bin" 0 0 0755 0755
set_perm "$dhcpv6_data/scripts/common.sh" 0 0 0755
set_perm "$dhcpv6_data/scripts/create_duid.sh" 0 0 0755
set_perm "$dhcpv6_data/scripts/odhcp6c.script" 0 0 0755
set_perm "$dhcpv6_data/scripts/start.sh" 0 0 0755
set_perm "$dhcpv6_data/scripts/stop.sh" 0 0 0755
set_perm "$dhcpv6_data/scripts/module.inotify" 0 0 0755
set_perm "$dhcpv6_data/scripts/wifi.inotify" 0 0 0755
set_perm "$dhcpv6_data/run" 0 0 0700
[ ! -f "$dhcpv6_data/allowed-ssids" ] || set_perm "$dhcpv6_data/allowed-ssids" 0 0 0600
set_perm "$service_dir/dhcpv6_service.sh" 0 0 0755

ui_print "- DHCPv6 module installed successfully"
ui_print "- Data directory: $dhcpv6_data"
ui_print "- Reboot or tap Action to start DHCPv6 client"
