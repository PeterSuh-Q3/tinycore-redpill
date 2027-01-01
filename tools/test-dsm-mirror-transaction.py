import importlib.util
import os
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("mirror", Path(__file__).with_name("dsm-mirror-transaction.py"))
mirror = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mirror)


class MirrorTransactionTests(unittest.TestCase):
    def test_sparse_copy_reports_actual_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / 'source'
            source.write_bytes(bytes(8192))
            events = []
            fd = os.open(source, os.O_RDONLY)
            try:
                mirror.copy_sparse_filesystem(fd, root / 'copy', 8192,
                                              lambda n, total: events.append((n, total)))
            finally:
                os.close(fd)
            self.assertEqual(events[-1], (8192, 8192))

    def test_sparse_staging_and_checked_metadata_edits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "source"
            source.write_bytes(b"a" * 4096 + bytes(4096) + b"unrelated-tail")
            fd = os.open(source, os.O_RDONLY)
            try:
                mirror.copy_sparse_filesystem(fd, root / "staged", 8192)
            finally:
                os.close(fd)
            self.assertEqual((root / "staged").read_bytes(), b"a" * 4096 + bytes(4096))
            mount = root / "mount"
            mount.mkdir()
            (mount / "one").write_text("old")
            (mount / "two").write_text("remove")
            mirror.apply_staged_metadata(mount, {"a": "one", "b": "two"},
                                         {"a": "old", "b": "remove"}, {"a": "new", "b": None})
            self.assertEqual((mount / "one").read_text(), "new")
            self.assertFalse((mount / "two").exists())
            with self.assertRaisesRegex(ValueError, "changed"):
                mirror.apply_staged_metadata(mount, {"a": "one"}, {"a": "old"}, {"a": "wrong"})
            self.assertEqual((mount / "one").read_text(), "new")

    def test_ext4_size_never_reaches_raid_tail(self):
        with tempfile.TemporaryFile() as image:
            superblock = bytearray(1024)
            struct.pack_into("<I", superblock, 0x04, 100)
            struct.pack_into("<I", superblock, 0x18, 2)
            struct.pack_into("<H", superblock, 0x38, 0xEF53)
            struct.pack_into("<H", superblock, 0x3A, 1)
            os.pwrite(image.fileno(), superblock, 1024)
            self.assertEqual(mirror.ext4_filesystem_size(image.fileno(), 100 * 4096 + 65536), 100 * 4096)
            with self.assertRaisesRegex(ValueError, "overlaps"):
                mirror.ext4_filesystem_size(image.fileno(), 100 * 4096 + 65535)
            struct.pack_into("<I", superblock, 0x18, 0)
            os.pwrite(image.fileno(), superblock, 1024)
            with self.assertRaisesRegex(ValueError, "block size"):
                mirror.ext4_filesystem_size(image.fileno(), 100 * 4096 + 65536)

    def test_staging_diff_checks_entire_mirrors_and_excludes_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            images = [root / name for name in ("source", "modified", "a", "b")]
            for path in images:
                path.write_bytes(b"a" * 8192 + b"tail")
            images[1].write_bytes(b"b" * 4096 + b"a" * 4096 + b"other-tail")
            fds = [__import__("os").open(path, __import__("os").O_RDONLY) for path in images]
            try:
                changes = mirror.collect_mirror_changes(fds[0], fds[1], fds[2:], 8192)
                self.assertEqual([(offset, len(old), len(new)) for offset, old, new in changes], [(0, 4096, 4096)])
                images[3].write_bytes(b"a" * 4096 + b"c" * 4096 + b"tail")
                with self.assertRaisesRegex(ValueError, "mirror content differs"):
                    mirror.collect_mirror_changes(fds[0], fds[1], fds[2:], 8192)
            finally:
                for fd in fds:
                    __import__("os").close(fd)

    def test_collect_sysfs_partition_and_raid_dependencies(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            disk = root / "devices/pci/block/sda"
            part = disk / "sda1"
            raid = root / "devices/virtual/block/md0"
            for node, dev in ((disk, "8:0"), (part, "8:1"), (raid, "9:0")):
                (node / "slaves").mkdir(parents=True)
                (node / "dev").write_text(dev + "\n")
            (part / "partition").write_text("1\n")
            (part / "slaves").rmdir()  # Linux partitions need not expose slaves.
            (raid / "slaves/sda1").symlink_to(part)
            devblock = root / "dev/block"
            devblock.mkdir(parents=True)
            for dev, node in (("8:0", disk), ("8:1", part), ("9:0", raid)):
                (devblock / dev).symlink_to(node)
            graph = mirror.collect_sysfs_graph(["9:0"], root)
            self.assertEqual(graph, {"8:0": [], "8:1": ["8:0"], "9:0": ["8:1"]})
            (disk / "dev").write_text("8:9\n")
            with self.assertRaises(ValueError):
                mirror.collect_sysfs_graph(["9:0"], root)

    def test_backup_must_be_independent_and_nonvolatile(self):
        graph = {"backup-part": ["backup-disk"], "backup-disk": [],
                 "system-part": ["system-disk"], "system-disk": [],
                 "other-part": ["system-disk"]}
        self.assertTrue(mirror.validate_backup_location("backup-part", ["system-part"], graph, "ext4"))
        with self.assertRaises(ValueError):
            mirror.validate_backup_location("other-part", ["system-part"], graph, "ext4")
        with self.assertRaises(ValueError):
            mirror.validate_backup_location("backup-part", ["system-part"], graph, "tmpfs")
        with self.assertRaises(ValueError):
            mirror.validate_backup_location("backup-part", ["missing"], graph, "ext4")

    def test_bounds_alignment_and_overlap(self):
        block = b"a" * 4096
        mirror.checked_changes([(0, block, block), (4096, block, block)], 8192)
        for changes in ([], [(1, block, block)], [(0, block, block), (0, block, block)],
                        [(4096, block, block)], [(0, b"short", block)]):
            with self.assertRaises(ValueError):
                mirror.checked_changes(changes, 4096)

    def test_regular_files_are_never_treated_as_devices(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "a", Path(tmp) / "b"
            a.write_bytes(b"a" * 4096)
            b.write_bytes(b"a" * 4096)
            with self.assertRaisesRegex(ValueError, "block device"):
                mirror.apply_transaction([str(a), str(b)], [(0, b"a" * 4096, b"b" * 4096)], 4096, tmp)
            self.assertEqual(a.read_bytes(), b"a" * 4096)
            self.assertEqual(b.read_bytes(), b"a" * 4096)


if __name__ == "__main__":
    unittest.main()
