#!/usr/bin/env bash
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/mshell-cleanloader-test.XXXXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/upstream/include"
git -C "$T/upstream" init -q -b master
git -C "$T/upstream" config user.name test
git -C "$T/upstream" config user.email test@example.invalid
printf '%s\n' '{"default":"yes"}' > "$T/upstream/bundled-exts.json"
printf '%s\n' original > "$T/upstream/include/file.sh"
git -C "$T/upstream" add bundled-exts.json include/file.sh
git -C "$T/upstream" commit -qm initial
git clone -q --depth 1 --filter=blob:none "file://$T/upstream" "$T/home/redpill-load"
awk '/^function resetRedpillCheckout\(\)/{p=1} p{print} p && /^}/{exit}' "$ROOT/functions.sh" | sed "s|/home/tc|$T/home|g" > "$T/reset.sh"
. "$T/reset.sh"
sudo() { "$@"; }
awk() { if [ "${2:-}" = /proc/meminfo ]; then printf '%s\n' "${TEST_MEM_KB:-9999999}"; else command awk "$@"; fi; }
patchredpillload() { printf '%s\n' patched >> "$1"; }
printf '%s\n' '{"nvmesystem":"enabled","custom":"keep"}' > "$T/home/redpill-load/bundled-exts.json"
printf '%s\n' dirty > "$T/home/redpill-load/include/file.sh"
printf '%s\n' obsolete > "$T/home/redpill-load/generated"
printf '%s\n' keep > "$T/home/user.tgz"
resetRedpillCheckout
test ! -e "$T/home/redpill-load/generated"
grep -qx original "$T/home/redpill-load/include/file.sh"
grep -qx patched "$T/home/redpill-load/include/file.sh"
jq -e '.nvmesystem == "enabled" and .custom == "keep"' "$T/home/redpill-load/bundled-exts.json" >/dev/null
test "$(git -C "$T/home/redpill-load" remote get-url origin)" = "file://$T/upstream"
test "$(cat "$T/home/user.tgz")" = keep
echo 'PASS: offline fresh checkout, addon selection and unrelated archives'

git() {
  case " $* " in
    *' clone --quiet --no-hardlinks --no-local '*) echo 'simulated missing local objects' >&2; return 1 ;;
  esac
  command git "$@"
}
resetRedpillCheckout
unset -f git
jq -e '.nvmesystem == "enabled" and .custom == "keep"' "$T/home/redpill-load/bundled-exts.json" >/dev/null
echo 'PASS: missing local objects fall back to origin for the same revision'

printf '%s\n' '{"default":"upstream changed","new-addon":"new"}' > "$T/upstream/bundled-exts.json"
git -C "$T/upstream" add bundled-exts.json
git -C "$T/upstream" commit -qm upstream-update
awk '/^function gitdownload\(\)/{p=1} p{print} p && /^}/{exit}' "$ROOT/functions.sh" | sed "s|/home/tc|$T/home|g" > "$T/gitdownload.sh"
. "$T/gitdownload.sh"
git() { if [ "$1" = config ] && [ "${2:-}" = --global ]; then return 0; fi; command git "$@"; }
cecho() { :; }
rploaderver=1.4.7.5; DETOURBMI2_TEST_VERSION=1.4.7.0
gitdownload
unset -f git
test "$(git -C "$T/home/redpill-load" rev-parse HEAD)" = "$(git -C "$T/upstream" rev-parse HEAD)"
jq -e '.nvmesystem == "enabled" and .custom == "keep" and .["new-addon"] == "new" and (has("default") | not)' "$T/home/redpill-load/bundled-exts.json" >/dev/null
echo 'PASS: upstream update preserves user additions and deletions while adding new defaults'

git -C "$T/home/redpill-load" remote set-url origin "file://$T/missing-upstream"
if resetRedpillCheckout update; then echo 'FAIL: unavailable upstream accepted'; exit 1; fi
jq -e '.nvmesystem == "enabled" and .["new-addon"] == "new"' "$T/home/redpill-load/bundled-exts.json" >/dev/null
git -C "$T/home/redpill-load" remote set-url origin "file://$T/upstream"
echo 'PASS: remote clone failure retains existing checkout'

TEST_MEM_KB=1
if resetRedpillCheckout; then echo 'FAIL: insufficient RAM accepted'; exit 1; fi
jq -e '.nvmesystem == "enabled"' "$T/home/redpill-load/bundled-exts.json" >/dev/null
unset TEST_MEM_KB
echo 'PASS: insufficient RAM retains original checkout'

printf '%s\n' invalid > "$T/home/redpill-load/bundled-exts.json"
if resetRedpillCheckout; then echo 'FAIL: invalid manifest accepted'; exit 1; fi
test "$(cat "$T/home/redpill-load/bundled-exts.json")" = invalid
echo 'PASS: invalid selection retains original'

printf '%s\n' '{}' > "$T/home/redpill-load/bundled-exts.json"
printf '%s\n' preserved > "$T/home/redpill-load/generated"
mv() {
  case "$1" in "$T/home/.redpill-load.new."*) return 1;; esac
  command mv "$@"
}
if resetRedpillCheckout; then echo 'FAIL: activation failure accepted'; exit 1; fi
test "$(cat "$T/home/redpill-load/generated")" = preserved
echo 'PASS: failed activation restores original checkout'
