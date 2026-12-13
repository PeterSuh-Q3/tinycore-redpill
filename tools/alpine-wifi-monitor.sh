#!/bin/sh
# Alpine monitor Wi-Fi worker. Credentials and downloaded tools stay in /run.
set -u
umask 077
mode=${1:-}
config=${2:-/home/tc/user_config.json}
run=${MSHELL_ALPINE_WIFI_RUN:-/run/mshell-alpine-wifi}
sysnet=${MSHELL_WIFI_SYS_NET:-/sys/class/net}
archive_url=https://raw.githubusercontent.com/PeterSuh-Q3/tcrp-addons/main/wifi-tools/releases/wifi-tools.tgz
archive_sha=e0f47163ee3a0d983c019fffb9b8a9119bc61f3b5a8c3dd24656e5918f67a661

status() {
    found=0
    for phy in "$sysnet"/*/phy80211; do
        [ -e "$phy" ] || continue
        iface=${phy%/phy80211}; iface=${iface##*/}
        case "$iface" in p2p*) continue;; esac
        found=1
        driver=$(readlink "$sysnet/$iface/device/driver" 2>/dev/null); driver=${driver##*/}
        [ -n "$driver" ] || driver=unknown
        ipaddr=$(ip -4 addr show dev "$iface" 2>/dev/null | awk '$1 == "inet" {print $2; exit}')
        [ -n "$ipaddr" ] || ipaddr=none
        if [ "$ipaddr" = none ]; then
            display_ip=$ipaddr
        else
            display_ip=$(printf '\033[1;32m%s\033[0m' "$ipaddr")
        fi
        link=$(iw dev "$iface" link 2>/dev/null | sed -n 's/^[[:space:]]*SSID: //p' | head -1 | tr -d '\r\n\033')
        if [ -n "$link" ]; then
            printf 'Wi-Fi   : %s (%s), AP: %s, IP: %s\n' "$iface" "$driver" "$link" "$display_ip"
        else
            state=$(cat "$sysnet/$iface/operstate" 2>/dev/null || true)
            printf 'Wi-Fi   : %s (%s), %s, IP: %s\n' "$iface" "$driver" "${state:-disconnected}" "$display_ip"
        fi
    done
    if [ "$found" -eq 1 ] && [ "${ipaddr:-none}" = none ] && [ -r "$run.status" ]; then
        worker_state=$(cat "$run.status" 2>/dev/null | tr -d '\r\n\033')
        [ -z "$worker_state" ] || printf 'Wi-Fi status: %s\n' "$worker_state"
    fi
    if [ "$found" -eq 0 ] && [ -r "$config" ] && jq -e '.wifi != null' "$config" >/dev/null 2>&1; then
        printf 'Wi-Fi   : no wireless interface detected\n'
    fi
    [ "$found" -eq 0 ] || return 0
    return 0
}

write_state() { printf '%s\n' "$1" > "$run.status"; chmod 0644 "$run.status"; }

worker() {
    [ "$(id -u)" -eq 0 ] || exit 1
    mkdir -p "$run" || exit 1
    chmod 0700 "$run"
    mkdir "$run/lock" 2>/dev/null || exit 0
    trap 'rmdir "$run/lock" 2>/dev/null || true' EXIT HUP INT TERM
    jq -e '(.wifi.ssid|type)=="string" and (.wifi.ssid|utf8bytelength)>0 and (.wifi.ssid|utf8bytelength)<=32 and (.wifi.password|type)=="string" and (.wifi.password|length)>=8 and (.wifi.password|length)<=63' "$config" >/dev/null 2>&1 || { write_state 'No valid Wi-Fi configuration'; exit 0; }
    iface=
    for phy in "$sysnet"/*/phy80211; do
        [ -e "$phy" ] || continue
        iface=${phy%/phy80211}; iface=${iface##*/}
        case "$iface" in p2p*) iface=; continue;; esac
        break
    done
    [ -n "$iface" ] || { write_state 'No Wi-Fi interface'; exit 0; }
    command -v iw >/dev/null 2>&1 || { write_state 'Wi-Fi inspection tool unavailable'; exit 1; }
    if ! iw dev "$iface" link 2>/dev/null | grep -q '^Connected to '; then
    if ps 2>/dev/null | grep -E "[w]pa_supplicant.*(-i[ =]*${iface}|-i${iface})" >/dev/null; then
        write_state 'Existing Wi-Fi manager; not changed'; exit 0
    fi
    if command -v wpa_supplicant >/dev/null 2>&1 && command -v wpa_passphrase >/dev/null 2>&1; then
        wpa=$(command -v wpa_supplicant); passphrase=$(command -v wpa_passphrase); loader=
    else
        bundle="$run/wifi-tools.tgz"
        if [ ! -s "$bundle" ] || [ "$(sha256sum "$bundle" | awk '{print $1}')" != "$archive_sha" ]; then
            write_state 'Preparing Wi-Fi tools'
            bundled_tools=/home/tc/tools/wifi-tools.tgz
            if [ -s "$bundled_tools" ] && [ "$(sha256sum "$bundled_tools" | awk '{print $1}')" = "$archive_sha" ]; then
                cp "$bundled_tools" "$bundle.tmp" || { write_state 'Could not stage bundled Wi-Fi tools'; exit 1; }
            else
                curl -fsSL --connect-timeout 10 --max-time 90 "$archive_url" -o "$bundle.tmp" || { write_state 'Wi-Fi tools unavailable (network required)'; exit 1; }
            fi
            [ "$(sha256sum "$bundle.tmp" | awk '{print $1}')" = "$archive_sha" ] || { rm -f "$bundle.tmp"; write_state 'Wi-Fi tools checksum mismatch'; exit 1; }
            mv -f "$bundle.tmp" "$bundle"
        fi
        mkdir -p "$run/tools"
        tar -xzf "$bundle" -C "$run/tools" || { write_state 'Wi-Fi tools extraction failed'; exit 1; }
        loader="$run/tools/lib/ld-musl-x86_64.so.1"
        wpa="$run/tools/bin/wpa_supplicant"; passphrase="$run/tools/bin/wpa_passphrase"
        [ -x "$loader" ] && [ -x "$wpa" ] && [ -x "$passphrase" ] || { write_state 'Wi-Fi tools incomplete'; exit 1; }
    fi
    ssid=$(jq -r '.wifi.ssid' "$config")
    ssid_hex=$(printf '%s' "$ssid" | od -An -tx1 | tr -d ' \n')
    if [ -n "$loader" ]; then
        psk=$(jq -r '.wifi.password' "$config" | "$loader" --library-path "$run/tools/lib" "$passphrase" "$ssid" | sed -n 's/^[[:space:]]*psk=\([0-9a-f]\{64\}\)$/\1/p')
    else
        psk=$(jq -r '.wifi.password' "$config" | "$passphrase" "$ssid" | sed -n 's/^[[:space:]]*psk=\([0-9a-f]\{64\}\)$/\1/p')
    fi
    [ "${#psk}" -eq 64 ] || { write_state 'Wi-Fi credential preparation failed'; exit 1; }
    printf 'ctrl_interface=%s/ctrl\nupdate_config=0\nnetwork={\n ssid=%s\n scan_ssid=1\n key_mgmt=WPA-PSK\n psk=%s\n}\n' "$run" "$ssid_hex" "$psk" > "$run/wpa.conf"
    unset psk
    chmod 0600 "$run/wpa.conf"
    ip link set dev "$iface" up || { write_state 'Wi-Fi interface could not be enabled'; exit 1; }
    write_state 'Connecting'
    if [ -n "$loader" ]; then
        "$loader" --library-path "$run/tools/lib" "$wpa" -B -D nl80211 -i "$iface" -c "$run/wpa.conf" -P "$run/wpa.pid" >/dev/null 2>&1 || { write_state 'Wi-Fi authentication service failed'; exit 1; }
    else
        "$wpa" -B -D nl80211 -i "$iface" -c "$run/wpa.conf" -P "$run/wpa.pid" >/dev/null 2>&1 || { write_state 'Wi-Fi authentication service failed'; exit 1; }
    fi
    count=0
    while [ "$count" -lt 30 ]; do
        if iw dev "$iface" link 2>/dev/null | grep -q '^Connected to '; then break; fi
        sleep 2; count=$((count + 1))
    done
    [ "$count" -lt 30 ] || { write_state 'Wi-Fi authentication timed out'; exit 1; }
    fi
    if ip -4 addr show dev "$iface" 2>/dev/null | grep -q 'inet '; then write_state 'Connected'; exit 0; fi
    if ps 2>/dev/null | awk -v iface="$iface" '{for(i=1;i<=NF;i++){cmd=$i;sub(/^.*\//,"",cmd); if(cmd=="dhcpcd"||cmd=="NetworkManager"||cmd=="systemd-networkd") found=1; if(cmd=="udhcpc"||cmd=="dhclient") for(j=i+1;j<=NF;j++) if($j==iface||$j=="-i" iface||$j=="--interface=" iface) found=1}} END {exit !found}'; then
        write_state 'Connected; existing DHCP manager'; exit 0
    fi
    # Address-only DHCP hook: retain any existing default route and DNS.
    cat > "$run/udhcpc-hook" <<'HOOK'
#!/bin/sh
case "$1" in
  deconfig)
    ifconfig "$interface" 0.0.0.0 || exit 1
    ;;
  bound|renew)
    [ -n "${ip:-}" ] || exit 1
    ifconfig "$interface" "$ip" netmask "${subnet:-255.255.255.0}" up || exit 1
    if ! ip route show default | grep -q .; then
      set -- ${router:-}; [ -z "${1:-}" ] || ip route add default via "$1" dev "$interface" || true
      if ! grep -q '^nameserver[[:space:]]' /etc/resolv.conf 2>/dev/null && [ -n "${dns:-}" ]; then
        for server in $dns; do printf 'nameserver %s\n' "$server"; done >> /etc/resolv.conf
      fi
    fi
    ;;
esac
HOOK
    chmod 0700 "$run/udhcpc-hook"
    /sbin/udhcpc -i "$iface" -p "$run/udhcpc.pid" -s "$run/udhcpc-hook" -b >/dev/null 2>&1 || { write_state 'Connected; DHCP could not start'; exit 1; }
    write_state 'Connected; requesting IP'
}

case "$mode" in
    status) status ;;
    start) worker ;;
    *) echo 'usage: alpine-wifi-monitor.sh start|status [config]' >&2; exit 2 ;;
esac
