#!/usr/bin/env python3
"""Exercise menu selection synchronization without touching disks."""
import json
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
menu = (root / "menu_m.sh").read_text()
function = "function diskInitializeSelectPool()" + menu.split(
    "function diskInitializeSelectPool()", 1)[1].split("function diskInitializeMenu()", 1)[0]
inventory = {
    "disks": [{"device": "/dev/sda", "size": 1024}, {"device": "/dev/sdb", "size": 1024},
              {"device": "/dev/sdc", "size": 1024}],
    "views": [{"vg_name": "vg1", "kind": "data_or_unknown",
               "raid_uuids": ["abc"], "disks": ["/dev/sda", "/dev/sdb"]}],
    "raid_groups": [{"uuid": "abc", "members": [{"disk": "/dev/sda"}, {"disk": "/dev/sdb"}]}],
}
with tempfile.TemporaryDirectory() as temp:
    directory = Path(temp)
    (directory / "inventory").write_text(json.dumps(inventory))
    # Select pool, toggle group, deselect first disk, select it again, accept.
    shell = function + '''
gettext() { printf '%s' "$2"; }
dlgmenuheight() { printf '%s' "$1"; }
dialog() {
  local n=0
  [ ! -f "$TEST_DIR/count" ] || read -r n <"$TEST_DIR/count"
  printf '%s\\n' "$((n+1))" >"$TEST_DIR/count"
  case "$n" in
    0) echo 0 >&2; return 0 ;;
    1) echo g0 >&2; return 0 ;;
    2) echo "$*" >"$TEST_DIR/group-on"; echo d0 >&2; return 0 ;;
    3) echo "$*" >"$TEST_DIR/partial"; echo d0 >&2; return 0 ;;
    4) echo "$*" >"$TEST_DIR/full"; return 3 ;;
    *) return 1 ;;
  esac
}
diskInitializeSelectPool "$TEST_DIR/inventory" /dev/loader "$TEST_DIR/selected"
'''
    import os
    subprocess.run(["bash", "-c", shell], env={**os.environ, "TEST_DIR": temp}, check=True)
    assert (directory / "selected").read_text().splitlines() == ["/dev/sda", "/dev/sdb"]
    assert "[X] RAID abc (2/2)" in (directory / "group-on").read_text()
    assert "[ ] RAID abc (1/2)" in (directory / "partial").read_text()
    assert "[X] RAID abc (2/2)" in (directory / "full").read_text()
print("Pool selection synchronization passed")
