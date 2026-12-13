#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
task_tmp=$(mktemp -d /tmp/mshell-wifi-test.XXXXXX)
trap 'rm -rf "$task_tmp"' EXIT
mkdir -p "$task_tmp/sys/wlan0/phy80211" "$task_tmp/sys/wlan0/device" "$task_tmp/bin"
ln -s /drivers/brcmfmac "$task_tmp/sys/wlan0/device/driver"
printf '%s\n' down > "$task_tmp/sys/wlan0/operstate"
cat > "$task_tmp/bin/ip" <<'EOF'
#!/bin/sh
[ "${TEST_CONNECTED:-0}" = 1 ] && printf '    inet 192.168.45.191/24 scope global wlan0\n'
exit 0
EOF
cat > "$task_tmp/bin/iw" <<'EOF'
#!/bin/sh
if [ "${TEST_CONNECTED:-0}" = 1 ]; then printf 'Connected to 00:11:22:33:44:55\n\tSSID: Example AP\n'; else echo 'Not connected.'; fi
EOF
chmod 755 "$task_tmp/bin/ip" "$task_tmp/bin/iw"
export PATH="$task_tmp/bin:$PATH" MSHELL_WIFI_SYS_NET="$task_tmp/sys" MSHELL_ALPINE_WIFI_RUN="$task_tmp/runtime"
output=$(sh "$root/tools/alpine-wifi-monitor.sh" status)
[[ "$output" == *'wlan0 (brcmfmac), down, IP: none'* ]]
export TEST_CONNECTED=1
output=$(sh "$root/tools/alpine-wifi-monitor.sh" status)
[[ "$output" == *"AP: Example AP, IP: "*$'\033[1;32m192.168.45.191/24\033[0m'* ]]
printf '%s\n' 'Connecting' > "$task_tmp/runtime.status"
export TEST_CONNECTED=0
output=$(sh "$root/tools/alpine-wifi-monitor.sh" status)
[[ "$output" == *'Wi-Fi status: Connecting'* ]]
export TEST_CONNECTED=1
output=$(sh "$root/tools/alpine-wifi-monitor.sh" status)
[[ "$output" != *'Wi-Fi status: Connecting'* ]]
bash -n "$root/functions.sh" "$root/functions_t.sh"
sh -n "$root/tools/alpine-wifi-monitor.sh"
cmp -s "$root/functions.sh" "$root/functions_t.sh"
echo 'Alpine Wi-Fi monitor display tests passed'
