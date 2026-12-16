# iOS on the Samsung Galaxy Note 10+ (`d2s`)

**iOS 16.7.16 (`20H392`) on the Samsung Galaxy Note 10+ (`SM-N975F` / `d2s`, Exynos 9825).**

This repository (`d2s-bringup` branch) builds on the Exynos XNU bring-up (`ios-a5xelte` / `ios-galaxy-s8` / `ios-sweet`) to run native **iOS 16.7.16** userland (`launchd`, system daemons, `backboardd`, `SpringBoard`) on the **Galaxy Note 10+**, advertising `iPhone10,3` / `D22AP` on a read/write Journaled HFS+ dual-boot partition (`iosroot` / `sda33`, leaving Android `userdata` intact).

> ⚠️ Experimental hardware bring-up. Security is relaxed for research (permissive AMFI/sandbox, development KeyStore). Proprietary Samsung vendor firmware blobs, Apple IPSW assets, partition dumps, and SSH keys are intentionally excluded from this repository. See **[D2S_GUIDE.md](D2S_GUIDE.md)** for full architecture details and **[D2S_FIX_ALL_GUIDE.md](D2S_FIX_ALL_GUIDE.md)** for the one-command GPU/Audio/Wi-Fi/BT/SensorHub setup (`tools/d2s_fix_all.sh`).

## What works (Galaxy Note 10+ / `d2s`)

| Area | State | Details |
| --- | --- | --- |
| Boot & SMP | **Working** | Stock Samsung S-Boot → [`shim/d2s/`](shim/d2s/) EL1 loader → XNU (ARM64, 4 KiB pages, Exynos 9825 GICv2, SMP via PSCI). |
| Storage & RootFS | **Working** | Native Exynos UFS 3.0 driver mounting Journaled HFS+ `iosroot` (`sda33`) read/write in dual-boot with Android. |
| Display, Touch & S-Pen | **Working** | `1125x2436` presentation (`d2sfb_scale=1`, 60 Hz), `S6SY771` multitouch (`hsi2c_10`), S-Pen input, and physical GPIO buttons. |
| GPU / UI (Mali Metal & SpringBoard) | **Working** | Custom Mali Metal plugin, OpenGL ES / DRM bridge, translucent Dock & SpringBoard ([`userspace/d2s_metal_plugin.m`](userspace/d2s_metal_plugin.m), [`userspace/d2s_springboard.m`](userspace/d2s_springboard.m), [`userspace/eagl_d2s.m`](userspace/eagl_d2s.m)). |
| Wi-Fi (`BCM4375B1`) | **Working** | Native `B2LWifi` / `b2l_hakios_sta` driver, Settings -> Wi-Fi UI via [`userspace/d2s_commcenter.m`](userspace/d2s_commcenter.m), and automatic `/d2s-wifi/last_join.bin` fast reconnect across reboots ([`xnu/d2s/iokit/Kernel/arm/B2LWifi.cpp`](xnu/d2s/iokit/Kernel/arm/B2LWifi.cpp), [`xnu/d2s/bsd/kern/d2s_files.c`](xnu/d2s/bsd/kern/d2s_files.c)). |
| Bluetooth & Audio | **Working** | Bluetooth (`BCM4375B1` HCI) and device audio bring-up working on hardware. |
| Sensor Hub (`BCM4775B1`) | **Working** | Exynos `USI16` / `SPI17` (`0x10970000`) polled SPI master + live firmware loader ([`tools/mk_d2s_ssp_fw.py`](tools/mk_d2s_ssp_fw.py)); streaming Accel / Gyro / Mag via `/dev/d2s-sensors` & `kern.d2s_ssp_stat` ([`xnu/d2s/bsd/dev/d2s_exynos_spi.c`](xnu/d2s/bsd/dev/d2s_exynos_spi.c), [`xnu/d2s/bsd/dev/d2s_ssp.c`](xnu/d2s/bsd/dev/d2s_ssp.c); verified 12,600+ live frames, `spi_err=0`). |
| Battery / Fuel Gauge | **Working** | MAX77705 read-only GPIO bit-bang driver. |
| SSH & IPA Sideloading | **Working** | Dropbear SSH over Wi-Fi + decrypted `.ipa` signing/sideloading via [`tools/d2s-install-ipa.sh`](tools/d2s-install-ipa.sh). |
| Screen Rotation | **WIP** | Kernel orientation tracking is live in `d2s_ssp.c`; safe userspace `CMDeviceOrientationManager` injection without hanging `backboardd` is in progress. |
| Cellular Modem (`S5000AP`) | **Phase 2** | `sweet_ufs` read-only `radio` TOC/loader + [`xnu/d2s/bsd/dev/d2s_modem.c`](xnu/d2s/bsd/dev/d2s_modem.c) SMC/PMU/`sec_check`/boot verified (`ap2cp_cfg=1`, `issr3=0x2`); RIL/MBIM data plane next. |
| Control Center polish | **WIP** | Remaining UI glyph refinements. |

## How it boots (`d2s`)

```text
S-Boot (stock Samsung bootloader, EL1, MMU off)
  -> BOOT partition: shim/d2s/loader.c (relocates XNU + ADT, initializes clocks/rails)
     -> XNU kernel (d2s drivers + patches in xnu/d2s/ and xnu/patches/)
        -> Exynos UFS driver -> Journaled HFS+ iosroot (sda33)
           -> dyld + shared cache -> launchd -> backboardd + SpringBoard + Wi-Fi SSH
```

## Layout

| Path | What it is |
| --- | --- |
| [`xnu/d2s/`](xnu/d2s/) | Note 10+ (`d2s`) XNU kernel sources (`d2s_exynos_spi`, `d2s_ssp`, `d2s_sensors`, `d2s_gpu`, `d2s_mali_hakios`, `d2s_modem`, `sweet_ufs`, `b2l_hakios_sta`, `d2s_files`, `B2LWifi`, and `xnu_core_changes.patch`) |
| [`xnu/patches/`](xnu/patches/) | XNU board/platform patches (`0125-d2s-*` through `0134-d2s-*`, plus upstream S8/A5 patches) |
| [`userspace/`](userspace/) | Native iOS helpers and UI/graphics/Wi-Fi shims (`d2s_commcenter`, `d2s_metal_plugin`, `d2s_springboard`, `eagl_d2s`, `d2s_drm`, `d2s_sysctl`, `d2s_util`, `d2s_bluetool`) |
| [`shim/d2s/`](shim/d2s/) | EL1 pre-boot shim loader (`loader.c`, `start.S`, UFS/SMP/touch/PMIC probes) |
| [`tools/`](tools/) | Boot packaging (`d2s_make_boot.py`, `d2s_mkboot.py`, `mkpayload.py`, `mkfiles.py`), ADT builder (`mkadt_d2s.py`, `d2s_adt_add_cpus.py`), [`mk_d2s_ssp_fw.py`](tools/mk_d2s_ssp_fw.py), [`d2s-install-ipa.sh`](tools/d2s-install-ipa.sh), and rootfs staging scripts |
| [`D2S_GUIDE.md`](D2S_GUIDE.md) | Hardware map, build commands, and Note 10+ bring-up guide |
| `shim/dreamlte/`, `DREAMLTE_PROGRESS.md` | Original Galaxy S8 (`dreamlte`) bring-up files from upstream |

## Authors

- [@Floppikrob](https://github.com/Floppikrob): Galaxy S8 port
- [@MakrSas](https://github.com/MakrSas): contributor, mainline Linux on the S8 ([LinuxS8](https://github.com/MakrSas/LinuxS8))
- [@david-42069](https://github.com/david-42069): Galaxy Note 10+ (d2s) port: multi-core boot, full-panel display, touchscreen
- Claude (Anthropic): contributor to the Note 10+ port (touch power over ACPM, 9820 HSI2C driver)

## Credits

- [orhunnx/ios-a5xelte](https://github.com/orhunnx/ios-a5xelte): the Galaxy A5 2016 port (4 KiB pages, Exynos, S-Boot) this project is based on
- [dipa-studio/ios-sweet](https://github.com/dipa-studio/ios-sweet): the original iOS 16 port to the Redmi Note 10 Pro (its README: [docs/upstream-README.md](docs/upstream-README.md))
- [MakrSas/LinuxS8](https://github.com/MakrSas/LinuxS8): mainline Linux on the Galaxy S8, the reference for touch, buttons and UFS
- Mainline Linux (Exynos 8895, HSI2C and S6SY761 drivers), [uniLoader](https://github.com/ivoszbg/uniLoader)
- Apple's open-source releases (xnu, IOHIDFamily, hfs), [blacktop/darwin-xnu-build](https://github.com/blacktop/darwin-xnu-build), [ipsw](https://github.com/blacktop/ipsw), [apfs-fuse](https://github.com/sgan81/apfs-fuse)

iOS belongs to Apple and is not distributed here: download the IPSW yourself.

## License

The XNU patches are derived from XNU and fall under the [APSL 2.0](https://opensource.apple.com/apsl/). Code written after Linux drivers (for example `shim/dreamlte/touch_probe.c`) is GPL-2.0, see the SPDX headers. The upstream projects ios-sweet and ios-a5xelte did not state an overall license, so the remaining files have no separate license yet.
