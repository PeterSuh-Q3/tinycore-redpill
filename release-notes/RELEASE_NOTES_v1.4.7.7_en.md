# alpine-redpill v1.4.7.7

Wi-Fi compatibility has been improved for systems using a wireless adapter alongside a wired network device.

**A wired network adapter is required.** Wi-Fi is a secondary interface. DSM boot and network stability with Wi-Fi alone have not been verified, so the loader warns and stops when it detects a Wi-Fi-only configuration. Connect at least one built-in or USB wired adapter and retry. A cable connection is not required by this check.

- DSM loader builds select an appropriate Wi-Fi module and firmware package for supported Intel and other wireless devices, reducing driver compatibility conflicts.
- Alpine prepares Intel, MediaTek, Broadcom and Realtek Wi-Fi firmware earlier, helping adapters become available during startup.
- When Wi-Fi is configured, the FRIEND Junior boot entry also loads the required Wi-Fi firmware. The updated FRIEND component is required for its Wi-Fi-only boot warning.
- The wired-adapter warning now uses the saved menu language even when it appears before normal language initialization. Its translation is prepared from the local language archive without an internet connection.

Wireless compatibility depends on the adapter, platform and DSM version. A detected adapter or selected package does not guarantee successful operation on every system.
