#!/usr/bin/env python3
"""Block inventory and confirmed disk initialization for the menu.

Inventory is read-only; recovery-apply modifies explicitly selected disks.
Pool membership is reported only from available evidence.
"""
import json
import os
import fcntl
import subprocess
import sys
import re


def run(*args):
    return subprocess.run(args, text=True, capture_output=True, check=False)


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
    if nested != allowed.intersection(nested) or not nested.issubset(set(disk["partitions"])):
        raise RuntimeError("nested partition table is not a verified extended container: " + disk["device"])
    for path in nested:
        signatures = [s for s in disk["signatures"] if s["device"] == path]
        if any(s.get("type") != "dos" for s in signatures):
            raise RuntimeError("extended container has unexpected signatures: " + path)
    return sorted(nested)


def check_idle(disk):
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
        if os.listdir(holders):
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
    for disk in chosen:
        check_idle(disk)
    return chosen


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


def initialize_many(disks):
    for index, disk in enumerate(disks):
        try:
            initialize_disk(disk)
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            print("FAILED or partially processed: " + disk["device"], flush=True)
            for remaining in disks[index + 1:]:
                print("NOT PROCESSED: " + remaining["device"], flush=True)
            raise RuntimeError(str(error)) from error
        print("COMPLETED (unrecognized residual metadata cannot be excluded): " + disk["device"], flush=True)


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
            print(json.dumps({"version": 1, "recovery": recovery, "scope": scope, "loader": os.path.realpath(loader),
                              "disks": chosen, "raid_groups": related}, ensure_ascii=False, indent=2))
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
        initialize_many(fresh)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        print("inventory failed: " + str(error), file=sys.stderr)
        sys.exit(1)
