#!/usr/bin/env python3
"""Guarded block transaction primitives; not a disk initialization command."""
import hashlib
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import tempfile


def collect_sysfs_graph(devices, sysfs_root="/sys"):
    """Read partition parents and stacked-device slaves, without changing them."""
    root = Path(sysfs_root).resolve(strict=True)
    graph, active = {}, set()

    def inspect(device):
        if not isinstance(device, str) or not re.fullmatch(r"[0-9]+:[0-9]+", device):
            raise ValueError("invalid block device identifier")
        if device in active:
            raise ValueError("cyclic sysfs block graph")
        if device in graph:
            return
        active.add(device)
        try:
            node = (root / "dev/block" / device).resolve(strict=True)
        except OSError as exc:
            raise ValueError("sysfs block device unavailable: " + device) from exc
        if not node.is_relative_to(root) or (node / "dev").read_text().strip() != device:
            raise ValueError("sysfs block identity changed")
        slaves = node / "slaves"
        partition = (node / "partition").exists()
        if not partition and not slaves.is_dir():
            raise ValueError("sysfs slaves unavailable")
        parents = []
        for slave in slaves.iterdir() if slaves.is_dir() else ():
            resolved = slave.resolve(strict=True)
            if not resolved.is_relative_to(root):
                raise ValueError("sysfs slave escapes root")
            parents.append((resolved / "dev").read_text().strip())
        if partition:
            if parents:
                raise ValueError("partition has unexpected slaves")
            parents.append((node.parent / "dev").read_text().strip())
        if len(parents) != len(set(parents)):
            raise ValueError("duplicate sysfs dependency")
        for parent in parents:
            inspect(parent)
        active.remove(device)
        graph[device] = sorted(parents)

    for device in devices:
        inspect(device)
    return graph


def validate_backup_location(backup_mount, protected_devices, dependencies, fs_type):
    """Reject volatile or storage-dependent backup mounts (read-only planning).

    All identifiers are kernel major:minor strings. Dependencies must provide
    a complete child-to-parent graph, including an empty list for leaf disks.
    The caller is responsible for obtaining a verified graph from sysfs and
    detecting stacked mounts before using this routine.
    """
    if fs_type in {"tmpfs", "ramfs", "overlay", "proc", "sysfs", "devtmpfs"}:
        raise ValueError("backup storage is volatile or not independently verifiable")
    if not backup_mount or not protected_devices:
        raise ValueError("backup or protected device identity missing")
    active, visited = set(), set()

    def visit(device):
        if device in active:
            raise ValueError("cyclic block dependency")
        if device in visited:
            return
        if device not in dependencies:
            raise ValueError("incomplete block dependency graph")
        active.add(device)
        for parent in dependencies[device]:
            visit(parent)
        active.remove(device)
        visited.add(device)

    visit(backup_mount)
    protected = set()
    for device in protected_devices:
        visited.clear()
        visit(device)
        protected.update(visited)
    visited.clear()
    visit(backup_mount)
    if visited & protected:
        raise ValueError("backup shares a block dependency with a protected device")
    return True


def checked_changes(changes, size):
    """Validate an ordered set of non-overlapping, aligned before/after blocks."""
    if not changes:
        raise ValueError("empty transaction")
    end = 0
    for offset, before, after in changes:
        if (not isinstance(offset, int) or offset < end or offset % 4096 or
                not isinstance(before, bytes) or not isinstance(after, bytes) or
                len(before) != 4096 or len(after) != 4096 or offset + 4096 > size):
            raise ValueError("invalid or overlapping transaction block")
        end = offset + 4096


def ext4_filesystem_size(fd, partition_size):
    """Find the ext4 boundary and reserve the final 64 KiB for md metadata."""
    superblock = os.pread(fd, 1024, 1024)
    if len(superblock) != 1024 or struct.unpack_from("<H", superblock, 0x38)[0] != 0xEF53:
        raise ValueError("ext4 superblock unavailable")
    log_block = struct.unpack_from("<I", superblock, 0x18)[0]
    if log_block != 2:
        raise ValueError("unsupported ext4 block size")
    features = struct.unpack_from("<I", superblock, 0x60)[0]
    state = struct.unpack_from("<H", superblock, 0x3A)[0]
    if not state & 1 or state & 2 or features & 0x4:
        raise ValueError("ext4 is not clean or needs journal recovery")
    blocks = struct.unpack_from("<I", superblock, 0x04)[0]
    if features & 0x80:
        blocks |= struct.unpack_from("<I", superblock, 0x150)[0] << 32
    size = blocks * 4096
    if size <= 0 or partition_size < 65536 or size > partition_size - 65536:
        raise ValueError("ext4 overlaps reserved RAID metadata region")
    return size


def copy_sparse_filesystem(source_fd, destination, filesystem_size, progress=None):
    """Copy filesystem bytes into a new sparse staging file, never the RAID tail."""
    if filesystem_size <= 0 or filesystem_size % 4096:
        raise ValueError("invalid filesystem size")
    fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
    try:
        for offset in range(0, filesystem_size, 4 * 1024 * 1024):
            count = min(4 * 1024 * 1024, filesystem_size - offset)
            data = os.pread(source_fd, count, offset)
            if len(data) != count:
                raise OSError("short source filesystem read")
            # A single non-zero block must not allocate an entire 4 MiB run
            # on the Alpine tmpfs. Write only non-zero aligned blocks.
            for position in range(0, count, 4096):
                block = data[position:position + 4096]
                if block.strip(b"\0"):
                    if os.pwrite(fd, block, offset + position) != len(block):
                        raise OSError("short staging filesystem write")
            space = os.fstatvfs(fd)
            if space.f_bavail * space.f_frsize < 512 * 1024 * 1024:
                raise OSError("insufficient staging space; leaving RAM reserve")
            if progress:
                progress(offset + count, filesystem_size)
        os.ftruncate(fd, filesystem_size)
        os.fsync(fd)
    finally:
        os.close(fd)


def apply_staged_metadata(root, files, originals, edits):
    """Change explicitly named files inside a staging mount only.

    The caller must prove root is a dedicated disposable staging mount. No
    block device or production mount may be passed as root.
    """
    root = Path(root).resolve(strict=True)
    if set(files) != set(originals) or set(files) != set(edits):
        raise ValueError("staged metadata selection differs")
    paths = {}
    for key, relative in files.items():
        candidate = root / relative
        path = candidate.resolve(strict=True)
        if not path.is_relative_to(root) or path != candidate or not path.is_file():
            raise ValueError("unsafe staged metadata path")
        if path.stat().st_nlink != 1 or path.read_text(encoding="utf-8") != originals[key]:
            raise ValueError("staged metadata changed or has multiple links")
        paths[key] = path
    for key, path in paths.items():
        value = edits[key]
        if value is None:
            path.unlink()
            parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
            try:
                os.fsync(parent)
            finally:
                os.close(parent)
            continue
        if not isinstance(value, str):
            raise ValueError("invalid staged metadata replacement")
        fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            data = value.encode("utf-8")
            os.ftruncate(fd, 0)
            while data:
                written = os.write(fd, data)
                if written <= 0:
                    raise OSError("short staged metadata write")
                data = data[written:]
            os.fsync(fd)
        finally:
            os.close(fd)


def collect_mirror_changes(original, modified, mirrors, filesystem_size, max_changed_blocks=4096, progress=None):
    """Compare a staging image to all mirror preimages without writing them.

    Inputs are already-open, independently verified file descriptors. Only
    filesystem bytes are considered; RAID metadata beyond the supplied size
    is deliberately excluded. A mismatch anywhere prevents returning a plan.
    """
    if filesystem_size <= 0 or filesystem_size % 4096 or len(mirrors) < 2:
        raise ValueError("invalid filesystem size or mirror count")
    if len(set(mirrors)) != len(mirrors) or max_changed_blocks < 1:
        raise ValueError("invalid mirror identities or change limit")
    changes = []
    chunk_size = 4 * 1024 * 1024
    for base in range(0, filesystem_size, chunk_size):
        count = min(chunk_size, filesystem_size - base)
        before = os.pread(original, count, base)
        after = os.pread(modified, count, base)
        if len(before) != count or len(after) != count:
            raise OSError("short filesystem read")
        for fd in mirrors:
            if os.pread(fd, count, base) != before:
                raise ValueError("system mirror content differs")
        if progress:
            progress(base + count, filesystem_size)
        if before == after:
            continue
        for offset in range(0, count, 4096):
            old, new = before[offset:offset + 4096], after[offset:offset + 4096]
            if old != new:
                changes.append((base + offset, old, new))
                if len(changes) > max_changed_blocks:
                    raise ValueError("filesystem changes exceed safety limit")
    checked_changes(changes, filesystem_size)
    return changes


def stage_mirror_changes(mirror_paths, files, originals, edits, checker=None, progress=None):
    """Produce a block change set on a disposable sparse ext4 image only.

    This does not write to any mirror. Caller must separately establish device
    identity, exclusion from mounts/holders, and free staging space.
    """
    if len(mirror_paths) < 2 or len(set(mirror_paths)) != len(mirror_paths):
        raise ValueError("at least two distinct mirrors required")
    root = Path(tempfile.mkdtemp(prefix="mshell-stage-"))
    image, mountpoint = root / "system.img", root / "mount"
    mountpoint.mkdir(mode=0o700)
    fds, mounted = [], False
    try:
        for path in mirror_paths:
            fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
            fds.append(fd)
            if not stat.S_ISBLK(os.fstat(fd).st_mode):
                raise ValueError("mirror must be a block device")
        if len({os.fstat(fd).st_rdev for fd in fds}) != len(fds):
            raise ValueError("duplicate mirror device")
        partition_sizes = [struct.unpack("Q", fcntl.ioctl(fd, 0x80081272, bytes(8)))[0] for fd in fds]
        if len(set(partition_sizes)) != 1:
            raise ValueError("system mirror sizes differ")
        size = ext4_filesystem_size(fds[0], partition_sizes[0])
        if any(ext4_filesystem_size(fd, length) != size for fd, length in zip(fds, partition_sizes)):
            raise ValueError("system filesystem sizes differ")
        copy_sparse_filesystem(fds[0], image, size,
                               (lambda n, total: progress('copy', n, total)) if progress else None)
        if progress:
            progress('prepare', 0, 1)
        subprocess.run(["mount", "-t", "ext4", "-o", "loop,rw,noload", str(image), str(mountpoint)], check=True)
        mounted = True
        apply_staged_metadata(mountpoint, files, originals, edits)
        subprocess.run(["umount", str(mountpoint)], check=True)
        mounted = False
        if checker:
            if progress:
                progress('check', 0, 1)
            checked = subprocess.run([*checker, "-fn", str(image)], capture_output=True, text=True)
            if checked.returncode:
                raise RuntimeError("DSM e2fsck rejected staging image: " + (checked.stdout + checked.stderr)[-2000:])
        staged = os.open(image, os.O_RDONLY | os.O_CLOEXEC)
        try:
            if ext4_filesystem_size(staged, partition_sizes[0]) != size:
                raise ValueError("staged filesystem boundary changed")
            return size, collect_mirror_changes(fds[0], staged, fds, size,
                progress=(lambda n, total: progress('compare', n, total)) if progress else None)
        finally:
            os.close(staged)
    finally:
        for fd in fds:
            os.close(fd)
        if mounted:
            unmount = subprocess.run(["umount", str(mountpoint)], check=False)
            if unmount.returncode:
                # Never recursively remove an active mount. Leave it for inspection.
                print("staging mount remains; manual unmount required: " + str(mountpoint), flush=True)
            else:
                mounted = False
        if not mounted:
            if image.exists():
                image.unlink()
            mountpoint.rmdir()
            root.rmdir()


def apply_verified_changes(paths, changes, filesystem_size, recheck):
    """Write matching mirror blocks without backup or rollback.

    Not a standalone entry point: the caller must prove complete RAID
    membership, mounted/active exclusion, and explicit destructive consent.
    Failure can leave partial changes and is always reported as such.
    """
    checked_changes(changes, filesystem_size)
    if len(paths) < 2 or len(set(paths)) != len(paths):
        raise ValueError("at least two distinct mirrors required")
    fds, written = [], []
    try:
        recheck()
        for path in paths:
            fd = os.open(path, os.O_RDWR | os.O_EXCL | os.O_CLOEXEC)
            fds.append(fd)
            st = os.fstat(fd)
            if not stat.S_ISBLK(st.st_mode):
                raise ValueError("mirror must be a block device")
            size = struct.unpack("Q", fcntl.ioctl(fd, 0x80081272, bytes(8)))[0]
            if size < filesystem_size:
                raise ValueError("mirror is smaller than filesystem")
        if len({os.fstat(fd).st_rdev for fd in fds}) != len(fds):
            raise ValueError("duplicate mirror device")
        for fd in fds:
            if any(os.pread(fd, 4096, pos) != before for pos, before, _ in changes):
                raise ValueError("mirror preimage mismatch")
        for path, fd in zip(paths, fds):
            recheck()
            for pos, before, after in changes:
                if os.pread(fd, 4096, pos) != before:
                    raise RuntimeError("mirror block changed during operation")
                if os.pwrite(fd, after, pos) != 4096:
                    raise OSError("short mirror write")
                written.append((path, pos))
            os.fsync(fd)
            if any(os.pread(fd, 4096, pos) != after for pos, _, after in changes):
                raise OSError("mirror write verification failed")
    except BaseException as exc:
        raise RuntimeError("mirror update stopped; partial writes possible; blocks written="
                           + str(len(written)) + "; completed=" + repr(written)
                           + "; reason=" + str(exc)) from exc
    finally:
        for fd in fds:
            os.close(fd)
    return len(written)


def write_journal(directory, device_identities, changes, size):
    """Persist an immutable recovery plan before any mirror write.

    Device identities must be established independently by the caller; merely
    recording them here does not authenticate a device on recovery.
    """
    checked_changes(changes, size)
    if (len(device_identities) < 2 or
            any(not isinstance(x, str) or not x or len(x) > 512 for x in device_identities) or
            len(set(device_identities)) != len(device_identities)):
        raise ValueError("invalid mirror identities")
    payload = b"".join(offset.to_bytes(8, "little") + before + after
                       for offset, before, after in changes)
    metadata = {"version": 1, "devices": device_identities, "size": size,
                "count": len(changes), "sha256": hashlib.sha256(payload).hexdigest()}
    root = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for name, content in (("mirror-preimages.bin", payload),
                              ("mirror-plan.json", json.dumps(metadata, sort_keys=True).encode())):
            fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600, dir_fd=root)
            with os.fdopen(fd, "wb") as stream:
                stream.write(content)
                stream.flush()
                os.fsync(stream.fileno())
        os.fsync(root)
    finally:
        os.close(root)
    return metadata


def apply_transaction(paths, changes, size, backup_dir):
    """Apply to exclusive block devices; persist preimages before writing.

    Does not discover devices or invoke any filesystem operations. Caller must
    independently verify device identity, mount state, RAID membership, and
    backup location. Not wired into production initialization.
    """
    checked_changes(changes, size)
    if len(paths) < 2 or len(set(paths)) != len(paths):
        raise ValueError("at least two distinct mirrors required")
    descriptors = []
    backup_fd = None
    changed = []
    try:
        for path in paths:
            fd = os.open(path, os.O_RDWR | os.O_EXCL | os.O_CLOEXEC)
            descriptors.append(fd)
            if not stat.S_ISBLK(os.fstat(fd).st_mode):
                raise ValueError("mirror must be a block device")
        ids = [os.fstat(fd).st_rdev for fd in descriptors]
        if len(set(ids)) != len(ids):
            raise ValueError("duplicate block device")
        for fd in descriptors:
            for offset, before, _ in changes:
                if os.pread(fd, 4096, offset) != before:
                    raise ValueError("mirror preimage mismatch")
        backup_fd = os.open(backup_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        name = "mirror-preimages.bin"
        output = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600, dir_fd=backup_fd)
        with os.fdopen(output, "wb") as stream:
            for offset, before, after in changes:
                stream.write(offset.to_bytes(8, "little") + before + after)
            stream.flush()
            os.fsync(stream.fileno())
        os.fsync(backup_fd)
        for fd in descriptors:
            for offset, before, after in changes:
                # Recheck each block immediately before changing it.
                if os.pread(fd, 4096, offset) != before:
                    raise RuntimeError("mirror changed during transaction")
                changed.append((fd, offset, before))
                if os.pwrite(fd, after, offset) != 4096:
                    raise OSError("short mirror write")
            os.fsync(fd)
            if any(os.pread(fd, 4096, offset) != after for offset, _, after in changes):
                raise OSError("mirror verification failed")
        return hashlib.sha256(open(os.path.join(backup_dir, name), "rb").read()).hexdigest()
    except BaseException as error:
        failures = []
        for fd, offset, before in reversed(changed):
            try:
                if os.pwrite(fd, before, offset) != 4096:
                    raise OSError("short rollback write")
                os.fsync(fd)
                if os.pread(fd, 4096, offset) != before:
                    raise OSError("rollback verification failed")
            except OSError as exc:
                failures.append(str(exc))
        if failures:
            raise RuntimeError("rollback failed; manual recovery required: " + "; ".join(failures)) from error
        raise
    finally:
        if backup_fd is not None:
            os.close(backup_fd)
        for fd in descriptors:
            os.close(fd)
