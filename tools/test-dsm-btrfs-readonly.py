#!/usr/bin/env python3
import importlib.util
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("tool", Path(__file__).with_name("dsm-btrfs-readonly.py"))
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


class ArchiveTests(unittest.TestCase):
    def test_extended_cache_roundtrip_and_legacy_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bundle = root / "bundle"
            bundle.mkdir()
            for name in (*tool.FILES, *tool.STORAGE_TOOLS):
                (bundle / name).write_bytes(name.encode())
            manifest = {"schema": 1, "version": {"buildnumber": "90080"},
                        "sha256": {n: tool.file_hash(bundle / n) for n in tool.FILES},
                        "storage_sha256": {n: tool.file_hash(bundle / n) for n in tool.STORAGE_TOOLS}}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            source = root / "base.tar"
            with tarfile.open(source, "w") as archive:
                for name in tool.ESSENTIAL:
                    item = tarfile.TarInfo(name)
                    item.size = 1
                    archive.addfile(item, io.BytesIO(b"x"))
            mini = root / "mini.pat"
            tool.create_mini_pat(source, bundle, mini)
            restored = root / "restored"
            result = tool.extract_cached_runtime(mini, manifest["version"], restored)
            self.assertEqual(result["storage_sha256"], manifest["storage_sha256"])
            self.assertEqual((restored / "mdadm").read_bytes(), b"mdadm")
            (restored / "debugfs").write_bytes(b"bad")
            with self.assertRaises(ValueError):
                tool.validate_bundle(restored, result)

    def test_replacing_runtime_preserves_loader_and_netconsole(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base, bundle = root / "base.tar", root / "bundle"
            bundle.mkdir()
            for name in tool.FILES:
                (bundle / name).write_bytes(name.encode())
            manifest = {"schema": 1, "version": {"buildnumber": "90080"},
                        "sha256": {n: tool.file_hash(bundle / n) for n in tool.FILES}}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            with tarfile.open(base, "w") as archive:
                for name in (*tool.ESSENTIAL, tool.NET, "extra-loader-data"):
                    item = tarfile.TarInfo(name)
                    item.size = 1
                    archive.addfile(item, io.BytesIO(b"x"))
            old, new = root / "old.pat", root / "new.pat"
            tool.create_mini_pat(base, bundle, old)
            for name in tool.STORAGE_TOOLS:
                (bundle / name).write_bytes(name.encode())
            manifest["storage_sha256"] = {n: tool.file_hash(bundle / n) for n in tool.STORAGE_TOOLS}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            tool.create_mini_pat(old, bundle, new, replace_runtime=True)
            tool.extract_cached_runtime(new, manifest["version"], root / "restored")
            with tarfile.open(new) as archive:
                self.assertEqual(archive.extractfile("./extra-loader-data").read(), b"x")
                self.assertEqual(archive.extractfile("./" + tool.NET).read(), b"x")

    def test_legacy_loader_cache_requires_verified_original(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base, bundle = root / "base.tar", root / "bundle"
            bundle.mkdir()
            for name in tool.FILES:
                (bundle / name).write_bytes(name.encode())
            identity = dict(majorversion="7", minorversion="4", micro="1", buildnumber="90080", smallfixnumber="0")
            manifest = {"schema": 1, "version": identity,
                        "sha256": {n: tool.file_hash(bundle / n) for n in tool.FILES}}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            with tarfile.open(base, "w") as archive:
                for name in tool.ESSENTIAL:
                    data = ("\n".join(k + '="' + v + '"' for k, v in identity.items()) + "\n").encode() if name == "VERSION" else b"x"
                    item = tarfile.TarInfo(name)
                    item.size = len(data)
                    archive.addfile(item, io.BytesIO(data))
            old = root / "old.pat"
            tool.create_mini_pat(base, bundle, old)
            before = old.read_bytes()
            with self.assertRaisesRegex(ValueError, "verified original PAT"):
                tool.loader_cache(old, root / "result.pat", None)
            self.assertEqual(old.read_bytes(), before)
            self.assertFalse((root / "result.pat").exists())

    def test_installed_runtime_is_an_independent_cache_baseline(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache, installed = root / "cache", root / "installed"
            cache.mkdir()
            (installed / "usr/sbin").mkdir(parents=True)
            (installed / "usr/lib").mkdir()
            (installed / "etc.defaults").mkdir()
            (installed / "etc.defaults/VERSION").write_text(
                'majorversion="7"\nminorversion="4"\nmicro="1"\nbuildnumber="90080"\nsmallfixnumber="2"\n')
            for name in tool.FILES:
                (cache / name).write_bytes(name.encode())
                folder = "usr/sbin" if name == "btrfs" else "usr/lib"
                (installed / folder / name).write_bytes(name.encode())
            manifest = {"schema": 1, "version": dict(majorversion="7", minorversion="4",
                        micro="1", buildnumber="90080", smallfixnumber="0"),
                        "sha256": {n: tool.file_hash(cache / n) for n in tool.FILES}}
            self.assertTrue(tool.validate_against_installed(cache, manifest, installed))
            (installed / "usr/lib/libc.so.6").write_bytes(b"different")
            with self.assertRaises(ValueError):
                tool.validate_against_installed(cache, manifest, installed)
    def test_mini_pat_preserves_loader_and_rejects_missing_essentials(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bundle = root / "bundle"
            bundle.mkdir()
            for name in tool.FILES:
                (bundle / name).write_bytes(name.encode())
            manifest = {"schema": 1, "sha256": {n: tool.file_hash(bundle / n) for n in tool.FILES}}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            source = root / "source.tar"
            with tarfile.open(source, "w") as archive:
                for name in ("zImage", "rd.gz", "GRUB_VER", "grub_cksum.syno", "VERSION",
                             "usr/lib/modules/netconsole.ko", "extra-loader-data"):
                    item = tarfile.TarInfo("./" + name)
                    item.size = 1
                    archive.addfile(item, io.BytesIO(b"x"))
            mini = root / "mini.pat"
            tool.create_mini_pat(source, bundle, mini)
            with tarfile.open(mini) as archive:
                names = archive.getnames()
                self.assertIn("./usr/lib/modules/netconsole.ko", names)
                self.assertEqual(archive.extractfile("./extra-loader-data").read(), b"x")
                self.assertIn("./mshell-btrfs/btrfs", names)
                self.assertIn("./mshell-btrfs/manifest.json", names)
            manifest["version"] = {"buildnumber": "90080"}
            (bundle / "manifest.json").write_text(__import__("json").dumps(manifest))
            another = root / "versioned.pat"
            tool.create_mini_pat(source, bundle, another)
            restored = root / "restored"
            tool.extract_cached_runtime(another, {"buildnumber": "90080"}, restored)
            self.assertEqual((restored / "btrfs").read_bytes(), b"btrfs")
            installed = root / "installed"
            (installed / "etc.defaults").mkdir(parents=True)
            (installed / "etc.defaults/VERSION").write_text(
                'majorversion="7"\nminorversion="4"\nmicro="1"\nbuildnumber="90080"\nsmallfixnumber="0"\n')
            (installed / "usr/lib").mkdir(parents=True)
            (installed / "usr/sbin").mkdir()
            for n in tool.FILES:
                (installed / ("usr/sbin" if n == "btrfs" else "usr/lib") / n).write_bytes(n.encode())
            # Full version identity is required; a partial cache manifest is rejected.
            with self.assertRaises(ValueError):
                tool.discover_installed_cache(root, installed, root / "selected")
            with self.assertRaises(ValueError):
                tool.extract_cached_runtime(another, {"buildnumber": "wrong"}, root / "bad")
            with self.assertRaises(FileExistsError):
                tool.create_mini_pat(source, bundle, mini)

    def test_bundle_preparation_is_complete_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "hda1.tgz"
            with tarfile.open(archive, "w:gz") as t:
                for name in (*tool.FILES, *tool.STORAGE_TOOLS):
                    path = ("usr/sbin/" if name in ("btrfs", "mdadm", "e2fsck", "debugfs") else "usr/lib/") + name
                    data = name.encode()
                    entry = tarfile.TarInfo(path)
                    entry.size = len(data)
                    t.addfile(entry, io.BytesIO(data))
            dest = root / "runtime"
            manifest = tool.prepare_runtime_bundle(archive, {"buildnumber": "90080"}, dest,
                                                   {"pat_sha256": "1" * 64})
            self.assertTrue(tool.validate_bundle(dest, manifest))
            self.assertEqual(set(manifest["storage_sha256"]), set(tool.STORAGE_TOOLS))
            (dest / "mdadm").write_bytes(b"tampered")
            with self.assertRaises(ValueError):
                tool.validate_bundle(dest, manifest)
            with self.assertRaises(ValueError):
                tool.prepare_runtime_bundle(archive, {}, dest, {"pat_sha256": "1" * 64})

    def test_config_download_checks_md5_before_publishing(self):
        config = {"SA6400": {"7.4.1-90080-0": {
            "url": "https://global.synologydownload.com/download/DSM/test.pat",
            "sum": "900150983cd24fb0d6963f7d28e17f72"}}}
        def fake_curl(*args):
            Path(args[args.index("--output") + 1]).write_bytes(b"abc")
        def publish(source, destination):
            __import__("os").link(source, destination)
            source.unlink()
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(tool, "call", side_effect=fake_curl), mock.patch.object(tool, "publish_noreplace", side_effect=publish):
            dst = Path(tmp) / "result.pat"
            result = tool.download_pat_from_config(config, "SA6400", "7.4.1-90080-0", dst)
            self.assertEqual(dst.read_bytes(), b"abc")
            self.assertEqual(result["pat_sha256"], tool.file_hash(dst))
            with self.assertRaises(ValueError):
                tool.download_pat_from_config(config, "SA6400", "7.4.1-90080-0", dst)
            dst.unlink()
            config["SA6400"]["7.4.1-90080-0"]["sum"] = "0" * 32
            with self.assertRaises(ValueError):
                tool.download_pat_from_config(config, "SA6400", "7.4.1-90080-0", dst)
            self.assertFalse(dst.exists())

    def test_exact_pat_metadata_and_md5(self):
        config = {"SA6400": {"7.4.1-90080-0": {
            "url": "https://global.synologydownload.com/download/DSM/test.pat",
            "sum": "900150983cd24fb0d6963f7d28e17f72"}}}
        url, md5 = tool.pat_source_metadata(config, "SA6400", "7.4.1-90080-0")
        with tempfile.TemporaryDirectory() as tmp:
            pat = Path(tmp) / "test.pat"
            pat.write_bytes(b"abc")
            self.assertEqual(len(tool.verify_pat_md5(pat, md5)), 64)
            with self.assertRaises(ValueError):
                tool.verify_pat_md5(pat, "0" * 32)
        with self.assertRaises(ValueError):
            tool.pat_source_metadata(config, "SA6400", "7.4.1-90080-2")
        config["SA6400"]["7.4.1-90080-0"]["url"] = "https://evil.test/file.pat"
        with self.assertRaises(ValueError):
            tool.pat_source_metadata(config, "SA6400", "7.4.1-90080-0")

    def test_download_rejects_untrusted_origins_and_unpinned_hashes(self):
        with tempfile.TemporaryDirectory() as tmp:
            dst = Path(tmp) / "pat"
            for url, digest in (("http://global.synologydownload.com/a.pat", "0" * 64),
                                ("https://global.synologydownload.com.evil.test/a.pat", "0" * 64),
                                ("https://global.synologydownload.com/a.pat", "not-a-hash")):
                with self.assertRaises(ValueError):
                    tool.fetch_pinned_pat(url, digest, dst)

    def test_download_does_not_replace_existing_pat(self):
        with tempfile.TemporaryDirectory() as tmp:
            dst = Path(tmp) / "pat"
            dst.write_bytes(b"original")
            with mock.patch.object(tool, "call") as call:
                with self.assertRaises(ValueError):
                    tool.fetch_pinned_pat("https://global.synologydownload.com/a.pat", "0" * 64, dst)
                call.assert_not_called()
            self.assertEqual(dst.read_bytes(), b"original")

    def test_manifest_checks_all_files_and_rejects_tampering(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in tool.FILES:
                (root / name).write_bytes(name.encode())
            manifest = {"schema": 1, "sha256": {name: tool.file_hash(root / name) for name in tool.FILES}}
            self.assertTrue(tool.validate_bundle(root, manifest))
            (root / "btrfs").write_bytes(b"changed")
            with self.assertRaises(ValueError):
                tool.validate_bundle(root, manifest)
            del manifest["sha256"]["btrfs"]
            with self.assertRaises(ValueError):
                tool.validate_bundle(root, manifest)

    def test_bundle_selection_priority_and_scope(self):
        target = dict(platform="epyc7002", version="7.4.1", build="90080", update="0", arch="x86_64")
        base = dict(version="7.4.1", build="90080", update="0", arch="x86_64",
                    verified=True, files_verified=True, single_source=True)
        same = dict(base, platform="epyc7002", id="same")
        other = dict(base, platform="broadwellnk", id="other")
        self.assertEqual(tool.select_bundle(target, [other, same])["id"], "same")
        self.assertEqual(tool.select_bundle(target, [other])["id"], "other")
        self.assertIsNone(tool.select_bundle(dict(target, update="2"), [other]))
        self.assertIsNone(tool.select_bundle(target, [dict(other, single_source=False)]))
        self.assertIsNone(tool.select_bundle(dict(target, platform="unknown"), [other]))

    def test_symlink_resolves_inside_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "data.tar"
            with tarfile.open(path, "w") as t:
                item = tarfile.TarInfo("usr/lib/libfoo.so.1")
                item.type, item.linkname = tarfile.SYMTYPE, "libfoo.so.1.0"
                t.addfile(item)
                item = tarfile.TarInfo("usr/lib/libfoo.so.1.0")
                item.size = 2
                t.addfile(item, io.BytesIO(b"ok"))
            with tarfile.open(path) as t:
                tool.extract_regular(t, "usr/lib/libfoo.so.1", Path(tmp) / "out")
            self.assertEqual((Path(tmp) / "out").read_bytes(), b"ok")

    def test_link_escape_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "data.tar"
            with tarfile.open(path, "w") as t:
                item = tarfile.TarInfo("usr/lib/escape")
                item.type, item.linkname = tarfile.SYMTYPE, "../../../etc/shadow"
                t.addfile(item)
            with tarfile.open(path) as t, self.assertRaises(ValueError):
                tool.extract_regular(t, "usr/lib/escape", Path(tmp) / "out")


if __name__ == "__main__":
    unittest.main()
