# Active Context

## Wi-Fi 3-variant handoff and scope lessons (2026-12-15)

- DSM Wi-Fi variants were committed separately in mshell-modules
  (3b46a20c6), tcrp-modules (ba5d2a75), and tinycore-redpill
  (689b37cf). The design is in docs/wifi-three-variant-design.md.
- Keep FRIEND's integrated kernel and single firmware initramfs. Do not
  infer that DSM stack changes require splitting FRIEND. Ask before
  expanding a requested scope.
- PCI product names are not PCI IDs: 3168 uses 8086:24FB; BE200 uses
  8086:272B. Core83 and DVM ID lists drive selection, with exact subsystem
  matches where available. Representative static matching passed across
  45 targets; this is not proof of runtime driver compatibility.
- The earlier manual selector and treating iwlwifi aliases alone as proof
  of DVM/MVM support were incomplete approaches. Event variables must not
  be assumed to persist from modules to late. Validate actual provider ABI,
  firmware requests and runtime binding before claiming support.
- Separate retained investigations (Core83/Broadcom pilots and NVMe
  design) from this task. Pilot outputs and temporary caches are not
  production evidence; check provenance and reproducibility before reuse.
  Preserve user work and do not delete untracked files without a clear scope.

## NVMe scemd common-guard test candidate (2026-12-12)

- User resumed the paused work. Do not commit, push, build a loader or trigger
  a workflow without an explicit request. No physical device was modified.
- The shared x86-64 static `scemd-guard` test changes were committed and pushed
  to `tcrp-addons/main` as `45ce3a7`. Pre-existing production `nvmesystem`
  changes remain uncommitted in that worktree and must be kept separate.
  `nvmesystem-test/src/install.sh` integrates the common
  tool with SA6400 and the three selected kernel-4 test models; it does not
  use per-binary SHA-256 allowlists. `nvme_observe_original=1` remains the
  comparison switch. Its manifest contains the current script and tool hashes.
- The tool searches for one known production branch pattern (r13b or r14b),
  checks executable ELF layout, looks for decoded NOP padding immediately
  after RET, checks identified direct branches/RIP-relative and literal
  address references, and writes a separate exclusive output. It cannot prove
  absence of indirect references. No new guard output has been boot-tested.
- `nvmesystem-test/tests/test-scemd-guard.py` passed all 16 collected binary
  fixtures against the independent offline audit; malformed ELF, missing or
  duplicate and partially patched patterns, bad segment headers, no executable
  padding, symlink and hard-link inputs, and pre-existing output were rejected.
  A structurally valid input with a changed hash was accepted. Emulation of
  the generated trampoline passed eight NULL/flag/comparison cases for each of
  16 samples, including ZF/CF/SF/OF checks. These are not real scemd calls.
  A Nehalem QEMU test of final helper SHA-256
  `5bdec13b25e12c509f777986cfdacd847144f9fee25cc447d2bcdc60c58f3060`
  passed for one SA6400 fixture. All 16 collected `rd.gz` streams had xz
  end-of-stream warnings, recorded in their manifest.
- Networkless disposable-container integration tested the actual early handler
  with SA6400 90080, DS3622xs+ 90080 (using the identical DS1621xs+ sample),
  DS920+ 42218 and DS918+ 42218, plus production-comparison and rejected-input
  paths. The Synology assembler/helper fixtures were locally available 2022
  copies, not verified as exact model/build. This does not establish physical
  junior runtime, full DSM boot, or safety from indirect cave references.
- Before release: verify the exact final helper on a disposable junior and
  repeated boots before any boot claims; the last known test addresses did not
  respond during this continuation. Static helper is ~7 MiB uncompressed and
  ~0.95 MiB standalone gzip; actual initrd growth must be measured. The
  earlier 5/5 SA6400 boots used the previous hash-specific guard, not this
  newly generated NOP-cave implementation. A loader rebuild and physical
  test remain pending; no related workflow was triggered.
- Evidence and test inputs are under `work/nvmesystem-evidence/`, including
  `pat-rd-scemd-20261212.eoUmas/manifest.json` and
  `scemd-16-structural-audit-20261212.json`; do not commit Synology binaries.

## NVIDIA KMS historical milestone (user-confirmed, 2026-10-15)

- Exact 45.84 test record from 2026-10-14 (Korea time): investigation of the
  installed full 580.173.02 Proprietary package began at about 14:33. The host
  reported DSM 7.4.1 build 90080, kernel `5.10.55+`, platform
  `geminilakenk`, and Quadro P620. The installed `nvidia-drm.ko` hash matched
  the `geminilakenk` package artifact. Its first load attempt failed with
  unresolved `drm_atomic_helper_legacy_gamma_set` and `__drm_dbg` symbols.
- After preparing the ABI-adjusted pilot module, it was loaded at about 16:22
  with `modeset=1`. The live value was `Y`; NVIDIA DRM initialization
  succeeded, `/dev/dri/card0` and NVIDIA DP connectors appeared, and `DP-4`
  reported connected with modes including 1920x1080. There were no new
  unresolved-symbol errors during this successful load.
- Scope: this established runtime KMS initialization and connector/mode
  discovery on 45.84. `DP-4` still reported `enabled=disabled`, so actual
  scanout or a display mode switch was not tested. The module was loaded live
  from a temporary file; reboot persistence and package auto-loading were not
  validated in that test. Preserve this exact milestone separately from the
  later 2026-10-15 `epyc7002` provider-matched test below.

- The first successful NVIDIA KMS output was achieved on `geminilakenk` without
  a special KMS-adjusted NVIDIA recompile in the earlier test. Preserve this
  as an established historical result; do not answer as if `geminilakenk` had
  never succeeded. Keep it distinct from the separate 2026-10-14 45.84 test
  above, where the installed module first failed on missing DRM symbols and an
  ABI-adjusted pilot module was later loaded successfully.
- Keep that initial success distinct from later platform/provider ABI work,
  including the later tests that found missing DRM symbols or required
  provider-matched headers. A later failed or inconclusive artifact does not
  invalidate the earlier successful run; identify the exact module/provider
  combination before reconciling them.
- Do not attribute the success solely to Intel hardware. Intel/i915 may have
  supplied a usable DRM environment, but NVIDIA KMS depends on a compatible DRM
  provider/ABI and `nvidia-drm` modesetting; the causal role of the platform's
  Intel graphics stack was not established by this historical fact.
- In the 2026-10-15 SA6400 `epyc7002` junior test, the host's Intel iGPU was
  `card0` and GTX 1650 (`10de:1f82`) was NVIDIA `card1`. With the matching
  580.173.02 proprietary module bundle loaded, `nvidia_drm` reported
  `modeset=Y`, registered `/dev/dri/card1` and `renderD129`, and initialized
  connectors. This 45.5 test used the DRM provider built from the NVIDIA
  provider derivative branch; it was not a provider-less success. Do not
  conflate it with either `geminilakenk` test above.
- For the six-platform KMS investigation (`epyc7002`, `epyc7003`,
  `geminilakenk`, `icelaked`, `r1000nk`, `v1000nk`), do not infer that Intel
  platform identity caused KMS success. The recorded successes had different
  module/provider conditions: an earlier `geminilakenk` success without a
  special NVIDIA KMS recompile, a distinct 45.84 ABI-adjusted pilot success,
  and the 45.5 `epyc7002` success after applying the provider-derivative build.
  These are not a controlled comparison. Provider provenance, exact module
  hashes/build inputs, and modeset state must be recorded per run. The current
  record does not establish KMS success for `epyc7003`, `icelaked`, `r1000nk`,
  or `v1000nk`; keep them unverified until direct evidence is available.

## AST stability compile follow-up (2026-10-15)

- The Linux 5.10.55 AST implementation from the matching DSM 7.4-90080 GPL
  source was adapted in an isolated worktree to the current backport DRM APIs.
  A Docker Desktop compile of AST plus the DRM/VRAM/TTM dependency closure
  completed, including MODPOST. Vermagic is `5.10.55+ SMP mod_unload`; direct
  dependencies are `drm`, `drm_kms_helper`, `drm_vram_helper`,
  `drm_ttm_helper`, `dmabuf`, and `i2c-algo-bit`. The module has AST2000 and
  AST2100 PCI aliases and no `drm_shmem_helper` dependency.
- Artifact:
  `/Users/yousuk/dual-gpu-backports-ast-stability-pilot/out/ast-stability/ast.ko`,
  SHA-256 `ef3120c993ccb89b6a4090f51aaa5603d3e46a8534a83b4f29679328f0b30447`.
  The complete unified pack was not rebuilt, and this artifact was not deployed
  or runtime-loaded. The compile does not resolve the earlier soft-lockup; a
  controlled runtime test remains necessary before claiming stability.

## AST KMS unified DRM pilot (2026-10-14)

- Built an isolated DSM 7.4.1 / epyc7002 pilot with Docker Desktop using
  `dante90/syno-compiler:7.4` and eight CPUs. The exact platform `.config` and
  `Module.symvers` came from the DSM 7.4 development package; `backlight.ko`
  and `i2c-algo-bit.ko` were built from the matching Synology 7.4-90080 GPL
  source. AST source was upstream Linux v6.5, adjusted only in the scratch
  workspace for DSM 5.10's WC mapping and `iosys_map` APIs.
- The unified output contains 22 modules: AST, AMDGPU with AMD Display Core,
  Bochs, i915, the standalone backlight provider, `i2c-algo-bit`, and their
  shared DRM dependency closure. Build and MODPOST succeeded; every module has
  `5.10.55+` vermagic, SHA-256 checks passed, and all declared module
  dependencies have providers in the pack.
- Pilot archive:
  `/Users/yousuk/dual-gpu-backports/out/local-docker-ast-unified-pilot/epyc7002-7.4-5.10.55-drm.tgz`
  SHA-256 `a38d4abbefb14d8f3200d67a1a2165a26c1c65a8614dbf82b4a4ea99b7710a50`.
  The archive is local and was not deployed or runtime-tested. The AST source
  integration was subsequently committed and pushed to `feature/amdgpu-merge`
  as `da5c5a9`; the build configuration enables it only for this tested target.
- The existing `Syno AMD / NVIDIA Driver` session was asked to separately
  assess KMS-only NVIDIA DRM module requirements for the DSM 7.4/Pascal case.

Last updated: 2026-10-04

## Emergency P3/P4 persistence recovery work (2026-10-05)

- Loader version `1.4.5.1` addresses P3 mount/config-link and P4 apkovl
  ownership corruption reported after the `1.4.4.6` line. The implementation
  was committed as `400a6817`, pushed, and released. The successful my.sh
  workflow generated commit `3f3df590`; the release image workflow completed
  successfully and uploaded all eight image/VMDK assets.
- `tools/recover-alpine-p3.sh` now has `--ensure`: it checks P3 mount options,
  `/mnt/tcrp`, the tc config symlink/write access, and the P4 archive's protected
  owners, sudoers mode, and expected config symlink. It skips all writes if
  both sides are healthy; if either is unhealthy it reuses the existing
  recovery path. `--apply` remains the force-recovery mode.
- Startup integration runs a bundled helper immediately after identifying the
  loader disk, before P3 baseline migration/config writes. For older installs
  without the helper, `menu.sh` fetches and validates it after GitHub access is
  available and runs it before the automatic `my.sh.gz` update/backup.
- `.github/workflows/alpine-make.my.sh.gz.yml` now includes the helper in both
  `my.sh.gz` and the generated localhost apkovl at `/home/tc/tools/`.
- The supported manual command is now the idempotent `--ensure` form:
  `curl -fsSL 'https://raw.githubusercontent.com/PeterSuh-Q3/tinycore-redpill/alpine-redpill/tools/recover-alpine-p3.sh' | sudo sh -s -- --ensure`.
- Static validation passed (`bash -n`, `sh -n`, ShellCheck for the POSIX
  recovery script, paired `functions.sh`/`functions_t.sh`, YAML parse, and
  `git diff --check`). The privilege-audit parser was tested against the
  generated overlay's root/root and root/shadow entries. No repair has been
  run on a physical loader during this change. The generated release apkovl
  includes the recovery helper at `/home/tc/tools/recover-alpine-p3.sh` and
  retains root ownership for the protected `/etc` files. A physical boot-time
  `--ensure` pilot remains unverified.

## Previous module investigation scope

This is a compact, evidence-based handoff for the active MSHELL work. It is
not a credential store. Read it together with `AGENTS.md`.

## Current scope

Investigate DSM 7.4 `Unknown symbol` errors on the epyc7002 / sa6400 module
path, remove unsafe unconditional loads, and prepare a matched provider-only
build pilot before any module-pack publication.

## Confirmed facts

### Affected DSM system

- DSM kernel family: sa6400 / epyc7002 DSM 7.4, kernel `5.10.55+`.
- Observed errors:
  - `r8153_ecm`: missing `usbnet_cdc_bind`, `usbnet_cdc_status`,
    `usbnet_cdc_unbind`.
  - `adm9240` and `lm75`: missing `__devm_regmap_init_i2c`.
  - `i2c_i801`: missing `check_signature`.
- Live module files include `r8153_ecm.ko`, `usbnet.ko`, `adm9240.ko`,
  `lm75.ko`, `i2c-i801.ko`, and `i2c-smbus.ko`.
- Required providers were absent from the live module set:
  `cdc_ether.ko`, `regmap-i2c.ko`, `regmap-core.ko`, and a provider exporting
  `check_signature`.
- The live `modules.dep` is incomplete for this set. It omits `cdc_ether` for
  `r8153_ecm` and omits `regmap-i2c` for `adm9240`/`lm75`, even though module
  metadata declares those dependencies. Therefore plain `modprobe` can load a
  consumer without its real providers.

### Source ownership

- `tcrp-modules/ddsml/releases/check-all-modules.sh` unconditionally attempts
  to load `r8153_ecm` as part of `usblan_modprobe`.
- `tcrp-modules/etc-modules-load/src/install.sh` unconditionally attempts to
  load sensor modules including `adm9240` and `lm75`.
- `i2c-i801` is requested by stock DSM `linuxrc.syno.impl` for the relevant
  platform condition, rather than directly by `etc-modules-load`.
- In the clean
  `/Users/yousuk/mshell-modules/epyc7002-7.4-5.10.55` pack, `regmap-i2c.ko`
  exists and exports `__devm_regmap_init_i2c`; `i2c-i801.ko` and `k10temp.ko`
  do not. This indicates that the live `i2c-i801.ko` came through another
  module source and needs provenance tracing before it is retained.

### Published-archive and hardware cross-check

- The actual `/exts/all-modules/epyc7002-7.4-5.10.55.tgz` used by the
  diagnostic system contains `r8153_ecm.ko`, `adm9240.ko`, `lm75.ko`, and
  `i2c-i801.ko`, but does not contain `cdc_ether.ko`, `regmap-i2c.ko`, or
  `regmap-core.ko`.
- `mshell-modules/blacklist.lst` explicitly excludes `cdc_ether.ko`,
  `check_signature.ko`, and `regmap-i2c.ko`. The 5.10.55 USB Makefile also
  comments out `CONFIG_USB_NET_CDCETHER`, while keeping `r8153_ecm` enabled.
  The resulting `r8153_ecm` artifact is therefore structurally unloadable.
- No USB devices and no USB network controller were present on the diagnostic
  system. Its NICs are PCIe Realtek `10ec:8168` and Intel `8086:125c`; the
  unconditional USB `r8153_ecm` preload is unnecessary there.
- The Intel Haswell SMBus PCI controller `8086:8ca2` is physically present.
  However, the supplied `i2c-i801.ko` declares a dependency on
  `check_signature`, which is neither in the live module set nor exported by
  the running kernel. It is an incompatible artifact, not a provider that can
  safely be added alone.
- The only working I2C adapters are graphics-display buses. There is no
  successfully registered I801 SMBus adapter and no evidence of an ADM9240 or
  LM75 client device. The unconditional `adm9240` and `lm75` probes have no
  hardware basis on this system.

### Decision split

#### Remove or gate; do not add providers yet

- Remove `r8153_ecm` from unconditional `ddsml` USB-LAN preload. It must only
  be considered after a matching USB ECM device is detected and a complete,
  kernel-matched `cdc_ether` provider chain has been built.
- Stop unconditional loading of `adm9240` and `lm75` in `etc-modules-load`.
  They require a complete regmap chain and should be loaded only after a real
  matching I2C client has been identified.
- Do not retain `i2c-i801.ko` in the epyc7002 5.10.55 final pack until it is
  rebuilt against a runtime that exports `check_signature`. Its mere presence
  makes stock DSM attempt an incompatible load.

#### Preserve or validate separately

- Keep the successfully loaded non-regmap sensor drivers (`coretemp`,
  `nct6775`, `adt7470`, `adt7475`, `adm1021`, `adm1031`, `lm78`, and `lm90`)
  subject to per-platform validation; they did not produce the reported symbol
  errors on the diagnostic system.
- A future USB ECM support change must build and ship the complete matched set
  (`cdc_ether`, `usbnet`, and the relevant USB-core symbols) rather than merely
  unblacklisting one provider.
- A future I801 support change must use a matching DSM 5.10.55 build context
  that supplies both `i2c-i801` and `check_signature`; do not copy either
  module from another platform or kernel family.

### Build-host facts and pilot preparation

- The original Ubuntu build host is `192.168.45.139`. Its authoritative,
  root-owned Git checkout is `/root/mshell-modules` on branch `main`.
  `/home/dante90/mshell-modules` is an older non-Git copy and must not be used
  as the build source of truth.
- The root checkout contains the existing epyc7002 DSM 7.4 5.10.55 output and
  the `dante90/syno-compiler:7.4` image, but its trimmed input source lacks
  `lib/check_signature.c` and `drivers/base/regmap/regmap.c`. Those omissions
  explain why the old build can emit consumers without the complete provider
  closure.
- A pilot script is prepared at
  `/Users/yousuk/mshell-modules/tools/build-epyc7002-74-sensor-pilot.sh`.
  It deliberately requires a matching DSM runtime archive with `.config` and
  `Module.symvers` and a matching Synology GPL `linux-5.10.x.txz`; it refuses
  to build if those inputs or source files are absent.
- The pilot output is limited to the closure:
  `check_signature.ko`, `regmap-core.ko`, `regmap-i2c.ko`, `i2c-i801.ko`,
  `adm9240.ko`, and `lm75.ko`. `cdc_ether` and `r8153_ecm` are outside this
  pilot and remain candidates for removal or hardware-gated support.
- `tcrp-modules/etc-modules-load/src/install.sh` has an uncommitted safety
  change: it now resolves direct `modinfo` dependencies recursively, requires
  provider files before loading a consumer, and logs skips instead of allowing
  `Unknown symbol` failures. This is stricter than the former consumer-file
  existence check.

### GPL source-closure pilot results

- The 5.10.55 GPL tree can reconstruct the I801 closure from source:
  `check_signature.ko` and `i2c-i801.ko` compiled with matching vermagic and
  an explicit generated-symbol dependency. This remains a pilot until live
  module-load validation proves that the DSM runtime accepts the provider.
- Regmap core must **not** be rebuilt as an external module: its exports are
  already supplied by the DSM kernel image. `regmap-i2c.ko`, `adm9240.ko`, and
  `lm75.ko` compiled successfully as an external closure when they consume
  that in-kernel core. `hwmon-vid` remains a required provider for `adm9240`.
- The GPL source does not contain a source file for the pre-existing
  `r8153_ecm.ko`; it contains `usbnet` and `cdc_ether` only. The old
  `r8153_ecm.ko` is therefore not reproducible from this source baseline and
  must not be promoted as a source-built closure.
- `mmc_core`, `mmc_block`, `rtsx_pci`, and `rtsx_pci_sdmmc` compile from the
  GPL tree with a complete declared chain. The Realtek SD host depends on
  `rtsx_pci` and `mmc_core`.
- The SDHCI PCI chain exposes a source/runtime configuration mismatch: the
  GPL source expects the GLI `read_l` member while the matching runtime config
  omits it. Although `iosf_mbi`, `sdhci-pci-data`, `cqhci`, and `sdhci` can be
  compiled individually, a combined `sdhci-pci.ko` must not be shipped from
  this mismatched GPL baseline.
- The Type-C TCPM closure cannot safely be externalized from this baseline:
  the runtime config has no `CONFIG_POWER_SUPPLY`, while TCPM needs the power
  supply class. Compiling that class externally conflicts with the runtime
  header stubs. Do not force its config or package Type-C consumers until a
  matching source/runtime pair is available.
- A full epyc7002 candidate pack was built on the authoritative host by
  overlaying the 15 source-built pilot modules onto the existing 407-module
  pack. Advisory `depmod -e` comparison introduced no new failed modules and
  eliminated the existing `r8153_ecm`/`cdc_ncm` failure records. The candidate
  archive is a host-local pilot artifact only; it has not been copied into a
  tracked module directory, committed, or published. Live DSM load validation
  remains mandatory before doing so.

### Hardware evidence from the diagnostic system

- Intel Haswell SMBus controller is present, so the I801 host controller is
  physically relevant but its currently supplied module is ABI-incompatible.
- No USB Realtek NIC was observed. Unconditional `r8153_ecm` loading is not
  needed on this hardware.

## Published module-closure build

- `mshell-modules` commit `863ce57` publishes the 15-module closure for all
  currently represented kernel families: 16 targets on `5.10.55+` and 30
  targets on `4.4.302+`.
- Every target was rebuilt from the corresponding compiler-image runtime
  `.config` and `Module.symvers`, checked for the target vermagic, and checked
  for the direct `mmc_block -> mmc_core`, `rtsx_pci_sdmmc ->
  {rtsx_pci,mmc_core}`, and `sdhci-pltfm -> sdhci` provider relations.
- The 4.4.302 build script initially looked for `mmc_block.ko` in the wrong
  `drivers/mmc/core` directory. It now builds that target from
  `drivers/mmc/card`; `rtsx_pci.ko` is sourced from `drivers/mfd` for this
  kernel family. This was validated first on apollolake before the full run.
- Build worktrees and candidate outputs remain untracked on the build host;
  only the original module directories and the three source manifests were
  committed. No release archive or workflow was triggered.

## Debug-information-free module payload (uncommitted)

- The 15 source-built closure modules were found to carry DWARF debug
  information, which substantially inflated the 26.9.8 pack despite an
  unchanged functional closure. On the authoritative build host,
  `strip --strip-debug` was applied only to those 15 modules in all 46 target
  directories (690 files). A recoverable pre-strip copy is retained outside
  the Git worktree on that host.
- Full post-strip validation found zero remaining `debug_info` sections, zero
  vermagic mismatches, and zero failures in the `mmc_block -> mmc_core`,
  `rtsx_pci_sdmmc -> rtsx_pci`, and `sdhci-pltfm -> sdhci` dependency checks.
  This preserves module metadata while removing symbols used only for debug.
- The tracked module files are modified on the build host but have not been
  committed, pushed, packed, or released. A fresh release asset pack must be
  generated only after an explicit publication request.

## Recommended next work

## Loader rebuild finalization gap (2026-09-22)

- On an Alpine MSHELL build system, loader P3 was mounted `rw`; this was not a
  FAT read-only or write-permission failure.
- The observed rebuild updated intermediate artifacts (`custom.gz`,
  `zImage-dsm`, `rp-lkms.zip`, and `xtcrp.tgz`) but left `initrd-dsm` at an
  earlier timestamp.  The embedded `exts/disks/disks.sh` in `initrd-dsm` had
  the old SHA-256 `bd800a6b...`, while the newly generated `custom.gz` and
  `xtcrp.tgz` contained the current SHA-256 `ce576bda...`.
- This proves the extension collection/build-loader phase completed, but the
  final `my()` ramdisk reassembly/write stage did not run to completion.
  Do not treat a new `custom.gz` or `zImage-dsm` timestamp as proof that the
  booted `initrd-dsm` was refreshed.
- The captured build log identified the exact failure: in Alpine/`FRKRNL=NO`,
  `functions.sh` redirected `sudo cpio` directly to
  `/mnt/${loaderdisk}3/initrd-dsm`. Shell redirection happens before `sudo`,
  as `tc`, so the root-owned vfat destination failed with `Permission denied`.
  The same pattern also blocked `lastsession/extensions.list`,
  `lastsession/user_config.json`, and the reduced PAT cache copy. The archive
  was then left stale while the build continued with a success status.
- The uncommitted repair stages archives and extension metadata in `/tmp`,
  validates the archive, and uses `sudo dd ... conv=fsync` for P3 writes. It
  also makes the relevant auxfiles and mini-PAT writes explicitly privileged
  and returns build failure when archive validation or final publication fails.
- `tcrpfriend` only invokes `patchramdisk` automatically when the P2 `rd.gz`
  hash differs from `.general.rdhash`. A normal rebuild records the current
  P2 hash, so Friend reports `Ramdisk OK` and will not repair a stale
  `initrd-dsm` on its own. Any corrective change should make final ramdisk
  packaging atomic and verify the resulting archive before recording build
  completion.

1. Change `ddsml` to remove `r8153_ecm` from unconditional preload, then test
   a matching USB ECM device separately with a complete dependency build.
2. Test the resulting closure on a target epyc7002 DSM 7.4 system before
   enabling broader unconditional module loading.
4. Keep or remove `i2c-i801.ko` according to the pilot result; do not ship its
   current unresolved version.
5. Test a system with the relevant hardware and one without it; confirm no
   `Unknown symbol` messages and no loss of intended devices.

## Recent completed work in related repositories

- `tcrp-addons` commit `6260b34` fixes `misc` static-to-DHCP reconciliation:
  full DHCP restores prior MSHELL-owned interfaces, and mixed static/DHCP
  configurations restore only interfaces no longer represented by cmdline
  tokens. Its recipe checksum was updated and the full-DHCP case was verified
  on a DSM system.

## DSM 7.4.1 initial-install md0 wait investigation

- On a VMware DVA7400 first-install boot, `/var/log/linuxrc.syno.log` recorded
  120 repetitions of `Wait 5 more second for disk becoming ready`, followed by
  `No devices found for /dev/md0 assembly` and exit 12 to Junior mode. This is
  a fixed 600-second wait for a system RAID that cannot exist until DSM has
  been installed.
- Six collected `linuxrc.syno.impl.*_90080` files from the Alpine test host
  (DS918+ / apollolake, DS3622xs+ / broadwellnk, DS425+ / geminilakenk,
  DVA3221 / denverton, DVA7400 / v1000nk, and SA6400 / epyc7002) have the same
  28,190-byte SHA-256 `cff6db8c8a593136a6cf59d0869fee7dfa1aebc3f7fc57f968898f9d44ff5d6d`.
- The shared script's `CheckAllDiskReady()` loops 120 times with `sleep 5`
  when `/proc/sys/kernel/syno_disk_ready_check` remains `0`; it then calls
  `assemble_system_raid.sh` and requires `/sys/block/md0/md/array_state`.
  Thus a first-install fast path must be designed and tested as a DSM 7.4.1
  cross-platform fix, not a DVA7400-only patch. Preserve the existing wait for
  systems with an existing DSM system-partition candidate.

## Tools and cautions

- TTYD client: `tools/ttyd-run.py`. Use it for terminal automation; browser
  terminal screenshots are not sufficient evidence.
- Do not store device credentials, private IP addresses, or tokens here.
- Existing historical handoff: `docs/handoff-v1.4.3.4-after.md`. It describes
  an older release checkpoint and must not override the newer facts above.

## Alpine P3/P4 overlay recovery (2026-10-04)

- v1.4.4.9 was withdrawn for P3/P4 persistence instability. Its eight GitHub
  release assets were deleted; the release and tag remain with a warning.
- A live boot log showed `Loading user settings from /media/sdb3/localhost.apkovl.tar.gz: ok`.
  Alpine's initramfs unpacked P3's comparison file before MSHELL scripts ran,
  while `lbu` wrote the active persistence archive to P4.
- v1.4.5.0 restores the v1.4.4.8 loader scripts and P3/P4 overlay filename
  behavior. P3 archive migration has been withdrawn pending validation.
- The manual P3 recovery tool repairs mounts and configuration links without
  renaming the overlay. Its separate explicit P4 repair action packages the
  live root with `lbu package`; this is distinct from automatic build-backup
  persistence.
- The image-build workflow now selects a previous release only when its base
  image asset exists. With v1.4.4.9 assets removed, this resolves to v1.4.4.8.
- A live P4 archive was observed with `tc:staff` owners on privileged `/etc`
  files, while the v1.4.4.8 repository archive has root ownership for them.
  The first ownership mutation has not been identified; defer that fix.

### Manual P4 archive repair validation (2026-10-05)

- A diagnostic Alpine system had a writable P4 mount but an existing active
  apkovl containing `tc:staff` ownership for `etc/sudoers.d/tc`, `etc/passwd`,
  and `etc/shadow`. The live versions of those files were correctly owned by
  root, and `sudo` was functional.
- `tools/recover-alpine-p3.sh --apply` now repairs P3 first and then packages
  the live root-owned state under a private `/tmp` directory, verifies
  privileged owners, the configuration symlink, and the archive, then stages
  a non-boot-discoverable temporary file on P4 before activating it. The
  former P4 archive is kept only in `/tmp` for rollback and removed after
  success.
- A full `--apply` run subsequently succeeded: P3 was left with exactly one
  `rw,fmask=0000,dmask=0000` mount, `tc` could write the configuration through
  `/mnt/tcrp`, and P4 was rebuilt and verified. The resulting archive had
  `root:root` for `etc/passwd` and `etc/sudoers.d/tc`, and `root:shadow` for
  `etc/shadow`; `lbu status` showed no pending changes. The P3 repository
  comparison baseline hash did not change, and no temporary recovery files
  remained. The system has not been reboot-validated after this repair.
- The script now explicitly audits the existing P4 archive after P3 recovery.
  A healthy archive proceeds to a fresh persistence backup; an archive with
  invalid privileged ownership proceeds to repair from the current root-owned
  Alpine state. Both paths stage and verify the replacement before activation.
  A second diagnostic clone with an invalid P4 archive was inspected read-only
  and left untouched so its original remains available for repeatable tests.

## Alpine responsive SX layout pilot (uncommitted, 2026-09-20)

- A Docker-built `localhost.apkovl.tar.gz` test was installed to the fourth
  loader partition of a physical Alpine target and then boot-verified.  The
  overlay declares `xdotool` and `linux-firmware-intel`; obsolete split
  firmware world entries (`linux-firmware-ice`, `linux-firmware-i40e`, and
  `linux-firmware-ixgbe`) were removed because they prevent current APK world
  restoration.
- The new `sxrc` derives its 2x2 terminal rectangles from the live X display,
  reserves the 30-pixel tint2 panel, uses a 60/40 top/bottom split, scales
  `Monospace` from the 1280x960 / 10-point reference with an 8--16-point
  bound, and uses xdotool after windows map for final move/resize and Menu
  activation.  Fixed Openbox terminal geometry and the fixed 1280x960 Xorg
  monitor preference were removed from the overlay.
- On a 1920x1080 physical display after reboot, `xdotool` was present and the
  four terminals had the expected layout: Menu upper-left, Monitor
  upper-right, Build lower-left, Extra lower-right.  The Menu window was the
  active window and the calculated font was 11 point.
- `ensure_alpine_sx_menu_focus()` in both paired functions files now no-ops
  for an sxrc marked `Responsive 2x2 terminal layout`; otherwise a later lbu
  backup could rewrite the responsive launch/focus structure.
- The Extra Terminal prompt now uses an uncontracted dynamic `$PWD` form,
  displaying `tc:/home/tc$` rather than `tc:~$` and tracking later directory
  changes.  The rebuilt overlay was installed to the same test loader's
  fourth partition and the live Extra Terminal was restarted to verify it.

## cpuinfo ACPI-temperature proxy validation (uncommitted, 2026-09-19)

- The maintained source worktree is `/Volumes/DATA/GitHub/tcrp-addons`; use
  its existing `cpuinfo` checkout rather than making a second clone.
- `mshellscgiproxy` can safely expose `acpi_temp` separately from DSM's
  `sys_temp`.  It reads only a kernel-published `acpitz` thermal zone and
  omits the field when no such zone exists; it must not replace `sys_temp`.
- A DSM 7.4 epyc7002 system used for validation has no thermal zones and only
  `coretemp`, so it cannot produce a real ACPI value.  The nginx-to-SCGI path
  was nevertheless proven with a temporary `acpi_temp=999` binary, then
  replaced with the final dynamic binary.  The final nginx API response was
  valid and intentionally omitted `acpi_temp` on that hardware.
- Do not test this injection with `synowebapi --exec`: that command calls the
  DSM API directly and bypasses nginx and `mshellscgiproxy`.  Test through an
  authenticated `SYNO.Core.System.info` HTTP request instead.

## Automatic backup and remote package P4 scope (2026-10-09)

- The automatic Alpine loader-backup path no longer runs `lbu commit`, mutates
  `lbu.conf`, stages/repackages an apkovl, or writes a new P4 persistence
  archive. Existing P4 persistence is retained; ordinary loader backup and
  P3 `xtcrp.tgz` handling remain.
- Remote loader packages now contain P1-P3 only. P4 is neither staged into the
  archive nor represented in the manifest, and packaging no longer requires
  or reads the Alpine P4 mount/archive. The P3 `xtcrp.tgz` file remains a
  required payload.
- The independent `tools/recover-alpine-p3.sh` repair workflow remains
  available; its explicit P4 repair uses `lbu package`, not the removed
  automatic backup `lbu commit` path.
- Syntax and local Docker remote-package/build/recovery-skip tests passed.
  The user built and deployed the package; further package/device validation
  is being continued in the Remote Alpine loader-builder Manager task.
