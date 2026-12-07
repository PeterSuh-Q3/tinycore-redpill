# alpine-redpill v1.4.7.4

## NVMe-only system guidance

On systems using only NVMe data disks, a saved `nvmesystem` selection could appear disabled in the menu. The saved choice is now reflected correctly. If all disks other than the loader are NVMe and the addon is disabled, the loader offers to open the setting before building. You can choose whether to enable it.

## HP MicroServer Gen7 compatibility

On HP MicroServer N36L, N40L, and N54L systems, an unsupported AMD GPU package could be installed automatically and enter a repair state. The package is no longer automatically included on these models.

## Model and build compatibility

Avoton model selection and DSM version information have been updated, along with reliability improvements for some remote builds and PAT verification.
