# Optional Wi-Fi module pack for all-modules PML

## Goal and scope

When a user has configured Wi-Fi in `user_config.json`, make the matching
platform/DSM/kernel Wi-Fi modules and their firmware available to the DSM
initrd. Reuse the established detour-pack staging pattern: stage the verified
archives and a small identity/hash marker under `/addons`, and make the
all-modules installer consume them in the `modules` event.

The first implementation is intentionally limited to **all-modules + PML**.
The available Wi-Fi driver archives are target-specific and intended to be
overlaid on the all-modules tree. IML and custom-modules have different
module-tree timing/ownership and are not enabled by this design. Do not change
their current behavior as a side effect. This is an explicit initial scope,
not a claim that Wi-Fi can never be supported in those modes.

The existing `wifi-tools` add-on remains responsible for userspace connection
(`wpa_supplicant`, `wpa_passphrase`, and the generated
`/addons/mshell-wifi.conf`). It is separate from kernel modules and firmware.
This design does not replace or alter those pieces.

## Current evidence

- `functions_t.sh` builds `/addons/mshell-wifi.conf` when `.wifi` is present
  and validates the SSID/password. It currently requires `wifi-tools`, but
  does not stage the new Wi-Fi kernel pack or `firmwarewifi.tgz`.
- In its all-modules PML path, `functions_t.sh` already expands the selected
  target's main pack into `rdtemp/usr/lib/modules`; it expands the common
  firmware pack into `rdtemp/usr/lib/firmware`. It then stages the optional
  detour archive in `rdtemp/addons`, writes a marker there, and overlays the
  archive into the initrd module tree.
- The detour marker/consumer pattern is implemented in
  `tcrp-modules/all-modules/src/install.sh`: the `modules` event recognizes
  PML, validates marker identity and SHA-256, extracts the optional module
  overlay, and refreshes dependency metadata. This is the lifecycle to follow,
  not a reason to load every driver in the pack.
- `tcrp-modules/wifi-modules/` contains target archives named
  `<platform>-<dsm-major.minor>-<kernel>-wifi.tgz` and the matching
  `wifi-sha256.txt`. The current manifest has 63 entries. Selection must be
  exact; wildcard fallback to another DSM/kernel/platform is not acceptable.
- `tcrp-modules/firmware/common/firmwarewifi.tgz` is a shared archive (about
  20 MiB in the inspected checkout). The archive contains Intel, Realtek,
  MediaTek and Broadcom firmware trees and licence files. Its provenance and
  integrity record must be tied to the firmware-pack build/release workflow;
  do not assume the Wi-Fi module manifest authenticates this separate file.
- Wi-Fi module archives contain multiple chipset families and shared providers
  (`cfg80211`, `mac80211`, `rfkill`, etc.). The pack must be treated as one
  exact target ABI overlay. Do not eagerly `modprobe` every `.ko` in it.
- In the inspected checkout, `firmwarewifi.tgz` is about 20 MiB compressed;
  sample target Wi-Fi module archives are about 1.6–2.7 MiB compressed.
  Because the detour-style design retains the archives under `/addons` and
  also expands them into the PML tree, the final `initrd-dsm` size increase
  must be measured after cpio/gzip, not estimated as just the archive sizes.

## Proposed build-time flow

1. Determine eligibility from the same values used by the existing Wi-Fi
   configuration path:
   - `.wifi` exists and passes its current schema validation;
   - selected module type is `all-modules`;
   - module-loading method is `PML`.
2. If eligible, derive the one exact archive name from
   `ORIGIN_PLATFORM`, normalized DSM major/minor (`DSMVER`), and `KVER`.
   Require exactly one matching line in `wifi-sha256.txt`; download or use the
   already-fetched local artifact, then verify SHA-256, gzip integrity, safe
   archive paths, unique members, and regular-file-only members before use.
3. Obtain `firmwarewifi.tgz` from the existing firmware staging/cache source.
   Verify it against a dedicated SHA-256 value/manifest entry associated with
   the published firmware artifact. Fail closed if the archive or its trusted
   hash is missing, malformed, or mismatched. Do not reuse the Wi-Fi module
   archive hash for this check. The currently inspected `firmware/common`
   directory does not contain a Wi-Fi firmware checksum manifest, so adding
   its integrity record to the firmware packaging/release workflow is a
   prerequisite, not an assumed existing feature.
4. Stage both verified inputs under `rdtemp/addons/` using fixed, documented
   names, for example:
   - `<platform>-<dsm>-<kernel>-wifi.tgz`
   - `firmwarewifi.tgz`
   - `wifi-modules.pack` (identity and both hashes; no credentials)
5. Overlay the module archive into `rdtemp/usr/lib/modules/` and firmware into
   `rdtemp/usr/lib/firmware/`, matching the existing PML layout. Log selected
   target, hashes (not secrets), and each successful stage. If any validation
   or copy fails, stop the loader build rather than silently producing a
   configured-but-nonfunctional Wi-Fi loader.
6. If `.wifi` is absent, do not stage the Wi-Fi pack or firmware. If `.wifi` is
   set in IML or custom-modules mode, preserve the existing build behavior and
   emit a clear message that this optional pack is currently supported only
   for all-modules PML; do not claim the optional drivers were installed.

Keep the marker and archives in the same `/addons` namespace as detour, but
use a distinct marker (`wifi-modules.pack`) and names so the two features can
be independently validated and diagnosed. Never include SSID or password in
the marker or build logs.

## Proposed all-modules consumer flow

In `all-modules/src/install.sh`'s `modules` event:

1. Consume the Wi-Fi marker only in PML. A marker in IML is an inconsistent
   image and should be reported explicitly; it must not mutate the rootfs.
2. Validate marker fields against the running platform, DSM major/minor and
   kernel; validate strict filename/hash formats; require both referenced
   archives under `/addons`; verify both hashes and archive integrity before
   extracting either one. Reject duplicate, absolute, parent-traversal,
   symlink and non-regular archive members.
3. Overlay Wi-Fi modules into `/lib/modules` and firmware into
   `/lib/firmware`, before `depmod`. Preserve existing all-modules, DRM,
   firmware and detour ordering; Wi-Fi must not overwrite the regular pack
   without an explicit audited conflict policy.
4. Run `depmod -a` after all overlays. If the expected compatible module files
   or dependency providers are absent, log a clear error and do not proceed as
   if Wi-Fi support were ready.
5. Load only drivers matching detected Wi-Fi hardware. Enumerate supported
   PCI/USB/SDIO device modaliases after the overlay, resolve each through the
   generated module aliases, and request the matching module via `modprobe`.
   Do not bulk-load every Wi-Fi driver. Record the detected bus/vendor/device,
   selected module and load result without exposing network credentials.
6. Let the existing `wifi-tools` add-on perform association using
   `/addons/mshell-wifi.conf`. Keep driver/firmware readiness diagnostics
   separate from AP authentication and DHCP outcome.

An important timing check is required during implementation: confirm that
the relevant device bus has been enumerated before the all-modules `modules`
event. If not, the consumer must perform a narrowly scoped rescan or defer
matching/loading to the earliest event after enumeration; it must not assume
that simply extracting modules causes already-enumerated devices to reprobe.

## Integrity, compatibility and safety requirements

- No cross-platform, cross-DSM, or cross-kernel fallback.
- Authenticate each module archive from `wifi-sha256.txt`; authenticate the
  common firmware archive independently using a hash delivered through the
  established firmware release/manifest path.
- Use temporary staging directories with restrictive permissions and clean
  them on all exits. Do not write to P3/P4 or alter source archives.
- Audit the pack against `blacklist.lst`, required shared providers, duplicate
  module names, vermagic and `modules.dep`/`modinfo` dependencies for every
  target. A manifest hash proves artifact identity, not ABI compatibility.
- Compare module filenames against the selected all-modules pack. Any
  collision must be enumerated and reviewed; only explicitly approved files
  may overlay the regular pack.
- Do not edit `functions.sh` without applying the same implementation to
  `functions_t.sh` in the same change. Keep production and test-track behavior
  aligned.
- Keep this feature isolated from `wifi-tools` and its credential handling.
  Do not put secrets in archive names, markers, hashes, or logs.

## Files and repositories expected to change at implementation time

| Repository | File / area | Responsibility |
|---|---|---|
| `tinycore-redpill` | `functions.sh`, `functions_t.sh` | Eligibility, exact fetch/cache selection, verification, `/addons` marker/archive staging, PML initrd overlay and build logging |
| `tcrp-modules` | `all-modules/src/install.sh` | PML marker validation, runtime overlay, depmod, hardware-matched module load and diagnostics |
| `tcrp-modules` | Wi-Fi pack build/manifest workflow | Keep target archives and `wifi-sha256.txt` exact and synchronized |
| `tcrp-modules` | firmware pack workflow / firmware integrity metadata | Publish `firmwarewifi.tgz` and its independent trusted hash |
| `tcrp-addons` | `wifi-tools` | No change planned; it remains the userspace association client |

These are separate repositories/worktrees. Implementation should be coordinated
as a compatible set, but must not merge their changes implicitly.

## Validation plan

### Static and artifact checks

- Parse both paired shell files and run ShellCheck/format checks where
  supported; verify their new logic remains equivalent.
- Validate JSON/config gating for absent, valid and malformed `.wifi` values,
  all-modules PML, all-modules IML, custom-modules PML and custom-modules IML.
- For every archive target, prove the exact expected filename has one manifest
  row and its bytes match the hash. Confirm all 63 current rows resolve to one
  archive; do not infer runtime support for all hardware from pack presence.
- Verify `firmwarewifi.tgz` hash, gzip integrity, licence-file presence, and
  firmware paths. Check the expanded data lands under the expected firmware
  root without flattening vendor subdirectories.
- Compare all module names/dependencies with the corresponding regular pack,
  blacklist policy, and exact kernel ABI metadata. Report all collisions.
- Test malicious archive entries (absolute path, `..`, symlink, duplicate,
  device node) and ensure rejection occurs before extraction.

### Build and isolated integration

- Build a loader with Wi-Fi unset: no Wi-Fi marker, module archive or
  `firmwarewifi.tgz` should enter `initrd-dsm`.
- Build an eligible all-modules PML image: confirm both verified archives and
  marker are in `/addons`, and expanded modules/firmware are in the PML initrd
  trees exactly once.
- Exercise missing archive, duplicate manifest row, bad hash, truncated gzip,
  wrong target marker, unsupported mode and extraction failure. Expected
  result: explicit diagnostic and no partial success.
- Run `install.sh modules` in a disposable root with mocked sysfs, `modprobe`
  and `depmod`; test a matching and non-matching PCI, USB and SDIO modalias,
  absent hardware, missing firmware, and a missing provider. No real DSM root
  or disk should be modified by these tests.

### Hardware pilot

- Start with one exact known target, preferably `epyc7002 / DSM 7.4 / 5.10.55`,
  and a Wi-Fi adapter whose PCI/USB ID and required firmware are known.
- Record archive and firmware hashes, modalias, loaded driver, firmware request
  results, `dmesg`, created wireless interface, scan, association and DHCP as
  separate checkpoints. A successful association does not establish support
  for every chipset in the pack or for every platform.
- Only after the pilot passes should the supported target matrix be widened.

## Acceptance criteria

1. Wi-Fi off means no additional Wi-Fi module or firmware bytes are staged.
2. Wi-Fi configured + all-modules PML stages only the exact target archive and
   the independently verified common firmware archive.
3. Unsupported loading modes are clearly reported and do not silently stage
   these PML-only artifacts.
4. The consumer verifies both artifacts before extraction, refreshes module
   dependencies, and attempts only hardware-matched drivers.
5. Driver/firmware failures are distinguishable from Wi-Fi credentials,
   access-point availability and DHCP failures.
