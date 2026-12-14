#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/mshell-wifi-psk-staging.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/rd/addons" "$tmp/rd/exts/wifi-tools"
printf fixture > "$tmp/rd/exts/wifi-tools/wifi-tools.tgz"
psk=$(printf '%064d' 0)
jq -n --arg psk "$psk" '{wifi:{ssid:"Example",psk:$psk}}' > "$tmp/config.json"
rdtemp="$tmp/rd" userconfigfile="$tmp/config.json"
sudo() { "$@"; }
stage() {
  source <(sed -n '/# Encode SSID and validate the stored derived PSK/,/# Patch synoinfo.conf/p' "$repo/functions.sh" | sed '$d')
}
stage
grep -q '^ ssid=4578616d706c65$' "$rdtemp/addons/mshell-wifi.conf"
grep -q "^ psk=$psk$" "$rdtemp/addons/mshell-wifi.conf"
! grep -q 'password=' "$rdtemp/addons/mshell-wifi.conf"
jq '.wifi.psk="not-a-psk"' "$userconfigfile" > "$tmp/invalid"
mv "$tmp/invalid" "$userconfigfile"
if stage; then echo 'Invalid PSK was accepted' >&2; exit 1; fi
jq '.wifi={ssid:"Example",password:"legacy-password"}' "$userconfigfile" > "$tmp/legacy"
mv "$tmp/legacy" "$userconfigfile"
if stage; then echo 'Legacy plaintext credential was accepted' >&2; exit 1; fi
echo 'Wi-Fi PSK addon staging tests passed'
