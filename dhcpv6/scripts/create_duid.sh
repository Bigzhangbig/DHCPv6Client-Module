#!/system/bin/sh

# Create DUID script (DUID Type 1: Link-layer address plus time)

scripts_dir=$(dirname "$(realpath "$0")")
if [ -f "$scripts_dir/dhcpv6.config" ]; then
  . "$scripts_dir/dhcpv6.config"
fi

dhcpv6_data="${dhcpv6_data:-/data/adb/dhcpv6}"
duid_file="${duid_file:-$dhcpv6_data/dhcp6c-duid}"
wifi_interface="${wifi_interface:-wlan0}"

# Validate 12-hex-digit MAC string
is_valid_mac_hex() {
  case "$1" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Get WiFi interface MAC address (12 lowercase hex chars)
get_mac() {
  local mac="" iface
  if [ -f "/sys/class/net/$wifi_interface/address" ]; then
    mac=$(cat "/sys/class/net/$wifi_interface/address" 2>/dev/null | tr -d ':\r\n ' | tr 'A-F' 'a-f')
    if is_valid_mac_hex "$mac" && [ "$mac" != "000000000000" ]; then
      echo "$mac"
      return 0
    fi
  fi

  for iface in /sys/class/net/wlan*; do
    if [ -f "$iface/address" ]; then
      mac=$(cat "$iface/address" 2>/dev/null | tr -d ':\r\n ' | tr 'A-F' 'a-f')
      if is_valid_mac_hex "$mac" && [ "$mac" != "000000000000" ]; then
        echo "$mac"
        return 0
      fi
    fi
  done

  # Fallback: generate random locally-administered unicast MAC
  od -An -tx1 -N6 /dev/urandom 2>/dev/null | tr -d ' \r\n' | tr 'A-F' 'a-f'
}

hex_to_bin() {
  local hex="$1"
  local out="$2"
  if command -v xxd >/dev/null 2>&1; then
    printf '%s\n' "$hex" | xxd -r -p > "$out"
    return $?
  fi
  # Pure shell fallback using printf octal escapes
  local rest="$hex" tail2 byte oct
  : > "$out"
  while [ -n "$rest" ]; do
    tail2="${rest#??}"
    byte="${rest%"$tail2"}"
    oct=$(printf '%03o' "0x$byte")
    printf "\\$oct" >> "$out"
    rest="$tail2"
  done
}

main() {
  local duid_type=1
  local hw_type=1
  local epoch_2000=946684800
  local now time_val mac duid_hex length=14 length_hex tmp_file

  now=$(date +%s)
  time_val=$((now - epoch_2000))
  [ "$time_val" -lt 0 ] && time_val=0
  time_val=$((time_val & 0xFFFFFFFF))

  mac=$(get_mac)
  if ! is_valid_mac_hex "$mac"; then
    mac="020000000001"
  fi

  duid_hex=$(printf '%04x%04x%08x%s' "$duid_type" "$hw_type" "$time_val" "$mac")
  length_hex=$(printf '%02x%02x' "$((length & 0xFF))" "$((length >> 8))")

  mkdir -p "$(dirname "$duid_file")"
  tmp_file="${duid_file}.tmp.$$"

  if hex_to_bin "${length_hex}${duid_hex}" "$tmp_file" && [ -s "$tmp_file" ]; then
    mv -f "$tmp_file" "$duid_file"
    chmod 0644 "$duid_file" 2>/dev/null
    echo "DUID created successfully: $duid_file"
    echo "DUID hex: ${duid_hex}"
    return 0
  fi

  rm -f "$tmp_file"
  echo "Failed to create DUID file" >&2
  return 1
}

main "$@"
