#!/usr/bin/env python3
"""Non-destructive safety checks for disk initialization planning."""
import importlib.util
import json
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
    def test_recheck_data_pool_plan_rejects_changed_identity(self):
        expected = {"block": {"vg_name": "vg3"}, "lvm": {"vg": {"vg_uuid": "old"}}}
        changed = {"block": {"vg_name": "vg3"}, "lvm": {"vg": {"vg_uuid": "new"}}}
        with mock.patch.object(disk_init, "data_pool_plan", return_value=changed):
            with self.assertRaisesRegex(RuntimeError, "identity changed"):
                disk_init.recheck_data_pool_plan(expected, {}, "/dev/loader")

    def test_lvm_identity_rejects_failed_inspection(self):
        with mock.patch.object(disk_init, "run", return_value=subprocess.CompletedProcess([], 1, "", "failed")):
            with self.assertRaisesRegex(RuntimeError, "inspection failed"):
                disk_init.data_pool_lvm_identity("vg3", "/dev/md127")

    def test_data_pool_commands_are_partition_only_and_deactivate_first(self):
        steps = disk_init.data_pool_commands("vg3", "/dev/md127", "/dev/sdb3", ["volume_3", "syno_vg_reserved_area"])
        self.assertEqual(steps[0]["argv"], ["vgchange", "-an", "--", "vg3"])
        self.assertEqual(steps[-1]["argv"], ["mdadm", "--zero-superblock", "/dev/sdb3"])
        self.assertFalse(any("/dev/sdb" in step["argv"] for step in steps))

    def test_data_pool_commands_reject_invalid_targets(self):
        for vg, md, part, lvs in [("vg3", "/dev/md127", "/dev/sdb", ["volume_3"]),
                                  ("-vg3", "/dev/md127", "/dev/sdb3", ["volume_3"]),
                                  ("vg3", "/dev/md127", "/dev/sdb3", ["../volume_3"])]:
            with self.assertRaises(RuntimeError):
                disk_init.data_pool_commands(vg, md, part, lvs)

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

    def test_data_pool_candidate_rejects_protected_or_unverified_members(self):
        self.a.update(partitions=["/dev/a5"], signatures=[{"device": "/dev/a5", "type": "linux_raid_member"}])
        self.group.update(vg_name="vg2", active_device="/dev/md9", system_candidate=False,
                          member_status="complete", members=[{"disk": "/dev/a", "partition": "/dev/a5"}])
        self.data["views"] = [{"vg_name": "vg2", "kind": "data_or_unknown", "raid_uuids": ["group"]}]
        self.assertTrue(disk_init.data_pool_candidates(self.data, "/dev/loader")[0]["eligible_for_further_checks"])
        self.a["unverified_raid"] = [{"device": "/dev/a5"}]
        self.assertFalse(disk_init.data_pool_candidates(self.data, "/dev/loader")[0]["eligible_for_further_checks"])

    def test_data_pool_identity_captures_raid_and_member(self):
        self.a.update(partitions=["/dev/a5"], signatures=[{"device": "/dev/a5", "type": "linux_raid_member"}],
                      major_minor="8:0", size=100, model="test", serial="test", transport="sata")
        self.group.update(vg_name="vg2", active_device="/dev/md9", system_candidate=False,
                          member_status="complete", members=[{"disk": "/dev/a", "partition": "/dev/a5", "member_uuid": "member"}])
        self.data["views"] = [{"vg_name": "vg2", "kind": "data_or_unknown", "raid_uuids": ["group"]}]
        identity = disk_init.data_pool_identity(self.data, "/dev/loader", "vg2")
        self.assertEqual(identity["raid_uuid"], "group")
        self.assertEqual(identity["member"]["member_uuid"], "member")
        self.assertEqual(identity["diskseq"], 1)
        self.a["unverified_raid"] = []
        self.group["system_candidate"] = True
        self.assertFalse(disk_init.data_pool_candidates(self.data, "/dev/loader")[0]["eligible_for_further_checks"])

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

    def test_partial_failure_stops_before_following_step(self):
        steps = [{"name": name} for name in ("lv", "vg", "raid")]
        executed = []
        def execute(step):
            if step["name"] == "vg":
                raise RuntimeError("failure")
            executed.append(step["name"])
        with self.assertRaisesRegex(RuntimeError, "completed=lv; failed or partially processed=vg; not processed=raid"):
            disk_init.run_data_pool_steps(steps, lambda step, done: None, execute)
        self.assertEqual(executed, ["lv"])

    def test_recheck_failure_prevents_execution(self):
        executed = []
        def reject(step, done):
            raise RuntimeError("identity changed")
        with self.assertRaisesRegex(RuntimeError, "identity changed"):
            disk_init.run_data_pool_steps([{"name": "lv"}], reject, executed.append)
        self.assertEqual(executed, [])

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


class ResourcePlanTests(unittest.TestCase):
    def test_selected_pool_plan_requires_one_verified_pool_and_one_system_raid(self):
        candidate = {"eligible_for_further_checks": True, "vg_name": "vg2",
                     "members": [{"disk": "/dev/sdb"}]}
        system = {"system_candidate": True, "uuid": "sys", "members": [{"disk": "/dev/sda", "partition": "/dev/sda1"}]}
        data = {"raid_groups": [system], "disks": [{"device": "/dev/sda", "signatures": [
            {"device": "/dev/sda1", "type": "ext4", "uuid": "fs"}]}]}
        with mock.patch.object(disk_init, "data_pool_candidates", return_value=[candidate]), \
             mock.patch.object(disk_init, "data_pool_plan", return_value={"block": {}, "lvm": {}}), \
             mock.patch.object(disk_init, "select_system_mirrors", return_value=[{"partition": "/dev/sda1"}]), \
             mock.patch.object(disk_init, "plan_dsm_metadata_cleanup", return_value={"space_table": "[]"}):
            plan = disk_init.plan_selected_pool_cleanup(data, "/dev/sde", ["/dev/sdb"], {})
            self.assertEqual(plan["system_uuid"], "sys")
            with self.assertRaises(ValueError):
                disk_init.plan_selected_pool_cleanup(data, "/dev/sde", ["/dev/sdb", "/dev/sdc"], {})
            with self.assertRaises(ValueError):
                disk_init.plan_selected_pool_cleanup(dict(data, raid_groups=[system, system]), "/dev/sde", ["/dev/sdb"], {})

    def test_management_plan_only_removes_exact_matching_pool(self):
        raid = "271e9297:737aa4b3:ba7c29cd:33c39d50"
        block = {"vg_name": "vg2", "raid_uuid": raid}
        lvm = {"vg": {"vg_name": "vg2", "vg_uuid": "vg-uuid"},
               "pv": {"vg_uuid": "vg-uuid"}, "lvs": [{"lv_name": "volume_2", "lv_uuid": "lv-uuid"}]}
        pool = {"id": "reuse_2", "uuid": "vg-uuid", "space_path": "/dev/vg2", "missing": False,
                "raids": [{"uuid": raid, "md_path": "/dev/md3"}],
                "volumes": [{"id": "volume_2", "uuid": "lv-uuid", "fs_uuid": "fs-uuid",
                             "dev_path": "/dev/vg2/volume_2", "mnt_path": "/volume2"}]}
        other = {"id": "reuse_1", "uuid": "keep"}
        contents = {"space_table": json.dumps([other, pool]),
                    "space_resource": "[volume_id]\n2=fs-uuid\n[pool_id]\n2=/dev/vg2\n[md_id]\n3=" + raid + "\n[pool_vg_id]\n2=vg-uuid\n",
                    "pool_compatibility": "keep=yes\nvg-uuid=yes\n",
                    "vspace_layer": 'lv-uuid="SPACE:/dev/vg2/volume_2,FCACHE:/dev/mapper/cachedev_1,REFERENCE:/volume2"\n',
                    "vg_backup": 'vg2 {\n id = "vg-uuid"\n}\n'}
        result = disk_init.plan_dsm_metadata_cleanup(contents, block, lvm)
        self.assertEqual(json.loads(result["space_table"]), [other])
        self.assertEqual(result["pool_compatibility"], "keep=yes\n")
        self.assertIsNone(result["vg_backup"])
        with self.assertRaises(ValueError):
            disk_init.plan_dsm_metadata_cleanup(dict(contents, vg_backup='id = "wrong"\n'), block, lvm)
        with self.assertRaises(ValueError):
            disk_init.plan_dsm_metadata_cleanup(dict(contents, vspace_layer="wrong\n"), block, lvm)

    def test_system_mirrors_exclude_selected_disk_and_require_complete_members(self):
        raid = "f4d47e44:149b8e30:05d949f7:b0bbaec7"
        fs = "093dd901-6fa2-4e42-9d61-1a93614f87f9"
        members = [{"disk": "/dev/" + name, "partition": "/dev/" + name + "1",
                    "member_uuid": "0.swap-slot:" + str(i)} for i, name in enumerate(("sda", "sdb", "sdd"))]
        disks = [{"device": m["disk"], "partitions": [m["partition"]], "errors": [], "unverified_raid": [],
                  "signatures": [{"device": m["partition"], "type": "ext4", "uuid": fs},
                                 {"device": m["partition"], "type": "linux_raid_member", "uuid": raid}]}
                 for m in members]
        group = {"uuid": raid, "expected": "3", "system_candidate": True,
                 "member_status": "complete", "members": members}
        data = {"disks": disks, "raid_groups": [group]}
        result = disk_init.select_system_mirrors(data, raid, fs, ["/dev/sdb"], "/dev/sde")
        self.assertEqual([m["disk"] for m in result], ["/dev/sda", "/dev/sdd"])
        with self.assertRaises(ValueError):
            disk_init.select_system_mirrors(data, raid, fs, ["/dev/sda", "/dev/sdb"], "/dev/sde")
        group["member_status"] = "missing"
        with self.assertRaises(ValueError):
            disk_init.select_system_mirrors(data, raid, fs, ["/dev/sdb"], "/dev/sde")

    def test_dsm_pool_matches_uuid_not_linux_array_number(self):
        block = {"vg_name": "vg2", "raid_uuid": "271e9297-737a-a4b3-ba7c-29cd33c39d50"}
        lvm = {"vg": {"vg_name": "vg2", "vg_uuid": "vg-uuid"},
               "pv": {"vg_uuid": "vg-uuid"}, "lvs": [{"lv_name": "volume_7", "lv_uuid": "lv-uuid"}]}
        pool = {"id": "reuse_2", "uuid": "vg-uuid", "space_path": "/dev/vg2", "missing": False,
                "raids": [{"uuid": "271e9297:737aa4b3:ba7c29cd:33c39d50", "md_path": "/dev/md3"}],
                "volumes": [{"id": "volume_7", "uuid": "lv-uuid", "fs_uuid": "fs-uuid", "dev_path": "/dev/vg2/volume_7"}]}
        result = disk_init.match_dsm_pool_identity([pool], block, lvm)
        self.assertEqual(result["volume_id"], ("7", "fs-uuid"))
        self.assertEqual(result["md_id"], ("3", pool["raids"][0]["uuid"]))
        with self.assertRaises(ValueError):
            disk_init.match_dsm_pool_identity([pool, pool], block, lvm)
        with self.assertRaises(ValueError):
            disk_init.match_dsm_pool_identity([dict(pool, missing=True)], block, lvm)

    def test_exact_section_removal_and_mismatch_block(self):
        source = "[volume_id]\n1=keep\n2=volume\n[pool_id]\n1=/dev/vg1\n2=/dev/vg2\n[md_id]\n2=keep-md\n3=raid\n[pool_vg_id]\n1=keep-vg\n2=vg-uuid\n"
        expected = {"volume_id": ("2", "volume"), "pool_id": ("2", "/dev/vg2"),
                    "md_id": ("3", "raid"), "pool_vg_id": ("2", "vg-uuid")}
        result = disk_init.plan_space_resource_removal(source, expected)
        self.assertEqual(result, "[volume_id]\n1=keep\n[pool_id]\n1=/dev/vg1\n[md_id]\n2=keep-md\n[pool_vg_id]\n1=keep-vg\n")
        with self.assertRaises(ValueError):
            disk_init.plan_space_resource_removal(source.replace("3=raid", "3=other"), expected)
        with self.assertRaises(ValueError):
            disk_init.plan_space_resource_removal(source + "[md_id]\n3=raid\n", expected)


if __name__ == "__main__":
    unittest.main()
