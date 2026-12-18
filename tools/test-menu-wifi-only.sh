#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
task_tmp=$(mktemp -d)
trap 'rm -rf "$task_tmp"' EXIT
# Load only the helper, not the interactive menu.
eval "$(sed -n '/^function wifi_only_network() {/,/^}/p' "$root/menu.sh")"
. "$root/tools/alpine-wired-guard.sh"
export MSHELL_WIFI_SYS_NET="$task_tmp/net"
mkdir -p "$MSHELL_WIFI_SYS_NET/lo"
if wifi_only_network; then echo 'No NIC incorrectly classified' >&2; exit 1; fi
mkdir -p "$MSHELL_WIFI_SYS_NET/wlan0/phy80211"
wifi_only_network
mkdir -p "$MSHELL_WIFI_SYS_NET/eth0/device"
printf '1\n' > "$MSHELL_WIFI_SYS_NET/eth0/type"
if wifi_only_network; then echo 'Ethernet incorrectly skipped' >&2; exit 1; fi
mkdir -p "$MSHELL_WIFI_SYS_NET/eth80/phy80211"
wifi_only_network && { echo 'Ethernet ignored' >&2; exit 1; }
echo 'Wi-Fi-only detection passed'
