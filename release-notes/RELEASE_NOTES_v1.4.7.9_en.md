# alpine-redpill v1.4.7.9

### DSM installation space

Before building, the loader checks the available filesystem space on the DSM system partition when it can be read. Below 750 MiB it warns that DSM installation may fail, so space can be freed before starting the installer. This is a warning, not a guarantee that installation will succeed.

### Junior networking

Junior no longer requests the IPv6 DHCP client when the image does not contain `dhcp6c`, avoiding a missing-command error. IPv6 router advertisements remain enabled.

### Disk initialization

Disks previously appeared individually or under ambiguous RAID labels, making it hard to tell which storage pool would be affected. Synology Disk and Partition Handling now opens **Initialize Disks (excluding loader)** with storage pools first, including an Unused Pool for disks without an identified pool. Pool numbers are derived from recognized volume groups; unknown pools remain separate.

Within a pool, select a RAID group or individual disks. Group selection checks its members; changing individual selections updates the group check automatically. Only checked disks are targeted.

Active selected data pools are checked for complete RAID and LVM dependencies before deactivation. The loader, mounted or swap devices, shared or unverified active stacks, and system RAID remain protected. Eligible volume groups are deactivated and RAID stopped before signatures are cleared. This is irreversible and is not secure erasure or DSM pool removal. Back up data first; check DSM Storage Manager for remaining entries afterwards.

The menu and warnings are translated across the supported languages. Updated helpers are included in the loader package.
