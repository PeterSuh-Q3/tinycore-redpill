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
mkdir -p "$MSHELL_WIFI_SYS_NET/usb0/device"
printf '1\n' > "$MSHELL_WIFI_SYS_NET/usb0/type"
if mshell_wifi_only; then echo 'USB NIC ignored' >&2; exit 1; fi
echo 'wired guard detection passed'
