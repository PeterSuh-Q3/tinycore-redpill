#!/usr/bin/env bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MENU="${MSHELL_TEST_MENU:-$ROOT/menu_m.sh}"
T="$(mktemp -d "${TMPDIR:-/tmp}/nvmesystem-guidance.XXXXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/redpill-load"
for fn in setNvmeSystemAddon reconcileNvmeSystemMenu prepareNvmeSystemSources nvmeSystemMenuEnabled onlyNvmeDataDisks offerNvmeSystemBeforeBuild; do
  awk -v start="function ${fn}()" '$0 == start " {" {p=1} p{print} p && /^}/{exit}' "$MENU" | sed "s|/home/tc|$T|g" >> "$T/functions.sh"
done
. "$T/functions.sh"
readConfigKey() { printf '%s\n' "$CONFIG_FLAG"; }
lsblk() { [ "${LSBLK_FAIL:-0}" = 0 ] || return 1; printf '%s\n' "$DISKS"; }
gettext() { printf '%s' "$2"; }
backtitle() { printf pilot; }
dialog() { DIALOG_CALLS=$((DIALOG_CALLS + 1)); return "$DIALOG_RESULT"; }
build-pre-option() { [ "$1" = f ]; MENU_OPENED=1; }

CONFIG_FLAG=true
printf '%s\n' '{"other":"keep"}' > "$T/redpill-load/bundled-exts.json"
reconcileNvmeSystemMenu
jq -e '.nvmesystem and .other == "keep"' "$T/redpill-load/bundled-exts.json" >/dev/null
CONFIG_FLAG=false
printf '%s\n' '{"other":"keep"}' > "$T/redpill-load/bundled-exts.json"
reconcileNvmeSystemMenu
jq -e 'has("nvmesystem") | not' "$T/redpill-load/bundled-exts.json" >/dev/null
printf '%s\n' 'invalid' > "$T/redpill-load/bundled-exts.json"
CONFIG_FLAG=true
if reconcileNvmeSystemMenu; then echo 'FAIL: invalid JSON accepted'; exit 1; fi
[ "$(cat "$T/redpill-load/bundled-exts.json")" = invalid ]

CONFIG_FLAG=false; loaderdisk_raw=sda; MSHELL_DOCKER_BUILDER=0
DISKS=$'sda disk usb\nnvme0n1 disk nvme\nsr0 rom sata\nloop0 loop'
onlyNvmeDataDisks || { echo 'FAIL: NVMe-only data not detected'; exit 1; }
DISKS=$'sda disk usb\nnvme0n1 disk nvme\nsdb disk sata'
if onlyNvmeDataDisks; then echo 'FAIL: mixed storage accepted'; exit 1; fi
DISKS=$'sda disk usb'
if onlyNvmeDataDisks; then echo 'FAIL: no data disks accepted'; exit 1; fi
DISKS=$'nvme0n1 disk nvme'
if onlyNvmeDataDisks; then echo 'FAIL: unknown loader accepted'; exit 1; fi
loaderdisk_raw=nvme0n1; DISKS=$'nvme0n1 disk nvme\nnvme0n2 disk nvme'
onlyNvmeDataDisks || { echo 'FAIL: separate NVMe namespace not detected'; exit 1; }
MSHELL_DOCKER_BUILDER=1
if onlyNvmeDataDisks; then echo 'FAIL: Docker host inspected'; exit 1; fi
MSHELL_DOCKER_BUILDER=0; LSBLK_FAIL=1
if onlyNvmeDataDisks; then echo 'FAIL: failed lsblk accepted'; exit 1; fi
LSBLK_FAIL=0

printf '%s\n' '{}' > "$T/redpill-load/bundled-exts.json"
DIALOG_CALLS=0; DIALOG_RESULT=0; MENU_OPENED=0
offerNvmeSystemBeforeBuild
[ "$DIALOG_CALLS" -eq 1 ] && [ "$MENU_OPENED" -eq 1 ]
DIALOG_CALLS=0; DIALOG_RESULT=1; MENU_OPENED=0
if offerNvmeSystemBeforeBuild; then echo 'FAIL: declined prompt opened menu'; exit 1; fi
[ "$DIALOG_CALLS" -eq 1 ] && [ "$MENU_OPENED" -eq 0 ]
printf '%s\n' '{"nvmesystem":"present"}' > "$T/redpill-load/bundled-exts.json"
DIALOG_CALLS=0
if offerNvmeSystemBeforeBuild; then echo 'FAIL: enabled addon was prompted'; exit 1; fi
[ "$DIALOG_CALLS" -eq 0 ]

# Exercise the real submenu against isolated JSON files with dialog input
# simulated. Neither the loader config nor the live addon list is touched.
awk '/^function build-pre-option\(\)/{p=1} p && /^function dtsmapping\(\)/{exit} p{print}' "$MENU" | sed "s|/home/tc/redpill-load|$T/redpill-load|g" > "$T/submenu.sh"
. "$T/submenu.sh"
printf '%s\n' '{"general":{"nvmesystem":"false","devmod":"DDSML","modulename":"all-modules","mlmethod":"IML"}}' > "$T/config.json"
printf '%s\n' '{}' > "$T/redpill-load/bundled-exts.json"
mkdir -p "$T/ui"
TMP_PATH="$T/ui"; tz=ZZ; MSGZZ06=a; MSGZZ01=b; MSGZZ52=c; MSGZZ132=e; MSGZZ57=f; MSGZZ255=i
SSDBAY=1X1; DMPM=DDSML; MDLNAME=all-modules; MLMETHOD=IML; drmmode=pilot
readConfigKey() { jq -r --arg s "$1" --arg k "$2" '.[$s][$k] // empty' "$T/config.json"; }
writeConfigKey() { jq --arg s "$1" --arg k "$2" --arg v "$3" '.[$s][$k]=$v' "$T/config.json" > "$T/config.tmp" && mv "$T/config.tmp" "$T/config.json"; }
notify_config_saved() { :; }
dlgmenuheight() { printf 10; }
mshellDetourBmi2ModeCandidate() { return 1; }
dialog() {
  case " $* " in
    *' --yesno '*) return 0 ;;
    *' --menu '*) MENU_COUNT=$((MENU_COUNT + 1)); if [ "$MENU_COUNT" -eq 1 ]; then printf f >&2; else printf z >&2; fi ;;
  esac
}
MENU_COUNT=0
build-pre-option f
[ "$(readConfigKey general nvmesystem)" = true ]
jq -e 'has("nvmesystem")' "$T/redpill-load/bundled-exts.json" >/dev/null
[ "$(readConfigKey general devmod)" = EUDEV ]
# Clone reset: entering the submenu restores the saved selection and shows it.
printf '%s\n' '{}' > "$T/redpill-load/bundled-exts.json"
dialog() { case " $* " in *' --menu '*) printf z >&2;; esac; }
build-pre-option
[ "$nvmeaction" = Enabled ]
jq -e 'has("nvmesystem")' "$T/redpill-load/bundled-exts.json" >/dev/null
dialog() {
  case " $* " in
    *' --menu '*) MENU_COUNT=$((MENU_COUNT + 1)); if [ "$MENU_COUNT" -eq 1 ]; then printf f >&2; else printf z >&2; fi ;;
  esac
}
MENU_COUNT=0
build-pre-option f
[ "$(readConfigKey general nvmesystem)" = false ]
jq -e 'has("nvmesystem") | not' "$T/redpill-load/bundled-exts.json" >/dev/null

# A failed build removes the checkout. Keep the saved selection and allow
# submenu changes without inventing an incomplete bundled-exts.json.
mv "$T/redpill-load" "$T/cleaned-redpill-load"
writeConfigKey general nvmesystem true
nvmeSystemMenuEnabled
reconcileNvmeSystemMenu
setNvmeSystemAddon disable
[ ! -e "$T/redpill-load" ]
MENU_COUNT=0
build-pre-option f
[ "$(readConfigKey general nvmesystem)" = false ]
[ ! -e "$T/redpill-load" ]
MENU_COUNT=0
build-pre-option f
[ "$(readConfigKey general nvmesystem)" = true ]
[ ! -e "$T/redpill-load" ]
gitclone() { mkdir -p "$T/redpill-load"; printf '%s\n' '{"other":"keep"}' > "$T/redpill-load/bundled-exts.json"; }
prepareNvmeSystemSources
reconcileNvmeSystemMenu
jq -e '.nvmesystem and .other == "keep"' "$T/redpill-load/bundled-exts.json" >/dev/null
mv "$T/redpill-load" "$T/recloned-redpill-load"
gitclone() { return 1; }
if prepareNvmeSystemSources; then echo 'FAIL: clone failure accepted'; exit 1; fi
[ "$(readConfigKey general nvmesystem)" = true ]
mkdir "$T/redpill-load"
if prepareNvmeSystemSources; then echo 'FAIL: missing manifest accepted'; exit 1; fi
printf '%s\n' invalid > "$T/redpill-load/bundled-exts.json"
if prepareNvmeSystemSources; then echo 'FAIL: invalid manifest accepted'; exit 1; fi
echo 'PASS: saved selection, cleanup/reclone, error handling, disk detection and submenu'
