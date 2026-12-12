# alpine-redpill v1.4.7.5

## NVMe-only system stability

On systems using only NVMe disks, DSM startup could be affected by when the system partition became ready. The `nvmesystem` addon now checks that the system partition device node has stabilized and applies NULL exception protection to supported `scemd` patterns. The additional protection is skipped when the binary cannot be verified against the expected patch conditions.

## Retrying after a build failure

After a loader build failed, for example because of a network error, cleanup could remove the source directory and prevent another build even though the `nvmesystem` selection was saved. The loader now preserves the selection while safely restoring local sources and distinguishes network download problems from an invalid addon list.

## Network interface ordering

On some systems, the `eth0` and `eth1` names can differ from PCI bus order, making it difficult to identify the intended port. When the order differs, the menu shows the proposed changes and asks for approval. Reordering can temporarily disconnect the network and SSH sessions. If the order already matches or you decline, the connection and DHCP settings are left unchanged.

## Wi-Fi tools

Wi-Fi tools were included only for some models, which could cause builds requiring them to fail. They are now included across supported platforms. Actual Wi-Fi availability still depends on the wireless device and driver support.
