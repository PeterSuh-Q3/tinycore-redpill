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
  local message cfg ucode locale_dir="" catalog_dir="${TEXTDOMAINDIR:-/usr/local/share/locale}"
  local LANG LANGUAGE LC_ALL TEXTDOMAINDIR
  # menu.sh calls this before its usual locale initialization.  Read the
  # saved language and extract only that catalog to a private temporary
  # directory; do not depend on networking, sudo, or a prior menu_m.sh run.
  mshell_wifi_only || return 0
  cfg="${MSHELL_WIRED_GUARD_CONFIG:-${userconfigfile:-/home/tc/user_config.json}}"
  [ -f "$cfg" ] || cfg=/mnt/tcrp/user_config.json
  ucode=$(jq -r '.general.ucode // "en_US"' "$cfg" 2>/dev/null) || ucode=en_US
  case "$ucode" in
    am_ET|ar_EG|de_DE|en_US|es_ES|fr_FR|hi_IN|hu_HU|id_ID|it_IT|ja_JP|ko_KR|pt_BR|ru_RU|th_TH|tr_TR|zh_CN|zh_TW) ;;
    *) ucode=en_US ;;
  esac
  if [ -r "${MSHELL_WIRED_GUARD_LANG_ARCHIVE:-/home/tc/lang.tgz}" ]; then
    locale_dir=$(mktemp -d "${TMPDIR:-/tmp}/mshell-wired-locale.XXXXXXXX") || locale_dir=""
    if [ -n "$locale_dir" ]; then
      if tar -xzf "${MSHELL_WIRED_GUARD_LANG_ARCHIVE:-/home/tc/lang.tgz}" -C "$locale_dir" "./$ucode/LC_MESSAGES/tcrp.mo" 2>/dev/null; then
        catalog_dir=$locale_dir
      fi
    fi
  fi
  LANG="${ucode}.UTF-8" LANGUAGE="$ucode" LC_ALL="${ucode}.UTF-8" TEXTDOMAINDIR="$catalog_dir"
  export LANG LANGUAGE LC_ALL TEXTDOMAINDIR
  message=$(gettext tcrp 'Wi-Fi is provided as a secondary interface. DSM boot and network stability in a Wi-Fi-only configuration have not been verified. Connect at least one wired network adapter and retry.')
  while mshell_wifi_only; do
    if ! dialog --title "$(gettext tcrp 'A wired network interface is required')" --yes-label "$(gettext tcrp 'Retry')" --no-label "$(gettext tcrp 'Exit')" --yesno "$message" 0 0; then
      if [ -n "$locale_dir" ]; then
        rm -f "$locale_dir/$ucode/LC_MESSAGES/tcrp.mo"
        rmdir "$locale_dir/$ucode/LC_MESSAGES" "$locale_dir/$ucode" "$locale_dir" 2>/dev/null || true
      fi
      return 1
    fi
    sleep 2
  done
  if [ -n "$locale_dir" ]; then
    rm -f "$locale_dir/$ucode/LC_MESSAGES/tcrp.mo"
    rmdir "$locale_dir/$ucode/LC_MESSAGES" "$locale_dir/$ucode" "$locale_dir" 2>/dev/null || true
  fi
}
