#!/usr/bin/env python3
"""Prepare a DSM btrfs runtime from a user-supplied PAT and inspect a read-only device."""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from urllib.parse import urlsplit

FILES = ("btrfs", "ld-linux-x86-64.so.2", "libuuid.so.1", "libblkid.so.1",
         "libz.so.1", "liblzo2.so.2", "libc.so.6")
# Optional extension: legacy bundles remain usable for Btrfs inspection.
STORAGE_TOOLS = ("mdadm", "e2fsck", "debugfs", "libext2fs.so.2",
                 "libcom_err.so.2", "libe2p.so.2", "libss.so.2")
VERSION_KEYS = ("majorversion", "minorversion", "micro", "buildnumber", "smallfixnumber")
# Cross-platform permission is evidence-specific. U0 90080 samples share the
# btrfs binary and passed readonly checks with their own libraries on x86_64.
VERIFIED_CROSS_PLATFORM = {
    ("7", "4", "1", "90080", "0", "x86_64"): frozenset(
        ("epyc7002", "v1000nk", "broadwellnk")),
}


def file_hash(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            h.update(block)
    return h.hexdigest()


def publish_noreplace(source, destination):
    """Atomically publish on the same filesystem without hard links or overwrite."""
    libc = ctypes.CDLL(None, use_errno=True)
    try:
        rename = libc.renameat2
    except AttributeError:
        raise OSError("renameat2 unavailable; refusing unsafe cache publication") from None
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(-100, os.fsencode(source), -100, os.fsencode(destination), 1) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def pat_source_metadata(config, model, release):
    """Resolve only an exact model/release entry from existing pats.json."""
    try:
        entry = config[model][release]
        url, md5 = entry["url"], entry["sum"]
        parsed = urlsplit(url)
        if (parsed.scheme != "https" or parsed.hostname not in
                ("global.synologydownload.com", "global.download.synology.com")
                or parsed.username or parsed.password or parsed.port not in (None, 443)
                or parsed.fragment or not parsed.path.lower().endswith(".pat")
                or not isinstance(md5, str) or not re.fullmatch(r"[0-9a-fA-F]{32}", md5)):
            raise ValueError("invalid source metadata")
        return url, md5.lower()
    except (KeyError, TypeError):
        raise ValueError("exact PAT source metadata unavailable") from None


def verify_pat_md5(path, expected):
    """Compare existing project metadata; MD5 does not authenticate a PAT."""
    if not re.fullmatch(r"[0-9a-fA-F]{32}", expected):
        raise ValueError("invalid expected MD5")
    h = hashlib.md5()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            h.update(block)
    if h.hexdigest() != expected.lower():
        raise ValueError("PAT MD5 mismatch")
    return file_hash(path)


def download_pat_from_config(config, model, release, destination):
    """Download to a new temporary file; verify before exposing it."""
    url, expected_md5 = pat_source_metadata(config, model, release)
    destination = Path(destination)
    if destination.exists():
        raise ValueError("destination already exists")
    with tempfile.TemporaryDirectory(prefix=".pat-download-", dir=destination.parent) as tmp:
        partial = Path(tmp) / "download.pat"
        call("curl", "--fail", "--silent", "--show-error", "--proto", "=https",
             "--max-redirs", "0", "--output", str(partial), "--", url)
        digest = verify_pat_md5(partial, expected_md5)
        publish_noreplace(partial, destination)
        return {"source_url": url, "metadata_md5": expected_md5, "pat_sha256": digest}


def fetch_pinned_pat(url, expected_sha256, destination):
    """Download only an explicitly SHA-256-pinned Synology HTTPS PAT."""
    parsed = urlsplit(url)
    if (parsed.scheme != "https" or parsed.hostname not in
            ("global.synologydownload.com", "global.download.synology.com")
            or parsed.username or parsed.password or parsed.port not in (None, 443)
            or not parsed.path.lower().endswith(".pat") or parsed.fragment
            or not re.fullmatch(r"[0-9a-f]{64}", expected_sha256)):
        raise ValueError("untrusted PAT URL or SHA-256")
    # Restrict redirects as well as the initial URL to the official host.
    if destination.exists():
        raise ValueError("download destination already exists")
    host = parsed.hostname
    call("curl", "--fail", "--silent", "--show-error", "--location",
         "--proto", "=https", "--proto-redir", "=https",
         "--max-redirs", "0", "--output", str(destination), "--", url)
    if file_hash(destination) != expected_sha256:
        destination.unlink(missing_ok=True)
        raise ValueError("downloaded PAT hash mismatch")
    return host


def validate_bundle(root, manifest):
    """Verify every runtime file against the bundle's manifest."""
    if not isinstance(manifest, dict) or manifest.get("schema") != 1:
        raise ValueError("invalid runtime manifest")
    hashes = manifest.get("sha256")
    if not isinstance(hashes, dict) or set(hashes) != set(FILES):
        raise ValueError("runtime manifest must identify every required file")
    for name in FILES:
        expected = hashes[name]
        path = root / name
        if (not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected)
                or path.is_symlink() or not path.is_file() or file_hash(path) != expected):
            raise ValueError("runtime file mismatch: " + name)
    extra = manifest.get("storage_sha256")
    if extra is not None:
        if not isinstance(extra, dict) or set(extra) != set(STORAGE_TOOLS):
            raise ValueError("incomplete DSM storage tool bundle")
        for name in STORAGE_TOOLS:
            path = root / name
            digest = extra[name]
            if (not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)
                    or path.is_symlink() or not path.is_file() or file_hash(path) != digest):
                raise ValueError("storage tool mismatch: " + name)
    return True


def validate_against_installed(root, manifest, installed_root):
    """Require the installed DSM runtime itself to match every cached file."""
    validate_bundle(root, manifest)
    installed_version = version(installed_root / "etc.defaults/VERSION")
    cached_version = manifest.get("version")
    if not isinstance(cached_version, dict) or any(
            cached_version.get(key) != installed_version.get(key)
            for key in ("majorversion", "minorversion", "micro", "buildnumber")):
        raise ValueError("installed DSM version or build differs")
    for name in FILES:
        path = installed_root / ("usr/sbin" if name == "btrfs" else "usr/lib") / name
        # DSM symlinks must resolve inside the mounted DSM filesystem.
        resolved = path.resolve(strict=True)
        if not resolved.is_relative_to(installed_root.resolve()) or not resolved.is_file():
            raise ValueError("installed DSM path escapes system root: " + name)
        if file_hash(resolved) != manifest["sha256"][name]:
            raise ValueError("installed DSM runtime differs: " + name)
    return True


def select_bundle(target, candidates):
    """Return a matching coherent runtime bundle, never a replacement PAT."""
    keys = ("version", "build", "update", "arch")
    if any(not target.get(key) for key in ("platform", *keys)):
        raise ValueError("target identity incomplete")
    eligible = [c for c in candidates if c.get("verified") is True
                and c.get("files_verified") is True
                and c.get("single_source") is True
                and all(c.get(k) == target[k] for k in keys)]
    same = sorted((c for c in eligible if c.get("platform") == target["platform"]),
                  key=lambda c: str(c.get("id", "")))
    if same:
        return same[0]
    parts = str(target["version"]).split(".")
    if len(parts) != 3:
        return None
    allowed = VERIFIED_CROSS_PLATFORM.get((*parts, str(target["build"]),
                                            str(target["update"]), target["arch"]), frozenset())
    if target["platform"] not in allowed:
        return None
    other = sorted((c for c in eligible if c.get("platform") in allowed),
                   key=lambda c: (c["platform"], str(c.get("id", ""))))
    return other[0] if other else None


def call(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, **kwargs)


def version(path):
    pairs = dict(re.findall(r'^([A-Za-z0-9_]+)="([^"\n]*)"\s*$', path.read_text(), re.M))
    if any(not pairs.get(k, "").isdigit() for k in VERSION_KEYS):
        raise ValueError("VERSION is missing numeric version fields")
    return {k: pairs[k] for k in VERSION_KEYS}


def extract_regular(archive, source, destination):
    """Follow archive-internal links only; never write archive paths to disk."""
    members = {m.name.lstrip("./"): m for m in archive.getmembers()}
    name, seen = source, set()
    while True:
        if name in seen or name not in members:
            raise ValueError("missing or circular archive member: " + name)
        seen.add(name)
        member = members[name]
        if member.isfile():
            if member.size > 32 * 1024 * 1024:
                raise ValueError("unexpected file size: " + name)
            with archive.extractfile(member) as inp, destination.open("xb") as out:
                shutil.copyfileobj(inp, out)
            os.chmod(destination, 0o700)
            return
        if not (member.issym() or member.islnk()):
            raise ValueError("non-regular archive member: " + name)
        from posixpath import normpath, dirname
        target = member.linkname
        name = normpath(target.lstrip("/") if target.startswith("/") else
                        (dirname(name) + "/" + target if member.issym() else target))
        if name == ".." or name.startswith("../"):
            raise ValueError("archive link escapes root")


def prepare_runtime_bundle(hda1, expected_version, destination, metadata):
    """Create a complete runtime bundle in a new directory without overwriting."""
    if destination.exists():
        raise ValueError("runtime destination already exists")
    if not isinstance(metadata, dict) or not re.fullmatch(
            r"[0-9a-f]{64}", metadata.get("pat_sha256", "")):
        raise ValueError("verified PAT provenance required")
    with tempfile.TemporaryDirectory(prefix=".btrfs-bundle-", dir=destination.parent) as tmp:
        staging = Path(tmp) / "runtime"
        staging.mkdir(mode=0o700)
        with tarfile.open(hda1, "r:*") as archive:
            for name in FILES:
                extract_regular(archive, ("usr/sbin/" if name == "btrfs" else "usr/lib/") + name, staging / name)
            for name in STORAGE_TOOLS:
                source = ("usr/sbin/" if name in ("mdadm", "e2fsck", "debugfs") else "usr/lib/") + name
                extract_regular(archive, source, staging / name)
        manifest = {"schema": 1, "version": expected_version, "source": metadata,
                    "sha256": {name: file_hash(staging / name) for name in FILES},
                    "storage_sha256": {name: file_hash(staging / name) for name in STORAGE_TOOLS}}
        validate_bundle(staging, manifest)
        (staging / "manifest.json").write_text(json.dumps(manifest, sort_keys=True), encoding="utf-8")
        if destination.exists():
            raise ValueError("runtime destination appeared during preparation")
        os.rename(staging, destination)
        return manifest


ESSENTIAL = ("zImage", "rd.gz", "GRUB_VER", "grub_cksum.syno", "VERSION")
NET = "usr/lib/modules/netconsole.ko"
CATALOG = Path("/home/tc/redpill-load/config/pats.json")


def create_mini_pat(source, bundle, destination, net=None, replace_runtime=False):
    """Copy verified loader essentials and a verified runtime to a new tar."""
    manifest_path = bundle / "manifest.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        raise ValueError("runtime manifest unavailable")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    validate_bundle(bundle, manifest)
    essential = ESSENTIAL
    with tarfile.open(source, "r:*") as archive:
        mapping = {}
        preserved = []
        for entry in archive.getmembers():
            name = entry.name[2:] if entry.name.startswith("./") else entry.name
            if name in ("", "."):
                continue
            if name.startswith("/") or ".." in Path(name).parts:
                raise ValueError("unsafe or existing Btrfs entry in mini PAT: " + name)
            if name == "mshell-btrfs" or name.startswith("mshell-btrfs/"):
                if replace_runtime:
                    continue
                raise ValueError("existing Btrfs entry in mini PAT: " + name)
            if name in {item[0] for item in preserved}:
                raise ValueError("duplicate mini PAT entry: " + name)
            if not (entry.isfile() or entry.isdir() or entry.issym() or entry.islnk()):
                raise ValueError("unsupported mini PAT entry: " + name)
            preserved.append((name, entry))
            if name in essential or name == "usr/lib/modules/netconsole.ko":
                if name in mapping or not entry.isfile():
                    raise ValueError("ambiguous or non-regular mini PAT entry: " + name)
                mapping[name] = entry
        if any(name not in mapping for name in essential):
            raise ValueError("loader essential missing; refusing to create mini PAT")
        with destination.open("xb") as stream:
            try:
                with tarfile.open(fileobj=stream, mode="w") as output:
                    root = tarfile.TarInfo("./")
                    root.type = tarfile.DIRTYPE
                    root.mode = 0o755
                    output.addfile(root)
                    for name, entry in preserved:
                        entry.name = "./" + name
                        output.addfile(entry, archive.extractfile(entry) if entry.isfile() else None)
                    if net and NET not in mapping:
                        output.add(net, arcname="./" + NET, recursive=False)
                    for name in (*FILES, *(STORAGE_TOOLS if "storage_sha256" in manifest else ()), "manifest.json"):
                        output.add(bundle / name, arcname="./mshell-btrfs/" + name, recursive=False)
            except BaseException:
                destination.unlink(missing_ok=True)
                raise


def extract_cached_runtime(mini_pat, expected_version, destination):
    """Restore only explicitly named regular files; verify before returning."""
    if destination.exists():
        raise ValueError("runtime destination already exists")
    with tempfile.TemporaryDirectory(prefix=".btrfs-read-", dir=destination.parent) as tmp:
        staging = Path(tmp) / "runtime"
        staging.mkdir(mode=0o700)
        with tarfile.open(mini_pat, "r:*") as archive:
            names = [m.name[2:] if m.name.startswith("./") else m.name
                     for m in archive.getmembers()]
            for name in (*FILES, "manifest.json"):
                member = "mshell-btrfs/" + name
                if names.count(member) != 1:
                    raise ValueError("missing or duplicate cached runtime member: " + name)
                extract_regular(archive, member, staging / name)
            manifest = json.loads((staging / "manifest.json").read_text(encoding="utf-8"))
            if "storage_sha256" in manifest:
                for name in STORAGE_TOOLS:
                    member = "mshell-btrfs/" + name
                    if names.count(member) != 1:
                        raise ValueError("missing or duplicate cached storage tool: " + name)
                    extract_regular(archive, member, staging / name)
        if manifest.get("version") != expected_version:
            raise ValueError("cached runtime DSM version mismatch")
        validate_bundle(staging, manifest)
        if destination.exists():
            raise ValueError("runtime destination appeared during preparation")
        os.rename(staging, destination)
        return manifest


def discover_installed_cache(cache_dir, installed_root, destination):
    """Select a cache only when its runtime matches the installed DSM."""
    if not cache_dir.is_dir() or destination.exists():
        raise ValueError("cache directory unavailable or destination exists")
    version(installed_root / "etc.defaults/VERSION")
    for path in sorted(cache_dir.glob("*.pat")):
        if path.is_symlink() or not path.is_file() or not tarfile.is_tarfile(path):
            continue
        with tempfile.TemporaryDirectory(prefix=".btrfs-candidate-", dir=destination.parent) as temp:
            candidate = Path(temp) / "runtime"
            try:
                # The installed runtime hash comparison permits verified
                # update differences but not a different DSM base build.
                with tarfile.open(path, "r:*") as archive:
                    member = archive.getmember("./mshell-btrfs/manifest.json")
                    if not member.isfile() or member.size > 65536:
                        continue
                    info = archive.extractfile(member)
                    if info is None:
                        continue
                    manifest = json.load(info)
                extract_cached_runtime(path, manifest["version"], candidate)
                validate_against_installed(candidate, manifest, installed_root)
                os.rename(candidate, destination)
                return path, manifest
            except (OSError, ValueError, KeyError, TypeError, tarfile.TarError, json.JSONDecodeError):
                continue
    raise ValueError("no verified cached Btrfs runtime matches installed DSM")


def build_mini(source, target, hda, provenance, installed=None):
    """Package a verified extraction, or validate and reuse an existing mini."""
    before = file_hash(target) if target.exists() else None
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        bundle = work / "runtime"
        with tarfile.open(source) as archive:
            extract_regular(archive, "VERSION", work / "VERSION")
            identity = version(work / "VERSION")
            names = {m.name.removeprefix("./") for m in archive}
            if not set(ESSENTIAL) <= names:
                raise ValueError("missing loader files")
        net = None
        if hda:
            if any(name == "mshell-btrfs" or name.startswith("mshell-btrfs/") for name in names):
                # Validate the old runtime before replacing it; never trust an
                # unverified cache merely because the new PAT is genuine.
                extract_cached_runtime(source, identity, work / "old-runtime")
            manifest = prepare_runtime_bundle(hda, identity, bundle, provenance)
            if installed:
                validate_against_installed(bundle, manifest, installed)
            with tarfile.open(hda) as archive:
                if any(m.name.removeprefix("./") == NET for m in archive):
                    net = work / "netconsole.ko"
                    extract_regular(archive, NET, net)
        else:
            extract_cached_runtime(source, identity, bundle)
        with tempfile.TemporaryDirectory(dir=target.parent) as stage:
            mini = Path(stage) / "new.pat"
            if hda:
                create_mini_pat(source, bundle, mini, net, replace_runtime=True)
            else:
                shutil.copyfile(source, mini)
            restored = extract_cached_runtime(mini, identity, work / "verify")
            if installed:
                validate_against_installed(work / "verify", restored, installed)
            if target.is_symlink():
                raise ValueError("unsafe cache destination")
            if before is not None:
                if file_hash(target) != before:
                    raise ValueError("Mini PAT changed during preparation")
                os.replace(mini, target)
            else:
                publish_noreplace(mini, target)


def loader_cache(source, target, receipt, config_path=None, model=None, release=None, extractor=None):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        with tarfile.open(source) as archive:
            members = {m.name.removeprefix("./"): m for m in archive}
            if "hda1.tgz" not in members:
                old_version = work / "old-version"
                extract_regular(archive, "VERSION", old_version)
                old_identity = version(old_version)
                old_bundle = work / "old-bundle"
                old_manifest = extract_cached_runtime(source, old_identity, old_bundle)
                if "storage_sha256" in old_manifest:
                    return build_mini(source, target, None, None)
                if not all((config_path, model, release, extractor)):
                    raise ValueError("legacy Mini PAT requires verified original PAT to add storage tools")
                pat = work / "original.pat"
                config = json.loads(Path(config_path).read_text(encoding="utf-8"))
                provenance = download_pat_from_config(config, model, release, pat)
                extracted = work / "original"
                extracted.mkdir()
                call(extractor, "-i", str(pat), "-d", str(extracted), "-f", "VERSION", "hda1.tgz")
                new_identity = version(extracted / "VERSION")
                if any(old_identity[k] != new_identity[k] for k in ("majorversion", "minorversion", "micro", "buildnumber")):
                    raise ValueError("original PAT and Mini PAT version differ")
                return build_mini(source, target, extracted / "hda1.tgz", provenance)
            hda = work / "hda1.tgz"
            with archive.extractfile(members["hda1.tgz"]) as stream, hda.open("xb") as out:
                shutil.copyfileobj(stream, out)
            base = work / "loader.tar"
            with tarfile.open(base, "w") as out:
                for name in ESSENTIAL + ((NET,) if NET in members else ()):
                    entry = members[name]
                    if not entry.isfile():
                        raise ValueError("invalid loader file")
                    out.addfile(entry, archive.extractfile(entry))
        if (not isinstance(receipt, dict) or receipt.get("filename") != target.name
                or receipt.get("hda_sha256") != file_hash(hda)):
            raise ValueError("verified extraction mismatch")
        build_mini(base, target, hda, receipt)


def prepare_cache_from_installed(cache_dir, installed_root, config_path, extractor):
    """Add the runtime to the existing loader-named mini PAT after validation."""
    installed = version(installed_root / "etc.defaults/VERSION")
    info = (installed_root / "etc.defaults/synoinfo.conf").read_text()
    fields = dict(re.findall(r'^([A-Za-z0-9_]+)="([^"\n]*)"\s*$', info, re.M))
    model = fields.get("upnpmodelname", "")
    unique = fields.get("unique", "")
    match = re.fullmatch(r"synology_([A-Za-z0-9]+)_[A-Za-z0-9+_-]+", unique)
    if not re.fullmatch(r"[A-Za-z0-9+_-]+", model) or not match:
        raise ValueError("installed DSM model or platform unavailable")
    platform = match.group(1)
    release = ".".join(installed[k] for k in ("majorversion", "minorversion", "micro"))
    release += "-" + installed["buildnumber"] + "-0"
    config = json.loads(config_path.read_text())
    url, md5 = pat_source_metadata(config, model, release)
    # Match getvarsmshell's TARGET_PLATFORM transformation exactly.
    loader_model = model.replace("DS", "ds", 1).replace("RS", "rs", 1).replace("+", "p", 1).replace("DVA", "dva", 1).replace("FS", "fs", 1).replace("SA", "sa", 1)
    filename = loader_model + "_" + installed["buildnumber"] + ".pat"
    target = cache_dir / filename
    if target.is_symlink() or (target.exists() and not target.is_file()):
        raise ValueError("unsafe mini PAT target: " + str(target))
    with tempfile.TemporaryDirectory(prefix="mshell-original-pat-") as tmp:
        work = Path(tmp)
        pat = work / "original.pat"
        print(os.environ.get("MSHELL_BTRFS_DOWNLOAD", "[1/4] Downloading and verifying the DSM PAT..."), flush=True)
        provenance = download_pat_from_config(config, model, release, pat)
        extracted = work / "extracted"
        extracted.mkdir()
        essentials = ("zImage", "rd.gz", "GRUB_VER", "grub_cksum.syno", "VERSION")
        print(os.environ.get("MSHELL_BTRFS_EXTRACT", "[2/4] Extracting DSM files and preparing Btrfs tools..."), flush=True)
        call(extractor, "-i", str(pat), "-d", str(extracted), "-f", "hda1.tgz", *essentials)
        pat_version = version(extracted / "VERSION")
        original = work / "loader.tar"
        with tarfile.open(original, "w") as archive:
            for name in essentials:
                path = extracted / name
                if path.is_symlink() or not path.is_file():
                    raise ValueError("original PAT loader entry missing: " + name)
                archive.add(path, arcname=name, recursive=False)
        # Preserve the exact existing mini PAT, including optional loader files.
        if target.exists():
            with tarfile.open(target, "r:*") as archive:
                cached_version_path = work / "cached-version"
                extract_regular(archive, "VERSION", cached_version_path)
                cached_version = version(cached_version_path)
            if any(cached_version[k] != pat_version[k] for k in ("majorversion", "minorversion", "micro", "buildnumber")):
                raise ValueError("existing mini PAT DSM version mismatch")
            original = target
        print(os.environ.get("MSHELL_BTRFS_SAVE", "[3/4] Validating and saving the Mini PAT cache..."), flush=True)
        build_mini(original, target, extracted / "hda1.tgz", provenance, installed_root)
    return target


def main():
    if sys.argv[1:2] == ["loader-cache"]:
        if len(sys.argv) not in (5, 9):
            raise ValueError("loader-cache requires source, target, receipt and optional config, model, release, extractor")
        loader_cache(Path(sys.argv[2]), Path(sys.argv[3]), json.loads(sys.argv[4]), *sys.argv[5:])
        return 0
    p = argparse.ArgumentParser()
    p.add_argument("--pat", type=Path)
    p.add_argument("--installed-version", type=Path,
                   help="VERSION read from the target DSM system partition")
    p.add_argument("--installed-root", type=Path)
    p.add_argument("--cache-dir", type=Path)
    p.add_argument("--device", required=True, help="already-read-only block device or loop view")
    p.add_argument("--extractor", default="/home/tc/synoxtract")
    p.add_argument("--pat-config", type=Path, default=CATALOG if CATALOG.is_file() else Path("/home/tc/pats.json"))
    a = p.parse_args()
    if os.geteuid() != 0 or not Path("/etc/alpine-release").is_file():
        raise ValueError("Alpine root required")
    if a.cache_dir:
        if not a.installed_root or a.pat or a.installed_version:
            raise ValueError("cache mode requires only installed root and cache directory")
        root = a.installed_root.resolve(strict=True)
        mounted = call("findmnt", "-n", "-o", "OPTIONS", "--mountpoint", str(root),
                       capture_output=True).stdout.strip().split(",")
        if "ro" not in mounted:
            raise ValueError("installed DSM filesystem must be mounted read-only")
    elif not a.pat or not a.installed_version or not a.pat.is_file() or not a.installed_version.is_file():
        raise ValueError("PAT or installed VERSION unavailable")
    if not re.fullmatch(r"/dev/[A-Za-z0-9._/-]+", a.device) or not Path(a.device).is_block_device():
        raise ValueError("target must be an existing block device")
    ro = call("blockdev", "--getro", a.device, capture_output=True).stdout.strip()
    if ro != "1":
        raise ValueError("target is not read-only; refusing to inspect")
    with tempfile.TemporaryDirectory(prefix="mshell-dsm-btrfs-") as tmp:
        root = Path(tmp)
        dest = root / "runtime"
        if a.cache_dir:
            print(os.environ.get("MSHELL_BTRFS_SEARCH", "Searching for a verified Mini PAT cache..."), flush=True)
            try:
                chosen, manifest = discover_installed_cache(a.cache_dir, a.installed_root, dest)
            except ValueError as exc:
                if str(exc) != "no verified cached Btrfs runtime matches installed DSM":
                    raise
                prepare_cache_from_installed(a.cache_dir, a.installed_root, a.pat_config, a.extractor)
                chosen, manifest = discover_installed_cache(a.cache_dir, a.installed_root, dest)
            print(os.environ.get("MSHELL_BTRFS_SELECTED", "Selected verified cache:"), chosen, flush=True)
        elif tarfile.is_tarfile(a.pat):
            manifest = extract_cached_runtime(a.pat, version(a.installed_version), dest)
        else:
            call(a.extractor, "-i", str(a.pat.resolve()), "-d", tmp, "-f", "VERSION", "hda1.tgz")
            if version(root / "VERSION") != version(a.installed_version):
                raise ValueError("PAT and installed DSM versions do not match")
            dest.mkdir(mode=0o700)
            with tarfile.open(root / "hda1.tgz", "r:*") as archive:
                for name in FILES:
                    extract_regular(archive, ("usr/sbin/" if name == "btrfs" else "usr/lib/") + name, dest / name)
            manifest = {"schema": 1, "version": version(root / "VERSION"),
                        "sha256": {n: file_hash(dest / n) for n in FILES}}
            validate_bundle(dest, manifest)
        print(json.dumps({"manifest": manifest, "device": a.device}), flush=True)
        print(os.environ.get("MSHELL_BTRFS_CHECK", "[4/4] Checking the Btrfs volume read-only..."), flush=True)
        cmd = [str(dest / FILES[1]), "--library-path", str(dest), str(dest / "btrfs"),
               "check", "--readonly", "--check-data-csum", a.device]
        return subprocess.run(cmd, check=False).returncode


if __name__ == "__main__":
    done = threading.Event()
    def report_elapsed():
        started = time.monotonic()
        while not done.wait(10):
            print(os.environ.get("MSHELL_BTRFS_ELAPSED", "Still working. Elapsed seconds:"),
                  int(time.monotonic() - started), flush=True)
    threading.Thread(target=report_elapsed, daemon=True).start()
    try:
        sys.exit(main())
    except (OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as exc:
        sys.exit("DSM Btrfs inspection failed: " + str(exc))
    finally:
        done.set()
