#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/mshell-monitor-ip-test.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
userconfigfile="$tmp/user_config.json"
for file in "$root/functions.sh" "$root/functions_t.sh"; do
  eval "$(sed -n '/^function monitor_static_address() {/,/^function getip() {/p' "$file" | sed '$d')"
  printf '%s\n' '{"ipsettings":[{"ipiface":"eth0","ipset":"static","ipaddr":"192.0.2.10/24"}]}' > "$userconfigfile"
  [ "$(monitor_ip_label eth0 192.0.2.10)" = '192.0.2.10 (Static)' ]
  [ "$(monitor_ip_label eth1 192.0.2.11)" = '192.0.2.11 (Dynamic)' ]
  [ "$(monitor_ip_label eth0 192.0.2.12)" = '192.0.2.12 (Dynamic)' ]
  [ -z "$(monitor_ip_label eth0 '')" ]
  printf '%s\n' '{"ipsettings":{"ipiface":"eth0","ipset":"static","ipaddr":"192.0.2.10/24"}}' > "$userconfigfile"
  [ "$(monitor_ip_label eth0 192.0.2.10)" = '192.0.2.10 (Static)' ]
done
echo 'Monitor static and dynamic labels passed'
