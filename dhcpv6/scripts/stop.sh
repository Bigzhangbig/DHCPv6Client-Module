#!/system/bin/sh

# DHCPv6 Stop Script

scripts_dir=$(dirname "$(realpath "$0")")
# shellcheck source=dhcpv6/scripts/common.sh
. "$scripts_dir/common.sh"

main() {
  ensure_root "$@" || exit 1
  mkdir -p "$run_dir"
  acquire_lock || return 1
  trap release_lock 0
  trap 'exit 1' INT TERM HUP
  # A delayed disconnect event must not stop a new eligible association.
  if [ "${1-}" = --if-ineligible ] && is_wifi_connected && is_target_ssid "$(get_wifi_ssid_wait)"; then return 0; fi
  stop_dhcp6c_proc
  clear_tracked_addrs "$wifi_interface"
  clear_tracked_route "$wifi_interface" || return 1
  rm -f "$run_dir/.wifi_state" "$run_dir/odhcp6c.$wifi_interface.withdrawn"
  log_info "odhcp6c stopped"
}

main "$@"
