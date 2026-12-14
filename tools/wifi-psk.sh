#!/bin/sh
# Derive a WPA2 PSK from a passphrase on stdin without exposing it in argv.
set -eu
set +x
umask 077
ssid=${1:?SSID required}
tmp=
cleanup() { if [ -n "$tmp" ]; then rm -rf -- "$tmp"; fi; }
trap cleanup EXIT HUP INT TERM
if command -v wpa_passphrase >/dev/null 2>&1; then
    output=$(wpa_passphrase "$ssid")
else
    bundle=${MSHELL_WIFI_TOOLS_ARCHIVE:-/home/tc/tools/wifi-tools.tgz}
    expected=e0f47163ee3a0d983c019fffb9b8a9119bc61f3b5a8c3dd24656e5918f67a661
    [ -s "$bundle" ] && [ "$(sha256sum "$bundle" | awk '{print $1}')" = "$expected" ] || { echo 'Wi-Fi tools missing or invalid' >&2; exit 1; }
    tmp=$(mktemp -d /tmp/mshell-wifi-psk.XXXXXX) || exit 1
    tar -xzf "$bundle" -C "$tmp"
    [ -x "$tmp/lib/ld-musl-x86_64.so.1" ] && [ -x "$tmp/bin/wpa_passphrase" ] || exit 1
    output=$("$tmp/lib/ld-musl-x86_64.so.1" --library-path "$tmp/lib" "$tmp/bin/wpa_passphrase" "$ssid")
fi
psk=$(printf '%s\n' "$output" | sed -n 's/^[[:space:]]*psk=\([0-9a-fA-F]\{64\}\)$/\1/p')
unset output
[ "${#psk}" -eq 64 ] || { echo 'Could not derive WPA2 PSK' >&2; exit 1; }
printf '%s' "$psk" | tr 'A-F' 'a-f'
