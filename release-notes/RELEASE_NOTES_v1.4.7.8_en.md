# alpine-redpill v1.4.7.8

### Network status and console startup

When checking the loader, the monitor now labels addresses as Static or Dynamic, making it easier to distinguish configured addresses from other assigned addresses.

Netconsole could start before the NIC was ready or be initialized more than once. It now waits for the selected interface to be up with carrier, prevents concurrent initialization and records its outcome in the netconsole error log. If the interface does not become ready within the wait limit, boot continues without forcing the link up.

FRIEND now shows the Wi-Fi address alongside the wired address when available. A working wired connection remains the preferred route and DNS source; Wi-Fi remains a secondary interface. FRIEND changes require the corresponding updated FRIEND image.

### Storage and loader reliability

Some systems repeatedly displayed SATA `Invalid parameter` messages during startup. For kernel 5 and newer, the loader now applies the validated correction when the matching kernel layout is detected. Unrecognized layouts are left unchanged.

Alpine now restores Python 3 for the kernel patch step. If package installation reports unrelated errors, the loader checks the actual Python runtime before deciding whether to stop.

The production loader now follows the tested kernel-selection path, keeping the detourbmi2 kernel separate from the normal and custom paths. The selected module pack remains independent of that choice.

### SDHCI storage support

On kernel 5.10.55, the SDHCI PCI data provider needed a GPL license declaration to use GPL-only kernel symbols. Corrected modules have been built for 15 platform/DSM combinations. This module-source update requires repackaging and publishing the corresponding module packs before loaders can download it.

### MSHELL Manager 1.6.4

The updated Manager checks the DSM administrator session while console connections are open and closes them after the session expires. Intel GPU power information and the `intel_gpu_top` console are available again on supported kernel 5+ systems; kernel 4 remains restricted. Docker Rebuilder logs provide more detail when loader P3 cannot be located, without modifying it.
