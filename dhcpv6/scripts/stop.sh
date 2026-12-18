#!/system/bin/sh

# DHCPv6 Stop Script

scripts_dir=$(dirname "$(realpath "$0")")
. "$scripts_dir/common.sh"

main() {
  ensure_root "$@"
  mkdir -p "$run_dir"
  stop_dhcp6c_proc
  campus_locked clear_session
  rm -f "$run_dir/.wifi_state"
  log_info "odhcp6c stopped"
}

main "$@"
