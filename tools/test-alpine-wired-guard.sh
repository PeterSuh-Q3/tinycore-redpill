#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export MSHELL_WIFI_SYS_NET="$tmp/net"
mkdir -p "$MSHELL_WIFI_SYS_NET/wlan0/phy80211" "$tmp/bin"
. "$root/tools/alpine-wired-guard.sh"
mshell_wifi_only
mkdir -p "$MSHELL_WIFI_SYS_NET/enp1s0/device"
printf '1\n' > "$MSHELL_WIFI_SYS_NET/enp1s0/type"
if mshell_wifi_only; then echo 'wired NIC ignored' >&2; exit 1; fi
rm "$MSHELL_WIFI_SYS_NET/enp1s0/type"
rmdir "$MSHELL_WIFI_SYS_NET/enp1s0/device" "$MSHELL_WIFI_SYS_NET/enp1s0"
mkdir -p "$MSHELL_WIFI_SYS_NET/eth80/phy80211"
mshell_wifi_only
printf '{"general":{"ucode":"ko_KR"}}\n' > "$tmp/config.json"
export MSHELL_WIRED_GUARD_CONFIG="$tmp/config.json"
export MSHELL_WIRED_GUARD_LANG_ARCHIVE="$root/lang.tgz"
export TMPDIR="$tmp"
gettext() { printf '%s|%s|%s' "$LANGUAGE" "$TEXTDOMAINDIR" "$2"; }
dialog() { printf '%s\n' "$2" "$8"; return 1; }
result=$(mshell_wired_guard || true)
[[ "$result" == *'ko_KR|'*'A wired network interface is required'* ]] || { echo 'Saved locale not used' >&2; exit 1; }
if compgen -G "$tmp/mshell-wired-locale.*" >/dev/null; then echo 'Temporary catalog was not cleaned up' >&2; exit 1; fi
mkdir -p "$MSHELL_WIFI_SYS_NET/usb0/device"
printf '1\n' > "$MSHELL_WIFI_SYS_NET/usb0/type"
if mshell_wifi_only; then echo 'USB NIC ignored' >&2; exit 1; fi
echo 'wired guard detection passed'
