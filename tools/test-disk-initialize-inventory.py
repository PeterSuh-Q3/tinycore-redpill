#!/usr/bin/env python3
"""Non-destructive safety checks for disk initialization planning."""
import importlib.util
import pathlib
import subprocess
import contextlib
import io
import unittest
from unittest import mock

path = pathlib.Path(__file__).with_name("disk-initialize-inventory.py")
spec = importlib.util.spec_from_file_location("disk_init", path)
disk_init = importlib.util.module_from_spec(spec)
spec.loader.exec_module(disk_init)


def disk(name, memberships=None, unknown=None):
    return {"device": name, "errors": [], "unverified_raid": unknown or [],
            "memberships": memberships or [], "signatures": [], "partitions": [],
            "diskseq": 1}


class PlanningTests(unittest.TestCase):
    def setUp(self):
        self.loader = disk("/dev/loader")
        self.a = disk("/dev/a", ["group"])
        self.b = disk("/dev/b", ["group"])
        self.group = {"uuid": "group", "expected": "2", "metadata": "0.swap", "system_candidate": True, "members": [
            {"disk": "/dev/a", "member_uuid": "a"},
            {"disk": "/dev/b", "member_uuid": "b"}]}
        self.data = {"disks": [self.loader, self.a, self.b],
                     "raid_groups": [self.group], "lvm_inspection": "ok"}
        self.idle = mock.patch.object(disk_init, "check_idle")
        self.idle.start()
        self.addCleanup(self.idle.stop)

    def plan(self, *names):
        return disk_init.checked_plan(self.data, "/dev/loader", list(names))

    def test_active_array_requires_all_selected_data_members(self):
        self.group.update(active_device="/dev/md127", system_candidate=False,
                          member_status="complete", vg_name="vg1")
        with self.assertRaisesRegex(RuntimeError, "complete selected data pool"):
            disk_init.deactivation_plan(self.data, [self.a])
        self.group["system_candidate"] = True
        with self.assertRaisesRegex(RuntimeError, "complete selected data pool"):
            disk_init.deactivation_plan(self.data, [self.a, self.b])

    def test_no_active_arrays_requires_no_deactivation(self):
        self.assertEqual(disk_init.deactivation_plan(self.data, [self.a]), {"arrays": [], "vgs": []})

    def test_rejects_loader(self):
        with self.assertRaises(RuntimeError):
            self.plan("/dev/loader")

    def test_rejects_unverified_raid(self):
        self.a["unverified_raid"] = [{"uuid": "unknown", "device": "/dev/a1"}]
        with mock.patch.object(disk_init, "run", return_value=subprocess.CompletedProcess([], 1, "", "unavailable")):
            with self.assertRaises(RuntimeError):
                self.plan("/dev/a")

    def test_rejects_duplicate_and_missing_raid_members(self):
        self.group["members"][1]["member_uuid"] = "a"
        with self.assertRaises(RuntimeError):
            self.plan("/dev/a")
        self.group["members"].pop()
        with self.assertRaises(RuntimeError):
            self.plan("/dev/a")

    def test_rejects_nested_table_without_force(self):
        self.a["signatures"] = [{"type": "dos", "device": "/dev/a3"}]
        with mock.patch.object(disk_init, "run", return_value=subprocess.CompletedProcess([], 1, "", "unavailable")):
            with self.assertRaises(RuntimeError):
                self.plan("/dev/a")

    def test_only_verified_extended_container_is_eligible(self):
        self.a["partitions"] = ["/dev/a3", "/dev/a5"]
        self.a["signatures"] = [{"type": "dos", "device": "/dev/a3"}]
        table = '{"partitiontable":{"label":"dos","partitions":[{"node":"/dev/a3","type":"f"},{"node":"/dev/a5","type":"fd"}]}}'
        with mock.patch.object(disk_init, "run", return_value=subprocess.CompletedProcess([], 0, table, "")):
            self.assertEqual(disk_init.extended_containers(self.a), ["/dev/a3"])
            self.a["signatures"].append({"type": "ext4", "device": "/dev/a3"})
            with self.assertRaises(RuntimeError):
                disk_init.extended_containers(self.a)

    def test_rejects_failed_lvm_inspection(self):
        self.data["lvm_inspection"] = "failed"
        with self.assertRaises(RuntimeError):
            self.plan("/dev/a")

    def test_selected_group_does_not_select_loader(self):
        self.assertEqual([self.a, self.b], self.plan("/dev/a", "/dev/b"))

    def test_rejects_inactive_data_raid_until_dsm_removal(self):
        self.group["metadata"] = None
        with self.assertRaisesRegex(RuntimeError, "remove the storage pool in DSM first"):
            self.plan("/dev/a")

    def test_recovery_accepts_identified_idle_raid_but_not_active(self):
        self.group["metadata"] = None
        self.assertEqual([self.a], disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True))
        with mock.patch.object(disk_init, "check_idle", side_effect=RuntimeError("active holders")):
            with self.assertRaisesRegex(RuntimeError, "active holders"):
                disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True)

    def test_individual_recovery_allows_unverified_and_missing_members(self):
        self.a["unverified_raid"] = [{"uuid": "unknown", "device": "/dev/a1"}]
        with self.assertRaises(RuntimeError):
            disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True)
        self.assertEqual([self.a], disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True, scope="individual"))
        self.a["unverified_raid"] = []
        self.group["members"].pop()
        self.assertEqual([self.a], disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True, scope="individual"))
        self.assertEqual([self.a], disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True, scope="group"))

    def test_duplicate_members_only_allow_individual_scope(self):
        self.group["members"][1]["member_uuid"] = "a"
        with self.assertRaises(RuntimeError):
            disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True, scope="group")
        self.assertEqual([self.a], disk_init.checked_plan(self.data, "/dev/loader", ["/dev/a"], recovery=True, scope="individual"))

    def test_byte_swapped_metadata_requires_valid_checksum(self):
        failure = subprocess.CompletedProcess([], 1, "", "not detected")
        exported = subprocess.CompletedProcess([], 0, "MD_UUID=abc\nMD_LEVEL=raid1\nMD_DEVICES=16\n", "")
        detail = "Checksum : 123 - correct\nWorking Devices : 4\nthis 2 8 49 2 active sync\n"
        with mock.patch.object(disk_init, "run", side_effect=[failure, exported, subprocess.CompletedProcess([], 0, detail, "")]):
            metadata, member, kind = disk_init.examine_member("/dev/a1")
        self.assertEqual((metadata["MD_DEVICES"], member, kind), ("4", "0.swap-slot:2", "0.swap"))
        with mock.patch.object(disk_init, "run", side_effect=[failure, exported, subprocess.CompletedProcess([], 0, detail.replace("correct", "incorrect"), "")]):
            self.assertEqual(disk_init.examine_member("/dev/a1"), ({}, None, None))

    def test_native_export_does_not_prove_checksum(self):
        exported = subprocess.CompletedProcess([], 0, "MD_UUID=abc\nMD_DEV_UUID=def\n", "")
        bad = subprocess.CompletedProcess([], 0, "Checksum : 0 - expected 123\n", "")
        good = subprocess.CompletedProcess([], 0, "Checksum : 123 - correct\n", "")
        with mock.patch.object(disk_init, "run", side_effect=[exported, bad]):
            self.assertEqual(disk_init.examine_member("/dev/a1"), ({}, None, None))
        with mock.patch.object(disk_init, "run", side_effect=[exported, good]):
            self.assertEqual(disk_init.examine_member("/dev/a1")[1], "def")

    def test_partial_failure_reports_each_disk_and_stops(self):
        output = io.StringIO()
        devices = [{"device": name} for name in ("/dev/a", "/dev/b", "/dev/c")]
        with mock.patch.object(disk_init, "initialize_disk", side_effect=[None, RuntimeError("injected")]) as run, contextlib.redirect_stdout(output):
            with self.assertRaisesRegex(RuntimeError, "injected"):
                disk_init.initialize_many(devices)
        self.assertEqual(run.call_count, 2)
        self.assertIn("COMPLETED", output.getvalue())
        self.assertIn("FAILED or partially processed: /dev/b", output.getvalue())
        self.assertIn("NOT PROCESSED: /dev/c", output.getvalue())


if __name__ == "__main__":
    unittest.main()
