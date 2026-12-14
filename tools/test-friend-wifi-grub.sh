#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/mshell-friend-grub-test.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
sed -n '/^function tcrpfriendentry()/,/^function xtcrpconfigureentry()/p' "$repo/functions.sh" | sed '$d' > "$tmp/functions.sh"
source "$tmp/functions.sh"
psk=$(printf '%064d' 0)
jq -n --arg psk "$psk" '{wifi:{ssid:"example",psk:$psk}}' > "$tmp/config.json"
printf 'firmware' | gzip -c > "$tmp/firmwarewifi.cpio.gz"
(cd "$tmp" && sha256sum firmwarewifi.cpio.gz > firmwarewifi.cpio.gz.sha256)
mshell_friend_wifi_entry_ready "$tmp/config.json" "$tmp"
MODEL=DS920p BUILD=7.4 smallfixnumber=0 DMPM=EUDEV MDLNAME=all-modules MLMETHOD=PML rploaderver=1 usbpart3uuid=1234-5678
entry=$(tcrpfriendentry 1)
[[ "$entry" == *'initrd /initrd-friend /firmwarewifi.cpio.gz'* ]]
[[ "$entry" == *'mshell.friend_wifi=1'* ]]
[[ "$(printf '%s\n' "$entry" | grep -c '^menuentry ')" == 1 ]]
wired=$(tcrpfriendentry 0)
[[ "$wired" == *'initrd /initrd-friend'* ]]
[[ "$wired" != *'firmwarewifi.cpio.gz'* ]]
[[ "$wired" != *'mshell.friend_wifi=1'* ]]
[[ "$(tcrpfriendentry)" == "$wired" ]]
[[ "$(printf '%s\n' "$entry" | head -n 1)" == "menuentry 'Tiny Core Friend Wi-Fi "* ]]
[[ "$(printf '%s\n' "$wired" | head -n 1)" == "menuentry 'Tiny Core Friend DS920p "* ]]
printf 'corrupt' >> "$tmp/firmwarewifi.cpio.gz"
if mshell_friend_wifi_entry_ready "$tmp/config.json" "$tmp"; then echo 'corrupt firmware accepted' >&2; exit 1; fi
jq -n --arg psk "$psk" '{wifi:{ssid:"",psk:$psk}}' > "$tmp/config.json"
if mshell_friend_wifi_entry_ready "$tmp/config.json" "$tmp"; then echo 'invalid Wi-Fi config accepted' >&2; exit 1; fi
jq -n --arg psk "$psk" '{wifi:{ssid:"example",psk:$psk}}' > "$tmp/config.json"
mkdir "$tmp/source" "$tmp/target"
test_root=$tmp
sudo() { "$@"; }
if [ -n "${MSHELL_WIFI_REAL_BASE:-}" ]; then
  mkdir "$tmp/real-target"
  MSHELL_FRIEND_WIFI_BASE_URL="file://${MSHELL_WIFI_REAL_BASE}" mshell_friend_wifi_prepare_archive "$tmp/config.json" "$tmp/real-target"
  mshell_friend_wifi_entry_ready "$tmp/config.json" "$tmp/real-target"
  echo 'real FRIEND Wi-Fi pack staging passed'
fi
printf 'new firmware' | gzip -c > "$tmp/source/firmwarewifi.cpio.gz"
(cd "$tmp/source" && sha256sum firmwarewifi.cpio.gz > firmwarewifi.cpio.gz.sha256)
curl() {
  local url= dest= arg
  while [ "$#" -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in -o) dest="$1"; shift;; *firmwarewifi.cpio.gz*) url="$arg";; esac
  done
  [ -n "$url" ] && [ -n "$dest" ] || return 1
  cp "$test_root/source/${url##*/}" "$dest"
}
mshell_friend_wifi_prepare_archive "$tmp/config.json" "$tmp/target"
mshell_friend_wifi_entry_ready "$tmp/config.json" "$tmp/target"
cmp "$tmp/source/firmwarewifi.cpio.gz" "$tmp/target/firmwarewifi.cpio.gz"
printf 'broken' > "$tmp/source/firmwarewifi.cpio.gz"
printf 'broken' > "$tmp/target/firmwarewifi.cpio.gz"
if mshell_friend_wifi_prepare_archive "$tmp/config.json" "$tmp/target"; then echo 'invalid remote pack accepted' >&2; exit 1; fi
cmp -s "$repo/functions.sh" "$repo/functions_t.sh"
echo 'FRIEND Wi-Fi GRUB entry tests passed'
