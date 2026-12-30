#!/usr/bin/env python3
"""Destructive test of a newly created temporary loop device only.

Run on an isolated test host as root with a verified physical loader disk
argument. Never accepts an existing target device or image.
"""
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
from unittest import mock

if os.geteuid() != 0 or len(sys.argv) != 2:
    sys.exit("usage: sudo python3 test-disk-initialize-loop.py /dev/LOADER_DISK")
loader = os.path.realpath(sys.argv[1])
helper = pathlib.Path(__file__).with_name("disk-initialize-inventory.py")
spec = importlib.util.spec_from_file_location("disk_init", helper)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
original_inventory = mod.inventory

with tempfile.TemporaryDirectory(prefix="mshell-disk-init-loop-", dir="/dev/shm") as directory:
    image = os.path.join(directory, "fixture.img")
    with open(image, "xb") as f:
        f.truncate(256 * 1024 * 1024)
    loop = subprocess.check_output(["losetup", "--find", "--show", image], text=True).strip()
    try:
        actual = subprocess.check_output(["losetup", "--noheadings", "--output", "BACK-FILE", loop], text=True).strip()
        if os.path.realpath(actual) != os.path.realpath(image):
            raise RuntimeError("loop backing file mismatch")
        subprocess.run(["mkfs.ext4", "-F", "-E", "nodiscard", loop], check=True, capture_output=True)

        def fixture_inventory():
            data = original_inventory()
            sigs = json.loads(subprocess.check_output(["wipefs", "--json", "--no-act", loop], text=True)).get("signatures", [])
            sigs = [{**sig, "device": loop} for sig in sigs]
            st = os.stat(loop)
            data["disks"].append({"device": loop, "major_minor": "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev)),
                                  "diskseq": mod.disk_sequence(loop), "size": 256 * 1024 * 1024,
                                  "model": "temporary loop fixture", "serial": None, "transport": None,
                                  "partitions": [], "partition_identity": [], "signatures": sigs,
                                  "errors": [], "memberships": [], "unverified_raid": [],
                                  "pool_status": "unverified",
                                  "classification": mod.classify(sigs, [], [], [], [])})
            return data

        with mock.patch.object(mod, "inventory", fixture_inventory):
            out = io.StringIO()
            with mock.patch.object(sys, "argv", ["helper", "plan", loader, loop]), contextlib.redirect_stdout(out):
                mod.main()
            plan = os.path.join(directory, "plan.json")
            with open(plan, "x", encoding="utf-8") as f:
                f.write(out.getvalue())
            with mock.patch.object(sys, "argv", ["helper", "apply", loader, plan]):
                mod.main()
        remaining = json.loads(subprocess.check_output(["wipefs", "--json", "--no-act", loop], text=True))
        if remaining.get("signatures"):
            raise RuntimeError("fixture signature remains")
        print("temporary loop fixture: plan, apply and signature verification passed")
    finally:
        subprocess.run(["losetup", "--detach", loop], check=True)
