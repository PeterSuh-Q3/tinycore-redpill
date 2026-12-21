#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/mshell-netconsole-test.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/net/eth0" "$tmp/dev"
printf '%s\n' 'dsm netconsole=6665@192.0.2.2/eth0,6666@192.0.2.3/00:11:22:33:44:55' > "$tmp/cmdline"
touch "$tmp/netconsole.ko" "$tmp/calls"
export MSHELL_NETCONSOLE_CMDLINE="$tmp/cmdline" MSHELL_NETCONSOLE_SYSNET="$tmp/net"
export MSHELL_NETCONSOLE_MODULE_SYS="$tmp/module-loaded" MSHELL_NETCONSOLE_KO="$tmp/netconsole.ko"
export MSHELL_NETCONSOLE_LOG="$tmp/netconsole.log" MSHELL_NETCONSOLE_LOCK="$tmp/dev/lock"
export MSHELL_NETCONSOLE_WAIT=3 TEST_CALLS="$tmp/calls" TEST_NET="$tmp/net/eth0" PATH="$tmp/bin:$PATH"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >> "$TEST_CALLS"' 'exit "${TEST_INSMOD_RC:-0}"' > "$tmp/bin/insmod"
printf '%s\n' '#!/bin/sh' 'if [ "${TEST_READY_ON_SLEEP:-0}" = 1 ]; then printf "0x1003\n" > "$TEST_NET/flags"; printf "1\n" > "$TEST_NET/carrier"; fi' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/insmod" "$tmp/bin/sleep"
for file in "$root/functions.sh" "$root/functions_t.sh"; do
  awk '/cat >\/tmp\/netconsole-early.sh <<.NCEOF./ {p=1; next} p && /^NCEOF$/ {exit} p {print}' "$file" > "$tmp/early.sh"
  [ -s "$tmp/early.sh" ]
  sh -n "$tmp/early.sh"
  : > "$tmp/calls"; : > "$tmp/netconsole.log"
  printf '0x1002\n' > "$tmp/net/eth0/flags"; printf '0\n' > "$tmp/net/eth0/carrier"
  if sh "$tmp/early.sh"; then echo 'down interface accepted' >&2; exit 1; fi
  [ ! -s "$tmp/calls" ] && grep -q 'timed out waiting' "$tmp/netconsole.log"
  printf '0x1003\n' > "$tmp/net/eth0/flags"; printf '0\n' > "$tmp/net/eth0/carrier"
  if sh "$tmp/early.sh"; then echo 'no-carrier interface accepted' >&2; exit 1; fi
  [ ! -s "$tmp/calls" ]
  printf '0xbroken\n' > "$tmp/net/eth0/flags"; printf '1\n' > "$tmp/net/eth0/carrier"
  if sh "$tmp/early.sh"; then echo 'invalid flags accepted' >&2; exit 1; fi
  [ ! -s "$tmp/calls" ]
  : > "$tmp/netconsole.log"
  TEST_READY_ON_SLEEP=1 sh "$tmp/early.sh"
  [ "$(wc -l < "$tmp/calls" | tr -d ' ')" = 1 ] && grep -q 'module loaded' "$tmp/netconsole.log"
  [ ! -e "$tmp/dev/lock" ]
  : > "$tmp/calls"; : > "$tmp/netconsole.log"
  if TEST_INSMOD_RC=1 sh "$tmp/early.sh"; then echo 'module failure accepted' >&2; exit 1; fi
  [ "$(wc -l < "$tmp/calls" | tr -d ' ')" = 1 ] && grep -q 'module load failed' "$tmp/netconsole.log"
  : > "$tmp/calls"; mkdir "$tmp/module-loaded"
  sh "$tmp/early.sh"
  [ ! -s "$tmp/calls" ]
  rmdir "$tmp/module-loaded"
done
echo 'Netconsole NIC readiness tests passed'
