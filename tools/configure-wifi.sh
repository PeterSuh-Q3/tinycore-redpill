#!/bin/bash
# Interactive, local-only WPA2 Personal configuration.
set +x
set -euo pipefail
umask 077
cfg=${1:-user_config.json}
[ ! -L "$cfg" ] || cfg=$(readlink -f "$cfg")
command -v jq >/dev/null
read -r -p 'Wi-Fi SSID (empty disables Wi-Fi): ' ssid
tmp=$(mktemp "${cfg}.wifi.XXXXXX")
secret=$(mktemp)
trap 'rm -f "$tmp" "$secret"' EXIT
if [ -z "$ssid" ]; then
    jq 'del(.wifi)' "$cfg" > "$tmp"
else
    read -r -s -p 'Wi-Fi password: ' password
    printf '\n'
    printf '%s' "$password" > "$secret"
    unset password
    jq -n --arg ssid "$ssid" --rawfile password "$secret" 'if ($ssid|utf8bytelength)>32 or ($password|length)<8 or ($password|length)>63 or ($password|explode|any(. < 32 or . > 126)) or ($ssid|explode|any(. < 32 or . == 127)) then error("Invalid WPA2 credentials") else true end' >/dev/null
    pskfile=$(mktemp)
    trap 'rm -f "$tmp" "$secret" "$pskfile"' EXIT
    sh "${MSHELL_WIFI_PSK_TOOL:-$(dirname "$0")/wifi-psk.sh}" "$ssid" < "$secret" > "$pskfile"
    rm -f "$secret"
    jq --arg ssid "$ssid" --rawfile psk "$pskfile" '.wifi={ssid:$ssid,psk:$psk}' "$cfg" > "$tmp"
fi
mv "$tmp" "$cfg"
echo 'Wi-Fi configuration saved; rebuild the loader to apply.'
