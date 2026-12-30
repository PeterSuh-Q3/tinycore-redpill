#!/usr/bin/env python3
"""Exercise the actual disk menu jq filters against representative inventories."""
import json
import re
import subprocess
from pathlib import Path

menu = (Path(__file__).resolve().parents[1] / "menu_m.sh").read_text()
section = menu.split("function diskInitializeSelectPool()", 1)[1].split("function diskInitializeMenu()", 1)[0]
filters = []
for line in section.splitlines():
    start = re.search(r"\bjq\s+", line)
    quoted = list(re.finditer(r"'([^']+)'", line[start.end():])) if start else []
    programs = [q for q in quoted if q.group(1).startswith((".", "def ", "any("))]
    if programs:
        match = programs[0]
        options = line[start.end():start.end() + match.start()]
        args = []
        for kind, name in re.findall(r"--(argjson|arg)\s+(\w+)", options):
            args.extend(["--" + kind, name, "0" if kind == "argjson" else name])
        filters.append((args, match.group(1)))

disk = {"device": "/dev/sdb", "size": 85899345920, "model": None, "serial": None,
        "classification": {"initialization": "existing_layout_or_signatures",
                           "data_raid": "detected_pool_unverified"},
        "memberships": ["abc"], "unverified_raid": [], "raid_details": [{"uuid": "abc"}]}
group = {"uuid": "abc", "name": None, "level": "raid1", "expected": "2",
         "members": [{"disk": "/dev/sdb"}], "member_status": "incomplete"}
fixtures = [
    {"disks": [disk], "raid_groups": [group],
     "views": [{"vg_name": None, "kind": "data_or_unknown", "raid_uuids": ["abc"], "disks": ["/dev/sdb"]}]},
    {"disks": [], "raid_groups": [], "views": []},
    {"disks": [{**disk, "unverified_raid": [{"uuid": None}], "memberships": []}],
     "raid_groups": [{**group, "member_status": "unverified", "expected": None}],
     "views": [{"vg_name": "vg1", "kind": "system_candidate", "raid_uuids": ["abc"], "disks": ["/dev/sdb"]}]},
]
assert len(filters) >= 5, f"Only found {len(filters)} filters"
for number, (args, expression) in enumerate(filters, 1):
    for fixture in fixtures:
        if not fixture["views"] and "$i" in expression:
            continue  # The menu checks the count before invoking indexed view filters.
        data = fixture["views"] if expression.startswith(".[$i]") else fixture
        result = subprocess.run(["jq", "-r", *args, expression], input=json.dumps(data),
                                text=True, capture_output=True)
        if result.returncode not in (0, 1):
            raise SystemExit(f"Filter {number} failed: {result.stderr}\n{expression}")
validator = menu.split("function diskInitializeValidateJSON()", 1)[1].split("function diskInitializeMenu()", 1)[0]
validator = "function diskInitializeValidateJSON()" + validator
valid_disk = {**disk, "raid_details": [], "unverified_raid": [],
              "classification": {**disk["classification"], "system_or_swap_raid": "not_confirmed"}}
valid_group = {**group, "active_device": None, "vg_name": None}
inventory = {"version": 1, "disks": [valid_disk], "raid_groups": [valid_group],
             "views": fixtures[0]["views"]}
plan = {**inventory, "recovery": True, "scope": "individual"}
cases = [
    ("inventory", inventory, True), ("plan", plan, True),
    ("inventory", {**inventory, "disks": None}, False),
    ("inventory", {**inventory, "disks": [{**valid_disk, "size": "bad"}]}, False),
    ("inventory", {**inventory, "views": [None]}, False),
    ("inventory", {**inventory, "raid_groups": [{**valid_group, "member_status": "unknown"}]}, False),
    ("plan", {**plan, "disks": []}, False),
    ("plan", {**plan, "scope": "invalid"}, False),
    ("plan", {**plan, "recovery": False}, False),
]
import tempfile
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "input.json"
    for kind, data, expected in cases:
        path.write_text(json.dumps(data))
        result = subprocess.run(["bash", "-c", validator + '\ndiskInitializeValidateJSON "$1" "$2"',
                                 "test", kind, str(path)], capture_output=True)
        if (result.returncode == 0) != expected:
            raise SystemExit(f"Unexpected validation result for {kind}: {data}")
print(f"{len(filters)} jq filters and {len(cases)} schema cases passed")
