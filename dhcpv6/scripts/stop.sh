#!/system/bin/sh

# DHCPv6 Stop Script

scripts_dir=$(dirname "$(realpath "$0")")
# shellcheck source=dhcpv6/scripts/common.sh
. "$scripts_dir/common.sh"

main() {
  ensure_root "$@" || exit 1
  mkdir -p "$run_dir"
  acquire_lock || return 1
  # A delayed disconnect event must not stop a new eligible association.
  if [ "${1-}" = --if-ineligible ] && is_wifi_connected && is_target_ssid "$(get_wifi_ssid_wait)"; then return 0; fi
  clear_wifi_session || return 1
  log_info "odhcp6c stopped"
}

main "$@"
