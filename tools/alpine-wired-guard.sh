#!/bin/bash
# Returns success only when Wi-Fi is present and no wired NIC is detected.
mshell_wifi_only() {
  local path name wifi=0 wired=0 root="${MSHELL_WIFI_SYS_NET:-/sys/class/net}"
  for path in "$root"/*; do
    [ -e "$path" ] || continue
    name=${path##*/}
    case "$name" in lo|p2p*) continue;; esac
    if [ -e "$path/phy80211" ] || [ -d "$path/wireless" ]; then
      wifi=1
    elif [ -e "$path/device" ] && [ "$(cat "$path/type" 2>/dev/null)" = 1 ]; then
      wired=1
    fi
  done
  [ "$wifi" -eq 1 ] && [ "$wired" -eq 0 ]
}

mshell_wired_guard() {
  local message
  message=$(gettext tcrp 'Wi-Fi is provided as a secondary interface. DSM boot and network stability in a Wi-Fi-only configuration have not been verified. Connect at least one wired network adapter and retry.')
  while mshell_wifi_only; do
    dialog --title "$(gettext tcrp 'A wired network interface is required')" --yes-label "$(gettext tcrp 'Retry')" --no-label "$(gettext tcrp 'Exit')" --yesno "$message" 0 0 || return 1
    sleep 2
  done
}
