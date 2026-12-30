#!/usr/bin/env python3
"""Exercise a DOS extended-partition fixture on a newly allocated loop only."""
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
from unittest import mock

if os.geteuid() != 0 or len(sys.argv) != 2:
    sys.exit("usage: sudo python3 test-disk-initialize-extended-loop.py /dev/LOADER")
loader = os.path.realpath(sys.argv[1])
spec = importlib.util.spec_from_file_location("disk_init", pathlib.Path(__file__).with_name("disk-initialize-inventory.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
real_inventory = mod.inventory
with tempfile.TemporaryDirectory(prefix="mshell-extended-fixture-", dir="/dev/shm") as directory:
    image = os.path.join(directory, "fixture.img")
    with open(image, "xb") as f:
        f.truncate(256 * 1024 * 1024)
    loop = subprocess.check_output(["losetup", "--find", "--show", "--partscan", image], text=True).strip()
    try:
        backing = subprocess.check_output(["losetup", "--noheadings", "--output", "BACK-FILE", loop], text=True).strip()
        if os.path.realpath(backing) != os.path.realpath(image):
            raise RuntimeError("fixture loop backing mismatch")
        layout = "label: dos\nunit: sectors\n\nstart=2048,size=450000,type=f\nstart=4096,size=200000,type=83\n"
        subprocess.run(["sfdisk", "--no-reread", loop], input=layout, text=True, capture_output=True, check=True)
        ext, logical = loop + "p1", loop + "p5"
        if not (os.path.exists(ext) and os.path.exists(logical)):
            subprocess.run(["partx", "--add", loop], check=True, capture_output=True)
        for _ in range(20):
            if os.path.exists(ext) and os.path.exists(logical):
                break
            time.sleep(.1)
        subprocess.run(["mkfs.ext4", "-F", "-E", "nodiscard", logical], check=True, capture_output=True)

        def fixture_inventory():
            data = real_inventory()
            signatures = []
            for path in [loop, ext, logical]:
                found = json.loads(subprocess.check_output(["wipefs", "--json", "--no-act", path], text=True)).get("signatures", [])
                signatures.extend({**sig, "device": path} for sig in found)
            st = os.stat(loop)
            data["disks"].append({"device": loop, "major_minor": "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev)), "diskseq": mod.disk_sequence(loop), "size": 256 * 1024 * 1024, "model": "extended fixture", "serial": None, "transport": None, "partitions": [ext, logical], "partition_identity": [], "signatures": signatures, "errors": [], "memberships": [], "unverified_raid": [], "pool_status": "unverified", "classification": mod.classify(signatures, [ext, logical], [], [], [])})
            return data

        with mock.patch.object(mod, "inventory", fixture_inventory):
            out = io.StringIO()
            with mock.patch.object(sys, "argv", ["helper", "recovery-plan", loader, loop]), contextlib.redirect_stdout(out):
                mod.main()
            plan = os.path.join(directory, "plan.json")
            with open(plan, "x", encoding="utf-8") as f:
                f.write(out.getvalue())
            with mock.patch.object(sys, "argv", ["helper", "recovery-apply", loader, plan]):
                mod.main()
        print("verified extended container and logical partition wiped successfully")
    finally:
        subprocess.run(["losetup", "--detach", loop], check=True)
