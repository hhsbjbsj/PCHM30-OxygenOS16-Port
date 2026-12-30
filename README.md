# OPPO A11x (PCHM30 / SM6125) — OxygenOS 16 (Android 16) Debloated Port

The final standalone **OxygenOS 16** (Android 16, SDK 36) ported to OPPO A11x (`PCHM30`, Snapdragon 665) as a single-partition LZ4HC EROFS system image fitting directly inside stock `/dev/block/sda7` (5.10 GiB, no repartitioning needed), reusing the frozen Android 11 `/vendor` and `/odm`.

- **Donor**: OnePlus 12 Official OxygenOS 16.0.3.500(EX01) (`CPH2583_16.0.3.500_NA`)
- **Kernel**: Linux 4.14 Run28 (BPF ringbuf + `epoll_pwait2` + `sk_clone_lock` RCU-stall fix + KernelSU)
- **Hardware Layer**: Rear capacitive fingerprint bridge, QCRIL audio bridge, BOE 720x1600 60Hz waterdrop LCD cutout & brightness calibration, Wi-Fi Hotspot `netd` fix, hardware OMX video decode fix, GrapheneOS Camera, v6 smoothness/audio/wallpaper tuning
- **Debloat**: Stripped flagship AI models, 4K live wallpaper videos, third-party bloat, Google SetupWizard (no CN OOBE stall), and heavy optional Google consumer apps while preserving core OxygenOS 16 apps, Simplified Chinese, Gboard, and GMS Core + Google Play Store.
