#!/usr/bin/env python3
"""Block inventory and confirmed disk initialization for the menu.

Inventory is read-only; recovery-apply modifies explicitly selected disks.
Pool membership is reported only from available evidence.
"""
import json
import importlib.util
import os
import fcntl
import subprocess
import sys
import re
import stat
import tempfile
import time
from pathlib import Path


class InitializationProgress:
    """Machine-readable progress on stdout; normal diagnostic output remains intact."""
    def __init__(self):
        self.stage = None
        self.started = self.last = time.monotonic()

    def __call__(self, stage, percent, done=0, total=0):
        now = time.monotonic()
        if stage != self.stage:
            self.stage, self.started, self.last = stage, now, 0
        if self.last and now - self.last < 0.25 and done != total:
            return
        self.last = now
        elapsed = max(now - self.started, 0.001)
        if total and stage in ('copy', 'compare'):
            detail = (f'{done / 1048576:.0f} / {total / 1048576:.0f} MiB, '
                      f'{done / 1048576 / elapsed:.1f} MiB/s')
        elif total:
            detail = f'{done} / {total}'
        else:
            detail = f'{elapsed:.0f}s'
        print(f'MSHELL_PROGRESS {min(100, max(0, int(percent)))} {stage} {detail}', flush=True)

    def mirror(self, stage, done, total):
        bounds = {'copy': (5, 40), 'prepare': (42, 42),
                  'check': (45, 45), 'compare': (50, 80)}
        low, high = bounds[stage]
        self(stage, low + (high - low) * done / max(total, 1), done, total if high != low else 0)


def run(*args):
    return subprocess.run(args, text=True, capture_output=True, check=False)


def plan_space_resource_removal(contents, expected):
    """Plan an exact, section-scoped DSM resource edit without writing it.

    expected maps each resource section to its exact (key, value). All four
    entries must be unique and match before any modified content is returned.
    """
    required = {"volume_id", "pool_id", "md_id", "pool_vg_id"}
    if set(expected) != required or not isinstance(contents, str):
        raise ValueError("incomplete DSM resource identity")
    section, found, out = None, set(), []
    seen_sections = set()
    for line in contents.splitlines(keepends=True):
        plain = line.rstrip("\r\n")
        if re.fullmatch(r"\[[A-Za-z0-9_]+\]", plain):
            section = plain[1:-1]
            if section in seen_sections:
                raise ValueError("duplicate DSM resource section: " + section)
            seen_sections.add(section)
        key, separator, value = plain.partition("=")
        if section in required and separator and key == expected[section][0]:
            if section in found or value != expected[section][1]:
                raise ValueError("ambiguous or changed DSM resource identity: " + section)
            found.add(section)
            continue
        out.append(line)
    if found != required:
        raise ValueError("DSM resource identity incomplete")
    return "".join(out)


def match_dsm_pool_identity(space_table, block, lvm):
    """Resolve one single-RAID DSM pool by UUID; no devices are modified."""
    if not isinstance(space_table, list) or not isinstance(block, dict) or not isinstance(lvm, dict):
        raise ValueError("invalid DSM pool identity data")
    vg, pv, lvs = lvm.get("vg"), lvm.get("pv"), lvm.get("lvs")
    if not isinstance(vg, dict) or not isinstance(pv, dict) or not isinstance(lvs, list):
        raise ValueError("incomplete LVM identity")
    vg_name, vg_uuid = vg.get("vg_name"), vg.get("vg_uuid")
    if not re.fullmatch(r"vg[0-9]+", vg_name or "") or not vg_uuid:
        raise ValueError("invalid VG identity")
    if block.get("vg_name") != vg_name or pv.get("vg_uuid") != vg_uuid:
        raise ValueError("block and LVM identity differ")
    matches = [entry for entry in space_table if isinstance(entry, dict) and entry.get("uuid") == vg_uuid]
    if len(matches) != 1:
        raise ValueError("DSM pool UUID missing or ambiguous")
    pool = matches[0]
    if pool.get("space_path") != "/dev/" + vg_name or pool.get("missing") is not False:
        raise ValueError("DSM pool path or state is unsupported")
    raids, volumes = pool.get("raids"), pool.get("volumes")
    if not isinstance(raids, list) or len(raids) != 1 or not isinstance(volumes, list) or len(volumes) != 1:
        raise ValueError("only one RAID and one volume are supported")
    raid, volume = raids[0], volumes[0]
    norm = lambda value: re.sub(r"[:-]", "", value or "").lower()
    if not norm(raid.get("uuid")) or norm(raid.get("uuid")) != norm(block.get("raid_uuid")):
        raise ValueError("DSM and RAID UUID differ")
    volume_lvs = [lv for lv in lvs if lv.get("lv_uuid") == volume.get("uuid")]
    if len(volume_lvs) != 1 or volume.get("dev_path") != "/dev/" + vg_name + "/" + volume_lvs[0].get("lv_name", ""):
        raise ValueError("DSM and LV identity differ")
    pool_id, fs_uuid = pool.get("id"), volume.get("fs_uuid")
    md = raid.get("md_path", "")
    if not re.fullmatch(r"reuse_[0-9]+", pool_id or "") or not re.fullmatch(r"/dev/md[0-9]+", md) or not fs_uuid:
        raise ValueError("DSM resource identifier missing")
    pool_number, md_number = pool_id.removeprefix("reuse_"), md.removeprefix("/dev/md")
    volume_id = volume.get("id", "")
    if not re.fullmatch(r"volume_[0-9]+", volume_id):
        raise ValueError("DSM volume identifier missing")
    return {"volume_id": (volume_id.removeprefix("volume_"), fs_uuid), "pool_id": (pool_number, "/dev/" + vg_name),
            "md_id": (md_number, raid["uuid"]), "pool_vg_id": (pool_number, vg_uuid)}


def plan_dsm_metadata_cleanup(contents, block, lvm):
    """Build a verified in-memory edit for one DSM pool; never writes files."""
    required = {"space_resource", "space_table", "pool_compatibility", "vspace_layer", "vg_backup"}
    if set(contents) != required or any(not isinstance(value, str) for value in contents.values()):
        raise ValueError("DSM management files missing")
    try:
        table = json.loads(contents["space_table"])
    except (TypeError, ValueError) as exc:
        raise ValueError("DSM space table is invalid JSON") from exc
    expected = match_dsm_pool_identity(table, block, lvm)
    vg_uuid = lvm["vg"]["vg_uuid"]
    target = [item for item in table if isinstance(item, dict) and item.get("uuid") == vg_uuid]
    if len(target) != 1:
        raise ValueError("DSM target pool is ambiguous")
    pool = target[0]
    volume = pool["volumes"][0]
    remaining = [item for item in table if item is not pool]
    # Never delete another object's entry even if malformed JSON reuses IDs.
    if any(isinstance(item, dict) and item.get("id") == pool["id"] for item in remaining):
        raise ValueError("duplicate DSM pool ID")
    compatibility_lines = contents["pool_compatibility"].splitlines(keepends=True)
    compat_target = vg_uuid + "=yes"
    if sum(line.rstrip("\r\n") == compat_target for line in compatibility_lines) != 1:
        raise ValueError("DSM pool compatibility identity differs")
    mapping_lines = contents["vspace_layer"].splitlines(keepends=True)
    lv_uuid = volume["uuid"]
    prefix = lv_uuid + '="SPACE:' + volume["dev_path"] + ","
    suffix = ",REFERENCE:" + volume["mnt_path"] + '"'
    matches = [line for line in mapping_lines if line.rstrip("\r\n").startswith(prefix)]
    if len(matches) != 1 or not matches[0].rstrip("\r\n").endswith(suffix):
        raise ValueError("DSM volume mapping differs")
    backup_ids = re.findall(r'^\s*id\s*=\s*"([^"]+)"\s*$', contents["vg_backup"], re.M)
    if not backup_ids or backup_ids[0] != vg_uuid:
        raise ValueError("DSM VG backup identity differs")
    return {"space_resource": plan_space_resource_removal(contents["space_resource"], expected),
            "space_table": json.dumps(remaining, ensure_ascii=False, separators=(",", ":")),
            "pool_compatibility": "".join(line for line in compatibility_lines if line.rstrip("\r\n") != compat_target),
            "vspace_layer": "".join(line for line in mapping_lines if line != matches[0]),
            "vg_backup": None}


def plan_selected_pool_cleanup(data, loader, selected, contents):
    """Resolve a complete, selected pool and its remaining system mirrors.

    This is a read-only plan and must not be treated as permission to write.
    A fresh inventory and management-file comparison are still required at
    execution. Other configurations remain unsupported by this path.
    """
    if len(selected) != 1 or len(set(selected)) != 1:
        raise ValueError("automatic pool cleanup requires one selected disk")
    candidates = [candidate for candidate in data_pool_candidates(data, loader)
                  if candidate["eligible_for_further_checks"]
                  and {member["disk"] for member in candidate["members"]} == set(selected)]
    if len(candidates) != 1:
        raise ValueError("selected disk does not identify exactly one complete data pool")
    pool_plan = data_pool_plan(data, loader, candidates[0]["vg_name"])
    system_candidates = []
    disk_by_name = {disk["device"]: disk for disk in data.get("disks", [])}
    for group in data.get("raid_groups", []):
        if not group.get("system_candidate"):
            continue
        members = group.get("members", [])
        ext4_uuids = {sig.get("uuid") for member in members
                      for sig in disk_by_name.get(member.get("disk"), {}).get("signatures", [])
                      if sig.get("device") == member.get("partition") and sig.get("type") == "ext4"}
        if len(ext4_uuids) == 1 and None not in ext4_uuids:
            system_candidates.append((group.get("uuid"), next(iter(ext4_uuids))))
    if len(system_candidates) != 1:
        raise ValueError("DSM system RAID is missing or ambiguous")
    system_uuid, filesystem_uuid = system_candidates[0]
    mirrors = select_system_mirrors(data, system_uuid, filesystem_uuid, selected, loader)
    edits = plan_dsm_metadata_cleanup(contents, pool_plan["block"], pool_plan["lvm"])
    return {"pool": pool_plan, "system_uuid": system_uuid,
            "filesystem_uuid": filesystem_uuid, "mirrors": mirrors, "edits": edits}


def inspect_selected_pool_cleanup(data, loader, selected):
    """Read DSM metadata through an explicitly read-only system mount."""
    if len(selected) != 1:
        raise ValueError("pool cleanup requires exactly one selected disk")
    candidates = [candidate for candidate in data_pool_candidates(data, loader)
                  if candidate["eligible_for_further_checks"]
                  and {member["disk"] for member in candidate["members"]} == set(selected)]
    if len(candidates) != 1:
        raise ValueError("selected disk does not identify one complete data pool")
    vg = candidates[0]["vg_name"]
    if not re.fullmatch(r"vg[0-9]+", vg):
        raise ValueError("invalid VG name")
    disks = {disk["device"]: disk for disk in data["disks"]}
    choices = []
    for group in data["raid_groups"]:
        if not group.get("system_candidate"):
            continue
        for member in group.get("members", []):
            if member["disk"] in selected:
                continue
            disk = disks.get(member["disk"], {})
            if any(sig.get("device") == member["partition"] and sig.get("type") == "ext4"
                   for sig in disk.get("signatures", [])):
                choices.append(member["partition"])
    if not choices:
        raise ValueError("surviving DSM system filesystem not found")
    source = sorted(choices)[0]
    holders = Path("/sys/class/block") / os.path.basename(source) / "holders"
    if not holders.is_dir() or any(holders.iterdir()):
        raise ValueError("system partition has active holders")
    st = os.stat(source)
    dev = "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev))
    with open("/proc/self/mountinfo", encoding="utf-8") as stream:
        if any(line.split()[2] == dev for line in stream if len(line.split()) > 2):
            raise ValueError("system partition is mounted")
    tmp = tempfile.mkdtemp(prefix="mshell-dsm-read-")
    mounted = False
    try:
        mount = run("mount", "-t", "ext4", "-o", "ro,noload", source, tmp)
        if mount.returncode:
            raise RuntimeError("read-only DSM mount failed: " + mount.stderr.strip())
        mounted = True
        try:
            root = Path(tmp)
            paths = {"space_table": "var/lib/space/space_table",
                     "space_resource": "var/lib/space/space_resource",
                     "pool_compatibility": "var/lib/space/pool_compatibility",
                     "vspace_layer": "etc/space/vspace_layer.conf",
                     "vg_backup": "etc/lvm/backup/" + vg}
            contents = {}
            for key, path in paths.items():
                target = root / path
                resolved = target.resolve(strict=True)
                if not resolved.is_relative_to(root) or not resolved.is_file():
                    raise ValueError("unsafe DSM management file: " + path)
                if resolved.stat().st_size > 4 * 1024 * 1024:
                    raise ValueError("DSM management file too large: " + path)
                contents[key] = resolved.read_text(encoding="utf-8")
            plan = plan_selected_pool_cleanup(data, loader, selected, contents)
            helper_path = Path(__file__).with_name("dsm-btrfs-readonly.py")
            spec = importlib.util.spec_from_file_location("mshell_dsm_runtime", helper_path)
            if spec is None or spec.loader is None:
                raise ValueError("DSM runtime helper unavailable")
            helper = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(helper)
            with tempfile.TemporaryDirectory(prefix="mshell-runtime-check-") as runtime_tmp:
                cache, manifest = helper.discover_installed_cache(
                    Path("/home/tc/custom-module"), root, Path(runtime_tmp) / "runtime")
                hashes = manifest.get("storage_sha256")
                if not isinstance(hashes, dict) or set(hashes) != set(helper.STORAGE_TOOLS):
                    raise ValueError("DSM Mini PAT lacks verified storage tools")
                for name in helper.STORAGE_TOOLS:
                    folder = "usr/sbin" if name in ("mdadm", "e2fsck", "debugfs") else "usr/lib"
                    installed = (root / folder / name).resolve(strict=True)
                    if not installed.is_relative_to(root) or helper.file_hash(installed) != hashes[name]:
                        raise ValueError("DSM installed storage tool differs: " + name)
                plan["runtime_cache"] = str(cache)
                plan["runtime_cache_sha256"] = helper.file_hash(cache)
                plan["runtime_version"] = manifest["version"]
            plan["source"] = source
            # Required to detect unrelated concurrent management-file changes
            # before staging. These bytes are evidence only, not a backup.
            plan["originals"] = contents
            mirrors = []
            for member in plan["mirrors"]:
                disk = disks[member["disk"]]
                if disk.get("diskseq") is None:
                    raise ValueError("system mirror disk sequence unavailable")
                st = os.stat(member["partition"])
                mirrors.append({"partition": member["partition"], "disk": member["disk"],
                                "diskseq": disk["diskseq"], "major_minor": "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev))})
            plan["mirror_identity"] = mirrors
            return plan
        finally:
            unmount = run("umount", tmp)
            if unmount.returncode:
                raise RuntimeError("read-only DSM unmount failed: " + unmount.stderr.strip())
            mounted = False
    finally:
        if not mounted:
            os.rmdir(tmp)


def selected_pool_cleanup(data, loader, selected):
    """Return an optional cleanup plan only for a complete selected pool."""
    if len(selected) != 1:
        return None
    candidates = [candidate for candidate in data_pool_candidates(data, loader)
                  if candidate["eligible_for_further_checks"]
                  and {member["disk"] for member in candidate["members"]} == set(selected)]
    if len(candidates) > 1:
        raise ValueError("selected disk belongs to multiple candidate pools")
    return inspect_selected_pool_cleanup(data, loader, selected) if candidates else None


def execute_pool_cleanup(plan, loader, selected, progress=None):
    """Stage DSM metadata and update remaining mirrors; no automatic rollback."""
    module_path = Path(__file__).with_name("dsm-mirror-transaction.py")
    spec = importlib.util.spec_from_file_location("mshell_mirror_transaction", module_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("system mirror helper unavailable")
    mirror = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mirror)
    fresh = inspect_selected_pool_cleanup(inventory(), loader, selected)
    if fresh != plan:
        raise RuntimeError("pool or system identity changed before staging")
    vg = plan["pool"]["block"]["vg_name"]
    paths = {"space_table": "var/lib/space/space_table",
             "space_resource": "var/lib/space/space_resource",
             "pool_compatibility": "var/lib/space/pool_compatibility",
             "vspace_layer": "etc/space/vspace_layer.conf",
             "vg_backup": "etc/lvm/backup/" + vg}
    devices = [entry["partition"] for entry in plan["mirror_identity"]]
    selected_disk = plan["pool"]["block"]["disk"]["device"]
    selected_seq = plan["pool"]["block"]["diskseq"]
    def recheck():
        if disk_sequence(selected_disk) != selected_seq:
            raise RuntimeError("selected disk changed")
        with open("/proc/self/mountinfo", encoding="utf-8") as stream:
            mounted = {line.split()[2] for line in stream if len(line.split()) > 2}
        with open("/proc/swaps", encoding="utf-8") as stream:
            for line in list(stream)[1:]:
                name = line.split()[0] if line.split() else ""
                if name:
                    swap = os.stat(name)
                    mounted.add("%d:%d" % (os.major(swap.st_rdev), os.minor(swap.st_rdev)))
        for entry in plan["mirror_identity"]:
            if disk_sequence(entry["disk"]) != entry["diskseq"]:
                raise RuntimeError("system mirror disk changed")
            st = os.stat(entry["partition"])
            dev = "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev))
            holders = Path("/sys/class/block") / os.path.basename(entry["partition"]) / "holders"
            if (not stat.S_ISBLK(st.st_mode) or dev != entry["major_minor"] or dev in mounted
                    or not holders.is_dir() or any(holders.iterdir())):
                raise RuntimeError("system mirror identity or usage changed")
    recheck()
    helper_path = Path(__file__).with_name("dsm-btrfs-readonly.py")
    helper_spec = importlib.util.spec_from_file_location("mshell_dsm_runtime", helper_path)
    if helper_spec is None or helper_spec.loader is None:
        raise RuntimeError("DSM runtime helper unavailable")
    helper = importlib.util.module_from_spec(helper_spec)
    helper_spec.loader.exec_module(helper)
    cache = Path(plan["runtime_cache"])
    if cache.is_symlink() or helper.file_hash(cache) != plan["runtime_cache_sha256"]:
        raise RuntimeError("DSM runtime cache changed")
    print("Preparing DSM metadata changes on a temporary filesystem copy...", flush=True)
    with tempfile.TemporaryDirectory(prefix="mshell-runtime-") as temp:
        runtime = Path(temp) / "runtime"
        manifest = helper.extract_cached_runtime(cache, plan["runtime_version"], runtime)
        if "storage_sha256" not in manifest:
            raise RuntimeError("DSM storage tools unavailable")
        checker = [str(runtime / "ld-linux-x86-64.so.2"), "--library-path", str(runtime), str(runtime / "e2fsck")]
        size, changes = mirror.stage_mirror_changes(devices, paths, plan["originals"], plan["edits"], checker,
                                                   progress.mirror if progress else None)
    if inspect_selected_pool_cleanup(inventory(), loader, selected) != plan:
        raise RuntimeError("pool or system identity changed during staging")
    print("Writing DSM metadata to %s system mirrors; no automatic rollback." % len(devices), flush=True)
    if progress:
        progress('write', 82)
    written = mirror.apply_verified_changes(devices, changes, size, recheck)
    if progress:
        progress('write', 88, len(devices), len(devices))
    print("Verified system mirror blocks: %s" % written, flush=True)


def select_system_mirrors(data, system_uuid, filesystem_uuid, selected_disks, loader):
    """Identify surviving system RAID members; produces no write authority."""
    def normalized(value):
        return re.sub(r"[:-]", "", value or "").lower()
    if (not re.fullmatch(r"[0-9a-f]{32}", normalized(system_uuid)) or
            not re.fullmatch(r"[0-9a-f]{32}", normalized(filesystem_uuid))):
        raise ValueError("invalid system RAID or filesystem UUID")
    groups = [g for g in data.get("raid_groups", [])
              if normalized(g.get("uuid")) == normalized(system_uuid)]
    if len(groups) != 1:
        raise ValueError("system RAID missing or ambiguous")
    group = groups[0]
    members = group.get("members", [])
    slots = [member.get("member_uuid") for member in members]
    if (not group.get("system_candidate") or group.get("member_status") != "complete"
            or group.get("inconsistent") or not group.get("expected")
            or int(group["expected"]) != len(members) or None in slots
            or len(set(slots)) != len(slots)):
        raise ValueError("system RAID membership incomplete or ambiguous")
    disks = {disk["device"]: disk for disk in data.get("disks", [])}
    result = []
    for member in members:
        disk = disks.get(member.get("disk"))
        part = member.get("partition")
        if not disk or disk.get("errors") or disk.get("unverified_raid") or part not in disk.get("partitions", []):
            raise ValueError("system member not independently verified")
        signatures = [sig for sig in disk.get("signatures", []) if sig.get("device") == part]
        ext = [sig for sig in signatures if sig.get("type") == "ext4"]
        raids = [sig for sig in signatures if sig.get("type") == "linux_raid_member"]
        if (len(ext) != 1 or ext[0].get("uuid") != filesystem_uuid or len(raids) != 1
                or normalized(raids[0].get("uuid")) != normalized(system_uuid)):
            raise ValueError("system filesystem or RAID signature differs")
        if member["disk"] not in selected_disks:
            if os.path.realpath(member["disk"]) == os.path.realpath(loader):
                raise ValueError("loader disk is a system member")
            result.append(member)
    if len(result) < 2:
        raise ValueError("fewer than two system mirrors remain after selection")
    return result


def disk_sequence(device):
    try:
        with open("/sys/class/block/" + os.path.basename(device) + "/diskseq", encoding="ascii") as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def fields(output):
    result = {}
    for line in output.splitlines():
        key, sep, value = line.partition("=")
        if sep and key.startswith("MD_"):
            result[key] = value
    return result


def examine_member(path):
    """Read native metadata first; validate byte-swapped 0.90 explicitly."""
    examine = run("mdadm", "--examine", "--export", path)
    metadata = fields(examine.stdout) if examine.returncode == 0 else {}
    if metadata.get("MD_UUID"):
        detail = run("mdadm", "--examine", path)
        checksum = re.search(r"^\s*Checksum\s*:\s*\S+\s+-\s+correct\s*$", detail.stdout, re.M)
        if detail.returncode == 0 and checksum:
            return metadata, metadata.get("MD_DEV_UUID"), None
        return {}, None, None
    swapped = run("mdadm", "--examine", "--metadata=0.swap", "--export", path)
    metadata = fields(swapped.stdout) if swapped.returncode == 0 else {}
    detail = run("mdadm", "--examine", "--metadata=0.swap", path)
    if not metadata.get("MD_UUID") or detail.returncode:
        return {}, None, None
    checksum = re.search(r"^\s*Checksum\s*:\s*\S+\s+-\s+correct\s*$", detail.stdout, re.M)
    member = re.search(r"^this\s+(\d+)\s+\d+\s+\d+\s+\d+\s+", detail.stdout, re.M)
    working = re.search(r"^\s*Working Devices\s*:\s*(\d+)\s*$", detail.stdout, re.M)
    if not checksum or not member or not working or int(working.group(1)) < 1:
        return {}, None, None
    metadata["MD_DEVICES"] = working.group(1)
    return metadata, "0.swap-slot:" + member.group(1), "0.swap"


def classify(signatures, parts, errors, memberships, unverified_raid):
    """Return evidence-based labels; never infer installation history."""
    types = {entry.get("type") for entry in signatures}
    system_raid = []
    raid_devices = {entry.get("device") for entry in signatures
                    if entry.get("type") == "linux_raid_member"}
    for device in raid_devices:
        part_types = {entry.get("type") for entry in signatures
                      if entry.get("device") == device}
        if part_types.intersection({"ext4", "swap"}):
            system_raid.append(device)
    if errors:
        initialization = "inspection_failed"
    elif signatures or parts:
        initialization = "existing_layout_or_signatures"
    else:
        initialization = "no_visible_layout_or_signatures"
    return {"initialization": initialization,
            "data_raid": "not_confirmed",
            "system_or_swap_raid": "signature_unverified" if system_raid else "not_confirmed",
            "system_or_swap_candidates": sorted(system_raid),
            "signature_types": sorted(t for t in types if t)}


def inventory():
    if os.geteuid() != 0:
        raise RuntimeError("inventory must run as root")
    result = run("lsblk", "--json", "--bytes", "--list", "--paths",
                 "--output", "KNAME,PKNAME,TYPE,SIZE,START,MAJ:MIN,MODEL,SERIAL,TRAN,MOUNTPOINTS")
    if result.returncode:
        raise RuntimeError("lsblk failed: " + result.stderr.strip())
    nodes = json.loads(result.stdout)["blockdevices"]
    disks = []
    groups = {}
    for node in nodes:
        if node.get("type") != "disk":
            continue
        name = node["kname"]
        parts = [item for item in nodes if item.get("pkname") == name and item.get("type") == "part"]
        signatures = []
        errors = []
        unknown_raid = []
        memberships = []
        for item in [node] + parts:
            probe = run("wipefs", "--json", "--no-act", item["kname"])
            if probe.returncode:
                errors.append(item["kname"] + ": " + probe.stderr.strip())
                continue
            for sig in json.loads(probe.stdout).get("signatures", []):
                signatures.append({**sig, "device": item["kname"]})
                if sig.get("type") != "linux_raid_member":
                    continue
                metadata, member_id, metadata_type = examine_member(item["kname"])
                if not metadata.get("MD_UUID"):
                    unknown_raid.append({"device": item["kname"], "uuid": sig.get("uuid")})
                    if sig.get("uuid"):
                        uuid = "unverified:" + sig["uuid"]
                        group = groups.setdefault(uuid, {"uuid": uuid, "name": None,
                                                        "level": None, "expected": None,
                                                        "verified": False, "members": []})
                        group["members"].append({"partition": item["kname"], "disk": name,
                                                 "member_uuid": None})
                    continue
                uuid = metadata["MD_UUID"]
                group = groups.setdefault(uuid, {"uuid": uuid, "name": metadata.get("MD_NAME"),
                                                "level": metadata.get("MD_LEVEL"),
                                                "expected": metadata.get("MD_DEVICES"), "verified": True,
                                                "metadata": metadata_type, "members": []})
                if group.get("expected") != metadata.get("MD_DEVICES") or group.get("level") != metadata.get("MD_LEVEL") or group.get("metadata") != metadata_type:
                    group["inconsistent"] = True
                group["members"].append({"partition": item["kname"], "disk": name,
                                         "member_uuid": member_id})
                memberships.append(uuid)
        classification = classify(signatures, parts, errors, memberships, unknown_raid)
        disks.append({"device": name, "major_minor": node.get("maj:min"), "diskseq": disk_sequence(name),
                      "size": node.get("size"), "model": node.get("model"),
                      "serial": node.get("serial"), "transport": node.get("tran"),
                      "partitions": [p["kname"] for p in parts],
                      "partition_identity": [{key: p.get(key) for key in
                                              ("kname", "pkname", "size", "start", "maj:min")}
                                             for p in parts],
                      "signatures": signatures, "errors": errors,
                      "memberships": memberships, "unverified_raid": unknown_raid,
                      "pool_status": "unverified", "classification": classification})
    for group in groups.values():
        group["system_candidate"] = bool(group.get("members")) and all(
            any(sig.get("device") == member["partition"] and sig.get("type") in ("ext4", "swap")
                for disk in disks if disk["device"] == member["disk"] for sig in disk["signatures"])
            for member in group["members"])
        ids = [member.get("member_uuid") for member in group["members"]]
        try:
            expected = int(group.get("expected") or 0)
        except (TypeError, ValueError):
            expected = 0
        group["member_status"] = ("unverified" if not group.get("verified") or not expected or group.get("inconsistent") else
                                  "duplicate" if None in ids or len(ids) != len(set(ids)) else
                                  "incomplete" if len(ids) != expected else "complete")
    for node in nodes:
        if not (node.get("type") or "").startswith("raid"):
            continue
        detail = run("mdadm", "--detail", "--export", node["kname"])
        info = fields(detail.stdout) if detail.returncode == 0 else {}
        if info.get("MD_UUID") in groups:
            groups[info["MD_UUID"]]["active_device"] = node["kname"]
    pvs = run("pvs", "--reportformat", "json", "-o", "pv_name,vg_name")
    if pvs.returncode == 0:
        for report in json.loads(pvs.stdout).get("report", []):
            for pv in report.get("pv", []):
                for group in groups.values():
                    pv_name = pv.get("pv_name", "").strip()
                    if pv_name and group.get("active_device") and os.path.realpath(pv_name) == os.path.realpath(group["active_device"]):
                        group["vg_name"] = pv.get("vg_name", "").strip()
    by_uuid = {group["uuid"]: group for group in groups.values()}
    for disk in disks:
        related = [by_uuid[uuid] for uuid in disk["memberships"] if uuid in by_uuid]
        data_groups = [g for g in related if not g.get("system_candidate")]
        disk["classification"]["data_raid"] = "detected_pool_unverified" if data_groups else "not_confirmed"
        disk["raid_details"] = [{"uuid": g["uuid"], "name": g.get("name"), "vg_name": g.get("vg_name"),
                                 "system_candidate": g.get("system_candidate", False),
                                 "member_status": g.get("member_status"), "active_device": g.get("active_device")}
                                for g in related]
        disk["raid_details"].extend({"uuid": item.get("uuid") or "unknown", "member_status": "unverified"}
                                    for item in disk["unverified_raid"])
    views = {}
    for group in groups.values():
        vg = group.get("vg_name")
        key = "vg:" + vg if vg else "raid:" + group["uuid"]
        view = views.setdefault(key, {"id": key, "vg_name": vg, "pool_status": "unverified", "kind": "system_candidate" if group.get("system_candidate") else "data_or_unknown", "raid_uuids": [], "disks": []})
        view["raid_uuids"].append(group["uuid"])
        view["disks"] = sorted(set(view["disks"]) | {member["disk"] for member in group["members"]})
    return {"version": 1, "disks": disks, "raid_groups": list(groups.values()),
            "views": list(views.values()), "lvm_inspection": "ok" if pvs.returncode == 0 else "failed"}


def identity(disk):
    return {key: disk.get(key) for key in ("device", "major_minor", "size", "model", "serial", "transport")}


def data_pool_candidates(data, loader):
    """Read-only candidates; never infer system partition safety from a number."""
    loader = validate_loader(loader, data)
    if data.get("lvm_inspection") != "ok":
        raise RuntimeError("LVM inspection failed")
    disks = {d["device"]: d for d in data["disks"]}
    result = []
    for view in data["views"]:
        vg = view.get("vg_name")
        if not vg or view.get("kind") == "system_candidate":
            continue
        groups = [g for g in data["raid_groups"] if g["uuid"] in view["raid_uuids"]]
        problems = []
        if not groups or len(groups) != len(view["raid_uuids"]):
            problems.append("RAID relationship incomplete")
        for group in groups:
            if (group.get("system_candidate") or group.get("member_status") != "complete"
                    or not group.get("members") or not group.get("active_device")
                    or group.get("vg_name") != vg):
                problems.append("RAID not fully verified and active")
            for member in group["members"]:
                disk = disks.get(member["disk"])
                part = member["partition"]
                if (not disk or os.path.realpath(member["disk"]) == loader
                        or disk["errors"] or disk["unverified_raid"]
                        or part not in disk["partitions"]):
                    problems.append("member identity or safety not verified")
                    continue
                sigs = [s for s in disk["signatures"] if s["device"] == part]
                if (len(sigs) != 1 or sigs[0].get("type") != "linux_raid_member"):
                    problems.append("data member has unexpected signatures")
                overlaps = [g for g in data["raid_groups"] if g["uuid"] != group["uuid"]
                            and any(m["partition"] == part for m in g["members"])]
                if overlaps:
                    problems.append("data member overlaps another array")
        result.append({"vg_name": vg, "raid_uuids": view["raid_uuids"],
                       "members": [m for g in groups for m in g["members"]],
                       "eligible_for_further_checks": not problems,
                       "problems": sorted(set(problems))})
    return result


def run_data_pool_steps(steps, recheck, execute):
    """Execute an independently validated plan; stop and report partial work."""
    completed = []
    for index, step in enumerate(steps):
        try:
            recheck(step, tuple(completed))
            execute(step)
        except Exception as exc:
            pending = [s["name"] for s in steps[index + 1:]]
            raise RuntimeError(
                "data pool cleanup stopped; completed=" + ", ".join(completed)
                + "; failed or partially processed=" + step["name"]
                + "; not processed=" + ", ".join(pending)
                + "; reason=" + str(exc)
            ) from exc
        completed.append(step["name"])
    return completed


def data_pool_commands(vg, md, member, lv_names):
    """Construct the restricted single-array cleanup sequence; does not execute it."""
    if not re.fullmatch(r"vg[0-9]+", vg):
        raise RuntimeError("invalid VG name")
    if not re.fullmatch(r"/dev/md[0-9]+", md):
        raise RuntimeError("invalid RAID device")
    if not re.fullmatch(r"/dev/(?:sd[a-z]+[0-9]+|nvme[0-9]+n[0-9]+p[0-9]+|mmcblk[0-9]+p[0-9]+)", member):
        raise RuntimeError("invalid member partition")
    if not lv_names or len(lv_names) != len(set(lv_names)):
        raise RuntimeError("invalid LV list")
    if any(not re.fullmatch(r"[A-Za-z0-9_+][A-Za-z0-9_.+-]*", name) for name in lv_names):
        raise RuntimeError("invalid LV name")
    steps = [{"name": "deactivate " + vg, "argv": ["vgchange", "-an", "--", vg]}]
    steps.extend({"name": "remove LV " + name,
                  "argv": ["lvremove", "--devices", md, "-y", "/dev/" + vg + "/" + name]}
                 for name in lv_names)
    steps.extend([
        {"name": "remove VG", "argv": ["vgremove", "--devices", md, "-y", vg]},
        {"name": "remove PV", "argv": ["pvremove", "--devices", md, "-y", md]},
        {"name": "stop RAID", "argv": ["mdadm", "--stop", md]},
        {"name": "remove RAID superblock", "argv": ["mdadm", "--zero-superblock", member]},
    ])
    return steps


def data_pool_identity(data, loader, vg):
    """Capture a fail-closed, read-only identity for one complete data pool."""
    candidates = [item for item in data_pool_candidates(data, loader)
                  if item["vg_name"] == vg]
    if len(candidates) != 1 or not candidates[0]["eligible_for_further_checks"]:
        raise RuntimeError("data pool is missing, ambiguous or not fully verified")
    candidate = candidates[0]
    groups = [group for group in data["raid_groups"]
              if group["uuid"] in candidate["raid_uuids"]]
    if len(groups) != 1 or len(groups[0]["members"]) != 1:
        raise RuntimeError("only single-array single-member pools are supported")
    group = groups[0]
    member = group["members"][0]
    disk = next(d for d in data["disks"] if d["device"] == member["disk"])
    if disk.get("diskseq") is None or not member.get("member_uuid"):
        raise RuntimeError("disk or RAID member identity unavailable")
    return {"vg_name": vg, "raid_uuid": group["uuid"],
            "raid_device": group["active_device"], "member": member,
            "disk": identity(disk), "diskseq": disk["diskseq"]}


def data_pool_lvm_identity(vg, md):
    """Capture VG, PV and LV identities without changing the devices."""
    def rows(command, key, columns):
        result = run(command, "--reportformat", "json", "-o", columns)
        if result.returncode:
            raise RuntimeError(command + " inspection failed: " + result.stderr.strip())
        try:
            return [{k: v.strip() if isinstance(v, str) else v for k, v in item.items()}
                    for report in json.loads(result.stdout)["report"]
                    for item in report.get(key, [])]
        except (ValueError, KeyError, TypeError) as exc:
            raise RuntimeError(command + " returned invalid JSON") from exc
    vg_rows = [row for row in rows("vgs", "vg", "vg_name,vg_uuid,pv_count,lv_count")
               if row.get("vg_name") == vg]
    pv_rows = [row for row in rows("pvs", "pv", "pv_name,pv_uuid,vg_name,vg_uuid")
               if row.get("vg_name") == vg]
    lv_rows = [row for row in rows("lvs", "lv", "vg_name,lv_name,lv_uuid,lv_attr")
               if row.get("vg_name") == vg]
    if (len(vg_rows) != 1 or len(pv_rows) != 1 or not lv_rows
            or os.path.realpath(pv_rows[0].get("pv_name", "")) != os.path.realpath(md)
            or not vg_rows[0].get("vg_uuid") or not pv_rows[0].get("pv_uuid")
            or pv_rows[0].get("vg_uuid") != vg_rows[0]["vg_uuid"]
            or any(not row.get("lv_uuid") or not row.get("lv_name") for row in lv_rows)
            or int(vg_rows[0]["pv_count"]) != 1
            or int(vg_rows[0]["lv_count"]) != len(lv_rows)):
        raise RuntimeError("LVM pool identity incomplete or unsupported")
    return {"vg": vg_rows[0], "pv": pv_rows[0],
            "lvs": sorted(lv_rows, key=lambda row: row["lv_name"])}


def data_pool_plan(data, loader, vg):
    """Build a read-only single-member plan; no cleanup is performed."""
    block = data_pool_identity(data, loader, vg)
    lvm = data_pool_lvm_identity(vg, block["raid_device"])
    commands = data_pool_commands(vg, block["raid_device"],
                                  block["member"]["partition"],
                                  [row["lv_name"] for row in lvm["lvs"]])
    return {"version": 1, "loader": os.path.realpath(loader),
            "block": block, "lvm": lvm, "commands": commands}


def recheck_data_pool_plan(plan, data, loader):
    """Reject any change before executing the first destructive operation."""
    current = data_pool_plan(data, loader, plan["block"]["vg_name"])
    if current != plan:
        raise RuntimeError("data pool identity changed; rebuild plan")


def validate_loader(loader, inventory_data):
    loader = os.path.realpath(loader)
    disks = [d for d in inventory_data["disks"] if os.path.realpath(d["device"]) == loader]
    if len(disks) != 1:
        raise RuntimeError("loader disk identity cannot be verified")
    return loader


def extended_containers(disk):
    nested = {s["device"] for s in disk["signatures"]
              if s.get("type") in ("dos", "gpt") and s["device"] != disk["device"]}
    if not nested:
        return []
    result = run("sfdisk", "--json", disk["device"])
    if result.returncode:
        raise RuntimeError("cannot verify extended partition table: " + disk["device"])
    table = json.loads(result.stdout).get("partitiontable", {})
    if table.get("label") != "dos":
        raise RuntimeError("nested partition table requires further verification: " + disk["device"])
    entries = table.get("partitions", [])
    allowed = {e.get("node") for e in entries if str(e.get("type", "")).lower() in ("5", "05", "0x05", "f", "0f", "0x0f", "85", "0x85")}
    if not nested.issubset(set(disk["partitions"])):
        raise RuntimeError("nested partition table is not a verified extended container: " + disk["device"])
    containers = nested & allowed
    for path in nested - containers:
        # A normal data partition can contain a stale DOS signature alongside
        # RAID metadata. It is not an extended container; wipe it as a partition.
        if not any(s["device"] == path and s.get("type") == "linux_raid_member"
                   for s in disk["signatures"]):
            raise RuntimeError("nested partition table is not a verified extended container: " + path)
    for path in containers:
        signatures = [s for s in disk["signatures"] if s["device"] == path]
        if any(s.get("type") != "dos" for s in signatures):
            raise RuntimeError("extended container has unexpected signatures: " + path)
    return sorted(containers)


def check_idle(disk, allowed_holders=()):
    if disk["diskseq"] is None or disk_sequence(disk["device"]) != disk["diskseq"]:
        raise RuntimeError("disk sequence unavailable or changed: " + disk["device"])
    with open("/proc/self/mountinfo", encoding="utf-8") as f:
        mount_devices = {line.split()[2] for line in f if len(line.split()) > 2}
    for path in [disk["device"]] + disk["partitions"]:
        if not os.path.exists(path):
            raise RuntimeError("device disappeared: " + path)
        stat = os.stat(path)
        if "%d:%d" % (os.major(stat.st_rdev), os.minor(stat.st_rdev)) in mount_devices:
            raise RuntimeError("device is mounted: " + path)
        holders = "/sys/class/block/" + os.path.basename(path) + "/holders"
        if not os.path.isdir(holders):
            raise RuntimeError("holders unavailable: " + path)
        if set(os.listdir(holders)) - set(allowed_holders):
            raise RuntimeError("device has active holders: " + path)
        info = run("findmnt", "--noheadings", "--source", path)
        if info.returncode not in (0, 1):
            raise RuntimeError("mount check failed: " + path)
        if info.returncode == 0:
            raise RuntimeError("device is mounted: " + path)
    targets = {os.stat(path).st_rdev for path in [disk["device"]] + disk["partitions"]}
    with open("/proc/swaps", encoding="utf-8") as f:
        for line in list(f)[1:]:
            if line.split() and os.stat(line.split()[0]).st_rdev in targets:
                raise RuntimeError("device is used as swap")


def deactivation_plan(data, chosen):
    """Authorize only complete, selected, non-system md -> LVM stacks."""
    selected = {d["device"] for d in chosen}
    arrays = {}
    for group in data["raid_groups"]:
        if not any(m["disk"] in selected for m in group["members"]):
            continue
        active = group.get("active_device")
        if not active:
            continue
        if (group.get("system_candidate") or group.get("member_status") != "complete"
                or any(m["disk"] not in selected for m in group["members"])
                or not group.get("vg_name")):
            raise RuntimeError("active RAID is not a complete selected data pool: " + active)
        arrays[os.path.basename(active)] = group
    if not arrays:
        return {"arrays": [], "vgs": []}
    pvs = run("pvs", "--reportformat", "json", "-o", "pv_name,vg_name")
    vgs = run("vgs", "--reportformat", "json", "-o", "vg_name,vg_uuid")
    if pvs.returncode or vgs.returncode:
        raise RuntimeError("cannot verify LVM dependencies")
    pv_rows = [p for r in json.loads(pvs.stdout)["report"] for p in r.get("pv", [])]
    vg_ids = {v["vg_name"].strip(): v["vg_uuid"].strip().replace("-", "")
              for r in json.loads(vgs.stdout)["report"] for v in r.get("vg", [])}
    names = sorted({g["vg_name"] for g in arrays.values()})
    for vg in names:
        expected = {os.path.realpath(g["active_device"]) for g in arrays.values() if g["vg_name"] == vg}
        actual = {os.path.realpath(p["pv_name"].strip()) for p in pv_rows if p["vg_name"].strip() == vg}
        if not expected or actual != expected or not vg_ids.get(vg):
            raise RuntimeError("VG has unselected or unknown physical volumes: " + vg)
    mounts = set()
    with open("/proc/self/mountinfo", encoding="utf-8") as f:
        mounts.update(line.split()[2] for line in f if len(line.split()) > 2)
    with open("/proc/swaps", encoding="utf-8") as f:
        for line in list(f)[1:]:
            if line.split():
                st = os.stat(line.split()[0])
                mounts.add("%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev)))
    for md, group in arrays.items():
        base = "/sys/class/block/" + md
        with open(base + "/dev", encoding="ascii") as f:
            if f.read().strip() in mounts:
                raise RuntimeError("active RAID is mounted or swap: " + md)
        slaves = set(os.listdir(base + "/slaves"))
        if slaves != {os.path.basename(m["partition"]) for m in group["members"]}:
            raise RuntimeError("RAID slave membership changed: " + md)
        for holder in os.listdir(base + "/holders"):
            hbase = "/sys/class/block/" + holder
            with open(hbase + "/dm/uuid", encoding="ascii") as f:
                if not f.read().strip().startswith("LVM-" + vg_ids[group["vg_name"]]):
                    raise RuntimeError("unexpected RAID holder: " + holder)
            if os.listdir(hbase + "/holders"):
                raise RuntimeError("nested device holder: " + holder)
            with open(hbase + "/dev", encoding="ascii") as f:
                if f.read().strip() in mounts:
                    raise RuntimeError("LVM volume is mounted or swap: " + holder)
    return {"arrays": sorted(arrays), "vgs": names}


def checked_plan(data, loader, requested, recovery=False, scope="group"):
    loader = validate_loader(loader, data)
    if data.get("lvm_inspection") != "ok":
        raise RuntimeError("LVM inspection failed")
    by_name = {d["device"]: d for d in data["disks"]}
    if not requested or len(set(requested)) != len(requested):
        raise RuntimeError("invalid disk selection")
    chosen = []
    for name in requested:
        d = by_name.get(name)
        if not d or os.path.realpath(name) == loader:
            raise RuntimeError("invalid disk or loader disk selected: " + name)
        if d["errors"]:
            raise RuntimeError("disk inspection failed: " + name)
        if d["unverified_raid"] and not (recovery and scope == "individual"):
            raise RuntimeError("RAID membership unverified: " + name + " (" +
                               ", ".join(item["device"] for item in d["unverified_raid"]) + ")")
        extended_containers(d)
        chosen.append(d)
    for group in data["raid_groups"]:
        if not any(member["disk"] in requested for member in group["members"]):
            continue
        if not recovery and (group.get("metadata") != "0.swap" or not group.get("system_candidate")):
            raise RuntimeError("data RAID or pool metadata detected: " + group["uuid"] +
                               "; remove the storage pool in DSM first")
        ids = [m.get("member_uuid") for m in group["members"]]
        ambiguous = group.get("inconsistent") or not group.get("expected") or None in ids or len(ids) != len(set(ids))
        incomplete = bool(group.get("expected")) and int(group["expected"]) != len(ids)
        if (ambiguous and not (recovery and scope == "individual")) or (incomplete and not recovery):
            raise RuntimeError("RAID has missing or duplicate members: " + group["uuid"])
    deactivate = deactivation_plan(data, chosen) if recovery else {"arrays": [], "vgs": []}
    for disk in chosen:
        check_idle(disk, deactivate["arrays"])
    return chosen


def deactivate_selected(data, chosen, expected):
    """Stop only the previously confirmed, fully selected inactive-use stack."""
    current = deactivation_plan(data, chosen)
    if current != expected:
        raise RuntimeError("deactivation targets changed; rescan")
    for vg in current["vgs"]:
        if not re.fullmatch(r"[a-zA-Z0-9_+.][a-zA-Z0-9_+.-]*", vg) or vg.startswith("-"):
            raise RuntimeError("invalid VG name")
        proc = run("vgchange", "-an", "--", vg)
        if proc.returncode:
            raise RuntimeError("VG deactivation failed: " + vg + ": " + proc.stderr.strip())
        print("Deactivated VG: " + vg, flush=True)
    for md in current["arrays"]:
        if not re.fullmatch(r"md[0-9]+", md):
            raise RuntimeError("invalid RAID device: " + md)
        proc = run("mdadm", "--stop", "/dev/" + md)
        if proc.returncode:
            raise RuntimeError("RAID stop failed: " + md + ": " + proc.stderr.strip())
        print("Stopped RAID: " + md, flush=True)
    for disk in chosen:
        check_idle(disk)


def initialize_disk(disk):
    check_idle(disk)
    extended = extended_containers(disk)
    paths = [p for p in disk["partitions"] if p not in extended] + extended + [disk["device"]]
    for path in paths:
        check_idle(disk)
        proc = run("wipefs", "--all", "--force", "--lock=nonblock", path)
        if proc.returncode:
            raise RuntimeError("wipe failed: " + path + ": " + proc.stderr.strip())
        print(proc.stdout, end="", flush=True)
        verify_part = run("wipefs", "--json", "--no-act", path)
        if verify_part.returncode or json.loads(verify_part.stdout).get("signatures"):
            raise RuntimeError("signature verification failed: " + path)
    if any(s.get("device") == disk["device"] and s.get("type") in ("dos", "gpt")
           for s in disk["signatures"]):
        proc = run("blockdev", "--rereadpt", disk["device"])
        if proc.returncode:
            raise RuntimeError("partition reread failed: " + disk["device"] + ": " + proc.stderr.strip())
    verify = run("wipefs", "--json", "--no-act", disk["device"])
    if verify.returncode or json.loads(verify.stdout).get("signatures"):
        raise RuntimeError("verification failed: " + disk["device"])


def initialize_many(disks, progress=None):
    for index, disk in enumerate(disks):
        try:
            if progress:
                progress('wipe', 90 + 9 * index / len(disks), index, len(disks))
            initialize_disk(disk)
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            print("FAILED or partially processed: " + disk["device"], flush=True)
            for remaining in disks[index + 1:]:
                print("NOT PROCESSED: " + remaining["device"], flush=True)
            raise RuntimeError(str(error)) from error
        print("COMPLETED (unrecognized residual metadata cannot be excluded): " + disk["device"], flush=True)
        if progress:
            progress('wipe', 90 + 9 * (index + 1) / len(disks), index + 1, len(disks))
    if progress:
        progress('complete', 100)


def main():
    if len(sys.argv) == 1:
        print(json.dumps(inventory(), ensure_ascii=False, indent=2))
        return
    if len(sys.argv) < 4 or sys.argv[1] not in ("plan", "apply", "recovery-plan", "recovery-apply"):
        raise RuntimeError("usage: inventory | [recovery-]plan LOADER DISK... | [recovery-]apply LOADER PLANFILE")
    operation, loader = sys.argv[1:3]
    recovery = operation.startswith("recovery-")
    with open("/run/mshell-disk-initialize.lock", "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if operation in ("plan", "recovery-plan"):
            scope = "group"
            args = sys.argv[3:]
            if args and args[0] in ("--individual", "--group"):
                scope, args = args[0][2:], args[1:]
            data = inventory()
            chosen = checked_plan(data, loader, args, recovery=recovery, scope=scope)
            related = [group for group in data["raid_groups"]
                       if any(member["disk"] in args for member in group["members"])]
            cleanup = selected_pool_cleanup(data, loader, args) if recovery else None
            print(json.dumps({"version": 1, "recovery": recovery, "scope": scope, "loader": os.path.realpath(loader),
                              "disks": chosen, "raid_groups": related,
                              "pool_cleanup": cleanup,
                              "deactivation": deactivation_plan(data, chosen) if recovery else {"arrays": [], "vgs": []}}, ensure_ascii=False, indent=2))
            return
        if len(sys.argv) != 4:
            raise RuntimeError("apply accepts exactly one plan file")
        with open(sys.argv[3], encoding="utf-8") as f:
            plan = json.load(f)
        if plan.get("version") != 1 or plan.get("recovery") is not recovery or plan.get("scope") not in ("group", "individual") or plan.get("loader") != os.path.realpath(loader):
            raise RuntimeError("invalid or changed loader plan")
        old = plan.get("disks", [])
        data = inventory()
        requested = [d["device"] for d in old]
        fresh = checked_plan(data, loader, requested, recovery=recovery, scope=plan["scope"])
        related = [group for group in data["raid_groups"]
                   if any(member["disk"] in requested for member in group["members"])]
        if old != fresh or plan.get("raid_groups") != related:
            raise RuntimeError("device identity or configuration changed; rescan")
        if recovery:
            cleanup = selected_pool_cleanup(data, loader, requested)
            if cleanup != plan.get("pool_cleanup"):
                raise RuntimeError("DSM pool cleanup plan changed; rescan")
            progress = InitializationProgress()
            progress('inspect', 0)
            if cleanup is not None:
                execute_pool_cleanup(cleanup, loader, requested, progress)
            progress('deactivate', 89)
            deactivate_selected(data, fresh, plan.get("deactivation"))
        else:
            progress = None
        initialize_many(fresh, progress)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        print("inventory failed: " + str(error), file=sys.stderr)
        sys.exit(1)
