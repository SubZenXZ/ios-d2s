# iOS 16 (Darwin XNU 22.6.0) on Samsung Galaxy Note 10+ (`SM-N975F` / `d2s` / Exynos 9825)

This guide documents the full architecture, current progress, build system, and open challenges for running native Apple iOS 16 userspace on the **Samsung Galaxy Note 10+** dual-booting with Android. For the all-in-one GPU/Audio/Wi-Fi/BT/Sensor Hub fix command (`tools/d2s_fix_all.sh`), see **[D2S_FIX_ALL_GUIDE.md](D2S_FIX_ALL_GUIDE.md)**.

---

## 1. Project Overview & Hardware Architecture

- **Target Device:** Samsung Galaxy Note 10+ (Global Exynos, Model: `SM-N975F`, Codename: `d2s`)
- **SoC:** Samsung Exynos 9825 (7nm EUV)
  - **CPUs (8 cores):**
    - 4x Cortex-A55 @ 1.95 GHz (LITTLE, MPIDR `0x000` - `0x003`)
    - 2x Cortex-A75 @ 2.40 GHz (MID, MPIDR `0x004` - `0x005`)
    - 2x Mongoose M4 @ 2.73 GHz (BIG, MPIDR `0x100` - `0x101`)
  - **Interrupt Controller:** ARM GIC-400 (**GICv2**, GICD: `0x10101000`, GICC: `0x10102000`)
  - **Storage:** Internal UFS 3.0 (`13d60000.ufs` / `sda`)
  - **Display:** 6.8" Dynamic AMOLED (1440x3040 @ 60Hz, Framebuffer: `0xca000000`)
  - **Touchscreen Controller:** Samsung **S6SY771** (`sec,sec_ts`) on `hsi2c_10` (`0x104b0000`)
- **Software Stack:**
  - **Kernel:** Apple XNU Darwin 22.6.0 (`xnu-8796.141.3`) compiled for ARM64 with Exynos platform patches
  - **Userspace:** iOS 16.7.16 root filesystem (`launchd` -> `backboardd` -> `SpringBoard` GUI)
  - **Root Partition:** UFS partition `sda33` (labeled `iosroot`, ~50 GB), preserving Android `userdata` (`sda32`) untouched for clean dual-boot.

---

## 2. Current Working Status

| Component | Status | Details |
| :--- | :--- | :--- |
| **Boot Chain & SMP** | **WORKING** | S-Boot hands off to [`shim/d2s`](shim/d2s), MMU transitions cleanly, and XNU boots multi-core via PSCI + GICv2. |
| **Display & iOS 16 GUI** | **WORKING** | `1125x2436` (`d2sfb_scale=1`, 60 Hz) scanout, Mali Metal plugin + translucent Dock & SpringBoard GUI. |
| **Touchscreen & S-Pen** | **WORKING** | `S6SY771` controller on `hsi2c_10` (`0x104b0000`) and S-Pen input working in iOS UI. |
| **Hardware Buttons & Battery** | **WORKING** | Volume/Power GPIO HID events and MAX77705 fuel gauge readout working. |
| **Storage (UFS 3.0 & HFS+)** | **WORKING** | UFS controller (`0x13d60000`) mounts `sda33` (`iosroot`) read/write with Journaled HFS+ in dual-boot with Android. |
| **Wi-Fi, Bluetooth & Audio** | **WORKING** | `BCM4375B1` Wi-Fi (`B2LWifi`, early firmware mount via `d2s_files.c`, Settings Wi-Fi UI, `/d2s-wifi/last_join.bin` fast boot reconnect), Bluetooth HCI, and audio working. |
| **Sensor Hub (`BCM4775B1`)** | **WORKING** | Exynos `USI16`/`SPI17` (`0x10970000`) live firmware download + streaming Accel/Gyro/Mag (`kern.d2s_ssp_stat`, 12,600+ frames). |
| **Cellular Modem (`S5000AP`)** | **PHASE 2** | `sweet_ufs` read-only `radio` TOC/loader + `d2s_modem.c` SMC/PMU/`sec_check`/boot verified (`ap2cp_cfg=1`, `issr3=0x2`); RIL/MBIM data plane next. |
| **SSH & IPA Sideloading** | **WORKING** | Dropbear SSH over Wi-Fi and decrypted `.ipa` signing/installation via [`tools/d2s-install-ipa.sh`](tools/d2s-install-ipa.sh). |
| **Screen Rotation** | **IN PROGRESS** | Kernel orientation tracking is live; userspace `CMDeviceOrientationManager` injection in development. |

---

## 3. Repository Structure

```text
.
├── D2S_GUIDE.md               # This documentation
├── d2s_v92_4gb.adt            # Production Apple Device Tree (1125x2436, 4 GB DRAM, SMP)
├── shim/
│   └── d2s/                   # EL1 pre-boot shim loader for Exynos 9825
│       ├── build.sh           # AArch64 bare-metal loader build script
│       ├── loader.c           # Main loader: relocates XNU segments, setups boot_args
│       ├── start.S            # Assembly entry point (S-Boot handover, stack init)
│       ├── touch_probe.c      # S6SY771 I2C / USI / MAX77705 hardware probe
│       └── loader.ld          # Linker script (entry at 0x10008000)
├── tools/
│   ├── d2s_make_boot.py       # ALL-IN-ONE build script to produce boot.img
│   ├── d2s_mkboot.py          # Samsung Android boot image v1 generator
│   ├── mkadt_d2s.py           # Apple Device Tree (ADT) generator for d2s
│   ├── mkpayload.py           # SWEETXNU payload generator (Mach-O + ADT + boot-args)
│   ├── mkfiles.py             # Optional D2SFILE1 boot-time file injector (--files)
│   ├── mk_d2s_ssp_fw.py       # Sensor Hub firmware builder (bcm_sensorhub_a1.bin)
│   ├── d2s_pack_userspace.sh  # Pack clean redistributable userspace tarball (zero keys/secrets)
│   ├── d2s_fix_all.sh         # All-in-one iosroot installer/verifier (bundle + adb --pull-vendor)
│   ├── d2s_merged.dtb         # Note 10+ stock Device Tree Blob (DTB)
│   └── stage_d2s_iosroot.sh   # IPSW -> 12 GB Case-sensitive HFS+ sparseimage staging
├── userspace/                 # d2s_commcenter, GPU/Metal/EAGL/SpringBoard shims, d2s_sysctl, d2s_growhfs
└── xnu/
    ├── patches/               # Base S8/A5/d2s XNU patches (0001..0134)
    └── d2s/                   # Complete Note 10+ driver sources + xnu_core_changes.patch overlay
```

---

## 4. Prerequisites & Setup

### A. Host System (macOS or Linux)
1. **AArch64 Toolchain:**
   - **macOS:** `brew install aarch64-elf-binutils aarch64-elf-gcc`
   - **Ubuntu/Debian:** `sudo apt-get install gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu`
2. **Python 3.8+**
3. **Android Tools:** `adb` and `fastboot`

### B. Device Setup (Galaxy Note 10+)
1. Unlocked bootloader with **OrangeFox** or **TWRP Recovery** installed.
2. Backup copy of your stock Android `boot.img` (saved as `stock_boot.img` in the repo root).
3. Dual-boot partition `sda33` created on internal UFS (50 GB).

---

## 5. Building XNU (Linux / Windows / macOS) & Packing `boot.img`

XNU itself must be compiled on macOS (Xcode + Apple SDKs). **If you are on Linux or Windows**, use the repository's GitHub Actions workflow instead of setting up a Mac VM:

### A. Building XNU via GitHub Actions (No macOS Required for Kernel Compile)
1. Fork this repository on GitHub (on the `d2s-bringup` branch).
2. Open **Actions -> Build XNU kernel -> Run workflow** (`macos-15` runner):
   - `macos_version`: `13.5`
   - `kernel_config`: `DEVELOPMENT`
   - `machine_config`: `A5XELTE`
3. `.github/workflows/xnu.yml` automatically applies `xnu/patches/` **and overlays `xnu/d2s/`** (`bsd/`, `iokit/`, and `xnu_core_changes.patch`) so all Note 10+ drivers (`B2LWifi`, `D2SGPU`, `d2s_ssp`, `d2s_modem`, etc.) are compiled in.
4. Download the `xnu-kernel` workflow artifact. It contains:
   - `kernel.development.a5xelte` (compiled XNU Mach-O kernel)
   - `d2s_v92_4gb.adt` (production Apple Device Tree: `1125x2436`, 4 GB DRAM bank, SMP)
   - `d2s_merged.dtb` (Exynos 9825 Linux DTB)

### B. Quick One-Step `boot.img` Build (macOS / Linux)
To compile the shim loader, use `d2s_v92_4gb.adt`, pack the `SWEETXNU` payload with the production boot-args, and output a flashable Samsung `boot.img`:

```bash
python3 tools/d2s_make_boot.py \
    --stock /path/to/stock_boot.img \
    --kernel /path/to/kernel.development.a5xelte \
    --adt d2s_v92_4gb.adt \
    --dtb tools/d2s_merged.dtb \
    --out boot_d2s_xnu.img
```

> **Note:** `tools/d2s_make_boot.py` automatically selects `d2s_v92_4gb.adt` (`1125x2436`) and the full production `DEFAULT_CMDLINE` if `--adt` and `--cmdline` are omitted. Do **not** replace `d2s_v92_4gb.adt` with an older single-core `d2s.adt`, because memory layout and SMP CPU nodes differ.

### C. Manual Step-by-Step Build & Packaging Parameters

#### 1. Compile the EL1 Shim Loader
```bash
cd shim/d2s
./build.sh
cd ../..
# Outputs: shim/d2s/out/Image
```

#### 2. Apple Device Tree (`d2s_v92_4gb.adt`)
Use the verified **`d2s_v92_4gb.adt`** checked into the repo root (12,952 bytes, `1125x2436` @ 3x geometry, 4 GB DRAM bank, multi-core SMP nodes). Only regenerate via `mkadt_d2s.py` + `d2s_adt_add_cpus.py` if testing custom resolutions.

#### 3. Pack the `SWEETXNU` Payload
`mkpayload.py` bundles `<kernel> <adt> <payload.bin> --cmdline ...` (plus optional `--files files.bin` created with `tools/mkfiles.py` for early kernel-side file injection into `iosroot`):

```bash
python3 tools/mkpayload.py \
    /path/to/kernel.development.a5xelte \
    d2s_v92_4gb.adt \
    payload_d2s.bin \
    --cmdline "debug=0xc serial=3 cpus=3 keepsyms=1 -noprogress rd=ufsroot0 ufsroot=iosroot unentitled_ios_sim_launch=1 ignition_level=1 wdt_test=no_user_checkin ufsrw=1 rootrw=1 launchd_unsecure_cache=1 wdt=-1 a5fb_noconsole=1 sweetfb_hz=60 d2sfb_scale=1 b2l_fb_zc=0 a5keys=1 s8touch=1 sweetbattery=1 cs_enforcement_disable=1 amfi_get_out_of_my_way=1 d2s_wall=1 d2s_ssh=1 d2s_spen=1 d2s_bt=1 b2l_bt=4 d2s_shub=6 d2senv=SpringBoard:DYLD_INSERT_LIBRARIES=/usr/lib/libd2s-eagl-a3b176cc.dylib:/usr/local/lib/d2s-metal/libd2s-springboard.dylib"
```

Key flags explained:
- `cpus=3`: Enable SMP bring-up across cores
- `rd=ufsroot0 ufsroot=iosroot ufsrw=1 rootrw=1`: Mount UFS GPT partition `iosroot` (`sda33`) read-write
- `a5fb_noconsole=1 sweetfb_hz=60 d2sfb_scale=1 b2l_fb_zc=0`: Display scanout and framebuffer scaling
- `d2s_spen=1 d2s_bt=1 b2l_bt=4 d2s_shub=6 d2s_wall=1 d2s_ssh=1`: S-Pen, Bluetooth, Sensor Hub SPI/USI, wallpaper/SSH toggles
- `d2senv=...`: `DYLD_INSERT_LIBRARIES` hooks for the EAGL/Mali GPU and SpringBoard shims (these `.dylib` files must exist inside `iosroot`)

#### 4. Merge Kernel Blob (`loader` @ `0x0`, `payload` @ `0x40000`, `dtb` appended)
```bash
python3 -c '
loader = open("shim/d2s/out/Image", "rb").read().ljust(0x40000, b"\x00")
payload = open("payload_d2s.bin", "rb").read()
dtb = open("tools/d2s_merged.dtb", "rb").read()
open("kblob_d2s.bin", "wb").write(loader + payload + dtb)
'
```

#### 5. Package into Samsung Android Boot Image (`SEANDROIDENFORCE`)
```bash
python3 tools/d2s_mkboot.py /path/to/stock_boot.img kblob_d2s.bin /dev/null boot_d2s_xnu.img
```

---

## 6. Preparing & Flashing `iosroot` (`sda33`)

> ⚠️ **Important:** `boot.img` alone only initializes early display (`SimpleFB`) / brightness. Full **Wi-Fi, Bluetooth, GPU (Mali Metal/EAGL), Sensor Hub, and `Settings -> Wi-Fi`** require both a kernel built with `xnu/d2s/` **and** a properly staged `iosroot` (`sda33`) containing the userspace shims and proprietary Samsung vendor firmware blobs.

### A. Why `decmpfs` Panic (`err 5` / `launchd errno 8`) Happens
If booting `sda33` stops at:
```text
decmpfs.c:1831:decmpfs_read_compressed: <private>: decmpfs_fetch_uncompressed_data err 5
panic: Process 1 exec of /sbin/launchd failed, errno 8
```
the HFS+ compressed resource forks (`com.apple.decmpfs` / `com.apple.ResourceFork`) on `sda33` are missing or incomplete:
1. Copying files off an iOS IPSW with standard `cp`, `tar`, Windows tools, or `rsync` without `--extended-attributes` (`-X`) strips compressed data, leaving `/sbin/launchd` unreadable (`EIO` = `err 5`).
2. Writing an unconverted `.sparseimage` or Android `.simg` directly to `sda33` instead of a flat raw HFS+ image (`-format UDTO`).
3. Pushing a multi-GB image into recovery `/tmp` (exhausts RAM and writes a truncated image).

### B. Staging `ios16-root.sparseimage` on macOS (from iOS 16.7.16 / `20H392` IPSW)
Using macOS (`hdiutil` preserves Apple HFS+ `decmpfs` compression and extended attributes):
1. Extract the iPhone10,3 iOS 16.7.16 (`20H392`) IPSW root DMG (`087-86698-044.dmg`) and Cryptex DMGs (`087-86593-047.dmg` SystemOS, `087-86715-047.dmg` AppOS).
2. Run [`tools/stage_d2s_iosroot.sh`](tools/stage_d2s_iosroot.sh), which creates a **12 GB** sparse image formatted as **Case-sensitive Journaled HFS+** (`-size 12g -type SPARSE -fs "Case-sensitive Journaled HFS+" -volname iOSRoot`), copies the rootfs with `rsync -aH --numeric-ids --extended-attributes`, merges Cryptex dyld shared cache, and prepares `/private/var/db/diagnostics`.
3. Install compiled `userspace/` shims and Samsung firmware blobs into the mounted `iOSRoot`:
   - **Wi-Fi / BT blobs** (from stock Galaxy Note 10+ `/vendor`):
     - `/d2s-wifi/fw.bin`, `/d2s-wifi/nvram.txt`, `/d2s-wifi/clm.blob`
     - `/d2s-wifi/bt.hcd`
   - **Sensor Hub firmware** (generated with `tools/mk_d2s_ssp_fw.py`):
     - `/d2s-ssp/bcm_sensorhub_a1.bin`
   - **GPU / SpringBoard / Wi-Fi UI shims** (built from `userspace/`):
     - `/usr/lib/libd2s-eagl-a3b176cc.dylib`, `/usr/local/lib/d2s-metal/libd2s-springboard.dylib`, `/System/Library/Extensions/D2SMetalv1.bundle/D2SMetalv1`
     - `/usr/local/bin/d2s-commcenter` + patched `/System/Library/xpc/launchd.plist` (`userspace/launchd_patch.py`), Dropbear SSH binaries.

### C. Converting Sparseimage to Raw & Partitioning `sda33` in OrangeFox Recovery
1. Detach `iOSRoot` and convert `.sparseimage` to a flat raw image (`.cdr`):
   ```bash
   hdiutil convert ios16-root.sparseimage -format UDTO -o ios16-root.raw
   # Outputs: ios16-root.raw.cdr (12 GB flat HFS+ image)
   ```
2. Boot the Note 10+ into **OrangeFox / TWRP Recovery** and inspect UFS GPT partitions:
   ```bash
   adb shell "sgdisk --print /dev/block/sda"
   ```
   Shrink Android `userdata` (`sda32`) by **50 GB (`51200 MiB`)** and create partition `33` (`iosroot`, type `8300` or `AF00`) in the freed space (back up Android data beforehand). Reboot recovery once so Linux exposes `/dev/block/sda33`. *(The 12 GB HFS+ filesystem is flashed first, then expanded to fill the 50 GB `sda33` partition via `userspace/d2s_growhfs.c`.)*
3. Stream the raw `.cdr` directly from host to `sda33` over USB **without writing to `/tmp`**:
   ```bash
   adb shell "dd of=/dev/block/sda33 bs=4M" < ios16-root.raw.cdr
   adb shell sync
   ```
   *(If you already have a pre-staged raw `.cdr`/`.img` created on macOS, Linux/Windows users can stream that raw image directly to `/dev/block/sda33` in the same way.)*

---

## 7. Flashing `boot.img` to Device

### Method 1: Via ADB (Device in OrangeFox / TWRP)
```bash
adb push boot_d2s_xnu.img /tmp/boot_d2s_xnu.img
adb shell "dd if=/tmp/boot_d2s_xnu.img of=/dev/block/platform/13d60000.ufs/by-name/boot bs=4096 && sync"
adb reboot
```

### Method 2: Via Fastboot / Download Mode
```bash
fastboot flash boot boot_d2s_xnu.img
fastboot reboot
```

---

## 8. Key Architecture & Hardware Offsets (Exynos 9825)

| Subsystem | Physical Address (PA) | Description |
| :--- | :--- | :--- |
| **DRAM High Bank** | `0x900000000` | Clean high DRAM bank (above firmware carve-outs) handed to XNU. |
| **Framebuffer** | `0xca000000` | Exynos DECON display controller base (`1440x3040`, 32-bit ARGB). |
| **UFS 3.0 Controller** | `0x13d60000` | Universal Flash Storage controller (UFS HCI registers). |
| **GIC-400 (GICv2)** | `0x10101000` (GICD) / `0x10102000` (GICC) | Core interrupt controller. |
| **Touchscreen (HSI2C 10)** | `0x104b0000` | Samsung High-Speed I2C controller for S6SY771 touch IC. |
| **Touch USI Block** | `0x104b00c0` | Universal Serial Interface control (`USI_CONFIG` @ `+0xC0`, `USI_CON` @ `+0xC4`). |
| **Touch SCL / SDA Pins** | `0x10430020` | `gpp1-4` (SCL) and `gpp1-5` (SDA) on `pinctrl@10430000` (Function 2). |
| **Touch IRQ Pin** | `0x15850020` | `gpa1-0` on `pinctrl@15850000` (Bank 1, DAT at offset `+0x24`). |
| **Ramoops Console** | `0xeb308000` | Persistent RAM console buffer (read via `/sys/fs/pstore/console-ramoops-0`). |

---

## 9. Open Collaboration Tasks

### Task A: Touchscreen Driver (`S6SY771`)
- **Location:** `shim/d2s/touch_probe.c` and `xnu/patches/0124-dreamlte-s8.patch` (`s8ts_thread`).
- **Goal:** Get the I2C event loop reading coordinates from `0x104b0000` and forwarding them via `sweet_hid_touch(tid, down, x, y)` into `SweetHIDTouch` (`IOHIDDigitizerEvent`).

### Task B: SMP Multi-Core Enablement
- **Goal:** Secondary CPUs (Cortex-A75 / Mongoose M4) brought online via standard ARM PSCI `CPU_ON` calls (`0xc4000003`), configuring GICv2 CPU interface without triggering GICv3 system register faults.

---

## 10. Reading Debug Logs
If the system crashes or reboots into recovery, the full early boot log from the loader and XNU is preserved in pstore memory:
```bash
adb shell "cat /sys/fs/pstore/console-ramoops-0"
```
Or for kernel messages:
```bash
adb shell "cat /sys/fs/pstore/pmsg-ramoops-0"
```
