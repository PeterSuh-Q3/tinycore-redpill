# alpine-redpill v1.4.7.6

## Wi-Fi network connectivity

Wi-Fi connectivity has been expanded for systems where a wired connection is unavailable or a wireless adapter is preferred. In Alpine, scan for an access point or enter its SSID manually, and check the wireless interface and IP address in the monitor. Junior and DSM can also attempt to connect using the saved settings.

Configuring Wi-Fi selects the required `all-modules (PML)` and EUDEV-based device detection. Rebuild the loader after changing the settings. The password is stored as an SSID-derived PSK rather than plaintext. If an existing configuration contains only a plaintext password, enter it again in the Wi-Fi menu. The PSK is itself a credential and should not be shared.

## Wireless adapter coverage

The following are major families covered by the prepared drivers and firmware, not a guarantee that every adapter will work. Device ID, bus type, DSM platform, kernel version, and firmware all affect compatibility.

- **Intel:** `iwlwifi` devices including Wireless-AC 3160, 3168, 7260, 7265, 8260, 8265, 9260 and Wi-Fi 6/6E AX families. BE200 firmware is also prepared, but connectivity in FRIEND and DSM requires separate verification.
- **Realtek:** RTL81xx and RTL88xx devices covered by the included `rtlwifi`, `rtl8xxxu`, and `rtw88` drivers. Some devices are limited by platform or kernel.
- **MediaTek:** MT7601U USB wireless adapters.
- **Broadcom:** `bcm4360_open` for the BCM4360 family (PCI IDs `14e4:4360`, `43a0`, `43a1`, and `43a2`), and `brcmfmac` firmware for BCM4350, 4350C2, 4356, 43570, 4358, 43602, 4366B, 4366C, and 4371 PCIe families. Some devices may need board-specific settings or additional verification.

## Wi-Fi-only boot environments

For systems without wired networking, the existing default FRIEND boot entry uses Wi-Fi when valid settings and a verified firmware initramfs are available. No separate boot entry is added. Removing the Wi-Fi configuration and rebuilding restores the original wired boot behavior. This path requires a Wi-Fi-capable FRIEND and the separate firmware initramfs; FRIEND `v0.1.5o` is currently a pre-release. Verify connectivity and routing on the target system before relying on it.

An existing Wi-Fi firmware initramfs on P3 may not be replaced automatically. If newer firmware is required, remove `firmwarewifi.cpio.gz` and `firmwarewifi.cpio.gz.sha256` from P3 and rebuild the loader.

## Build reliability

Wi-Fi configuration validation could fail in some environments, and files left behind after a failed build could prevent a retry. Configuration validation and source recovery have been improved so users can rebuild more reliably.
