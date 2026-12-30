#!/usr/bin/env python3
"""Exercise group initialization using only newly created loop-backed RAID1."""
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

if os.geteuid() or len(sys.argv) != 2:
    sys.exit("usage: sudo python3 test-disk-initialize-raid-loop.py /dev/LOADER")
loader = os.path.realpath(sys.argv[1])
spec = importlib.util.spec_from_file_location("disk_init", pathlib.Path(__file__).with_name("disk-initialize-inventory.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
real_inventory = mod.inventory
md = "/dev/md99"
if os.path.exists(md) or os.path.exists("/sys/class/block/md99"):
    sys.exit("test array name already in use")

with tempfile.TemporaryDirectory(prefix="mshell-raid-fixture-", dir="/dev/shm") as directory:
    loops = []
    active = False
    try:
        for i in range(2):
            image = os.path.join(directory, "fixture%d.img" % i)
            with open(image, "xb") as file:
                file.truncate(128 * 1024 * 1024)
            loop = subprocess.check_output(["losetup", "--find", "--show", image], text=True).strip()
            loops.append(loop)
            backing = subprocess.check_output(["losetup", "--noheadings", "--output", "BACK-FILE", loop], text=True).strip()
            if os.path.realpath(backing) != os.path.realpath(image):
                raise RuntimeError("fixture loop backing mismatch")
        subprocess.run(["mdadm", "--create", md, "--run", "--assume-clean", "--level=1", "--raid-devices=2", "--metadata=1.2", *loops], check=True, capture_output=True)
        active = True
        subprocess.run(["mdadm", "--stop", md], check=True, capture_output=True)
        active = False

        def fixture_inventory():
            data = real_inventory()
            members = []
            group = None
            for loop in loops:
                metadata, member, kind = mod.examine_member(loop)
                if not metadata.get("MD_UUID") or not member:
                    raise RuntimeError("fixture RAID metadata unavailable")
                if group is None:
                    group = {"uuid": metadata["MD_UUID"], "name": metadata.get("MD_NAME"), "level": metadata.get("MD_LEVEL"), "expected": metadata.get("MD_DEVICES"), "verified": True, "metadata": kind, "members": members}
                if group["uuid"] != metadata["MD_UUID"]:
                    raise RuntimeError("fixture members not in same array")
                members.append({"partition": loop, "disk": loop, "member_uuid": member})
                sigs = json.loads(subprocess.check_output(["wipefs", "--json", "--no-act", loop], text=True)).get("signatures", [])
                sigs = [{**sig, "device": loop} for sig in sigs]
                st = os.stat(loop)
                data["disks"].append({"device": loop, "major_minor": "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev)), "diskseq": mod.disk_sequence(loop), "size": 128 * 1024 * 1024, "model": "temporary loop fixture", "serial": None, "transport": None, "partitions": [], "partition_identity": [], "signatures": sigs, "errors": [], "memberships": [metadata["MD_UUID"]], "unverified_raid": [], "pool_status": "unverified", "classification": mod.classify(sigs, [], [], [metadata["MD_UUID"]], [])})
            data["raid_groups"].append(group)
            return data

        with mock.patch.object(mod, "inventory", fixture_inventory):
            out = io.StringIO()
            with mock.patch.object(sys, "argv", ["helper", "recovery-plan", loader, *loops]), contextlib.redirect_stdout(out):
                mod.main()
            plan = os.path.join(directory, "plan.json")
            with open(plan, "x", encoding="utf-8") as file:
                file.write(out.getvalue())
            with mock.patch.object(sys, "argv", ["helper", "recovery-apply", loader, plan]):
                mod.main()
        for loop in loops:
            signatures = json.loads(subprocess.check_output(["wipefs", "--json", "--no-act", loop], text=True)).get("signatures", [])
            if signatures:
                raise RuntimeError("fixture signature remains on " + loop)
        print("temporary RAID1 group: plan, apply and both member signature checks passed")
    finally:
        if active:
            subprocess.run(["mdadm", "--stop", md], check=True)
        for loop in loops:
            subprocess.run(["losetup", "--detach", loop], check=True)
