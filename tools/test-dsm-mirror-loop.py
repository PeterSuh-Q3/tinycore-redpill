#!/usr/bin/env python3
"""Disposable loop-device integration test; run only inside an isolated VM."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from unittest import mock

spec = importlib.util.spec_from_file_location("mirror", Path(__file__).with_name("dsm-mirror-transaction.py"))
mirror = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mirror)


def test_ext4_staging(root):
    """Exercise the exact staging path using disposable ext4 loop devices."""
    base = root / "ext4-base.img"
    with base.open("wb") as stream:
        stream.truncate(96 * 1024 * 1024 + 65536)
    subprocess.run(["mkfs.ext4", "-q", "-F", "-b", "4096", str(base), "24576"], check=True)
    mnt = root / "fixture-mount"
    mnt.mkdir()
    mounted = False
    devices = []
    try:
        subprocess.run(["mount", "-t", "ext4", "-o", "loop,rw", str(base), str(mnt)], check=True)
        mounted = True
        (mnt / "keep").write_text("pool-1")
        (mnt / "change").write_text("pool-2")
        (mnt / "remove").write_text("vg-2")
        subprocess.run(["umount", str(mnt)], check=True)
        mounted = False
        for name in ("ext4-a.img", "ext4-b.img"):
            target = root / name
            shutil.copyfile(base, target)
            device = subprocess.run(["losetup", "--find", "--show", str(target)], check=True,
                                    capture_output=True, text=True).stdout.strip()
            if not device.startswith("/dev/loop"):
                raise RuntimeError("unexpected fixture device")
            devices.append(device)
        files = {"keep": "keep", "change": "change", "remove": "remove"}
        original = {"keep": "pool-1", "change": "pool-2", "remove": "vg-2"}
        edits = {"keep": "pool-1", "change": "removed", "remove": None}
        size, changes = mirror.stage_mirror_changes(devices, files, original, edits, ["e2fsck"])
        if not changes or size != 96 * 1024 * 1024:
            raise RuntimeError("unexpected staging diff")
        count = mirror.apply_verified_changes(devices, changes, size, lambda: None)
        if count != 2 * len(changes):
            raise RuntimeError("not all mirror blocks were written")
        for device in devices:
            subprocess.run(["mount", "-t", "ext4", "-o", "ro,noload", device, str(mnt)], check=True)
            mounted = True
            if ((mnt / "keep").read_text() != "pool-1" or (mnt / "change").read_text() != "removed"
                    or (mnt / "remove").exists()):
                raise RuntimeError("staged metadata mismatch")
            subprocess.run(["umount", str(mnt)], check=True)
            mounted = False
        print("ext4 staging and two mirror block writes: verified")
    finally:
        if mounted:
            subprocess.run(["umount", str(mnt)], check=True)
        for device in reversed(devices):
            subprocess.run(["losetup", "-d", device], check=True)


def main():
    devices = []
    with tempfile.TemporaryDirectory(prefix="mshell-loop-test-") as tmp:
        root = Path(tmp)
        try:
            for name in ("a.img", "b.img"):
                path = root / name
                path.write_bytes(b"a" * 8192)
                device = subprocess.run(["losetup", "--find", "--show", str(path)],
                                        check=True, capture_output=True, text=True).stdout.strip()
                if not device.startswith("/dev/loop"):
                    raise RuntimeError("unexpected test device")
                devices.append(device)
            before, after = b"a" * 4096, b"b" * 4096
            real_write = os.pwrite
            calls = [0]
            def fail_second(fd, data, offset):
                calls[0] += 1
                if calls[0] == 2:
                    raise OSError("injected write failure")
                return real_write(fd, data, offset)
            backup = root / "backup"
            backup.mkdir()
            try:
                with mock.patch.object(mirror.os, "pwrite", side_effect=fail_second):
                    mirror.apply_transaction(devices, [(0, before, after)], 8192, str(backup))
            except OSError as exc:
                if str(exc) != "injected write failure":
                    raise
            else:
                raise RuntimeError("failure injection did not trigger")
            for device in devices:
                with open(device, "rb") as stream:
                    if stream.read(4096) != before:
                        raise RuntimeError("rollback mismatch")
            print("loop block-device injected write failure: rollback verified")
            # New policy deliberately does not promise rollback. Both mirrors
            # must match before any write, and a partial failure is explicit.
            calls[0] = 0
            try:
                with mock.patch.object(mirror.os, "pwrite", side_effect=fail_second):
                    mirror.apply_verified_changes(devices, [(0, before, after)], 8192, lambda: None)
            except RuntimeError as exc:
                if "partial writes possible" not in str(exc) or "blocks written=1" not in str(exc):
                    raise
            else:
                raise RuntimeError("partial write was not reported")
            with open(devices[0], "rb") as first, open(devices[1], "rb") as second:
                if first.read(4096) != after or second.read(4096) != before:
                    raise RuntimeError("unexpected failure injection state")
            try:
                mirror.apply_verified_changes(devices, [(0, before, after)], 8192, lambda: None)
            except RuntimeError as exc:
                if "preimage mismatch" not in str(exc):
                    raise
            else:
                raise RuntimeError("mismatched mirrors were not rejected")
            print("loop block-device partial failure and mismatch rejection: verified")
        finally:
            for device in reversed(devices):
                subprocess.run(["losetup", "-d", device], check=True)
        test_ext4_staging(root)


if __name__ == "__main__":
    main()
