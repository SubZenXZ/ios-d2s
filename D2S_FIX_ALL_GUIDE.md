# Galaxy Note 10+ (`d2s`) Complete Bring-Up & Fix-All Guide (Audio, GPU, Wi-Fi, Bluetooth, Sensor Hub)

This guide explains how to go from a bare display-only boot ("brightness works, nothing else") to a full iOS 16.7.16 (`20H392`) bring-up with **Mali GPU (Metal / EAGL / SpringBoard), CoreAudio, Wi-Fi (`BCM4375B1`), Bluetooth HCI, Sensor Hub (`BCM4775B1`), and SSH**, without sharing anyone's personal `iosroot` partition image.

---

## 1. Why You Should NOT Share or Use Someone Else's `iosroot` Backup

A live `iosroot` (`sda33`) partition contains:
- Personal Wi-Fi credentials and reconnect state (`/d2s-wifi/wifi.conf`, `/d2s-wifi/last_join.bin`)
- Dropbear SSH private keys and authorized keys
- System/crash logs and `/private/var/mobile` user data
- Copyrighted Apple iOS system binaries and device-specific Samsung `/vendor` firmware blobs

Instead, keep your own clean iOS rootfs staged from Apple's IPSW, extract proprietary `/vendor` firmware blobs from **your own** Galaxy Note 10+, and install only the clean redistributable userspace binaries using `tools/d2s_fix_all.sh`.

---

## 2. Why `boot.img` Alone Only Gives Brightness (`SimpleFB`)

1. **Kernel drivers (`xnu/d2s/`):** Audio (`D2SAudio.h`), GPU (`D2SGPU`, `B2LMaliService`), Wi-Fi (`B2LWifi`), Bluetooth (`B2LBluetooth`), and Sensor Hub (`d2s_ssp`) live inside XNU. Make sure you use a kernel built **with** `.github/workflows/xnu.yml` on `d2s-bringup` (which overlays `xnu/d2s/` after `xnu/patches/`).
2. **Userspace shims & vendor firmware (`iosroot` / `sda33`):** `boot.img` alone can only drive the early framebuffer (`SimpleFB`). Everything else needs matching userspace libraries and `/vendor` firmware inside `sda33`:
   - **GPU & SpringBoard UI:** `/System/Library/Extensions/D2SMetalv1.bundle`, `/usr/local/lib/d2s-metal/{libhakiosmetal.dylib,libhakiosair.dylib,libd2s-springboard.dylib}`, `/usr/lib/libd2s-eagl-a3b176cc.dylib`, `/usr/lib/libOSMesa.8.dylib`, `/usr/lib/libdrm.2.dylib`
   - **Audio:** `/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver` (talks to `/dev/hakios-audio` exposed by XNU)
   - **Wi-Fi (`BCM4375B1`):** `/d2s-wifi/{fw.bin,nvram.txt,clm.blob}` + `/usr/local/bin/d2s-commcenter` + patched `/System/Library/xpc/launchd.plist`
   - **Bluetooth:** `/d2s-wifi/bt.hcd` + `/usr/sbin/BlueTool`
   - **Sensor Hub (`BCM4775B1`):** `/d2s-ssp/bcm_sensorhub_a1.bin`
   - **SSH:** `/usr/local/bin/dropbear` + `/usr/local/lib/d2s-ssh/libd2s-sshd.dylib`

---

## 3. Step 1 — Build XNU Kernel via GitHub Actions (No Mac Needed)

1. Fork this repository on the `d2s-bringup` branch.
2. Open **Actions -> Build XNU kernel -> Run workflow** (`macos-15`):
   - `macos_version`: `13.5`
   - `kernel_config`: `DEVELOPMENT`
   - `machine_config`: `A5XELTE`
3. Download the `xnu-kernel` artifact when finished. It bundles:
   - `kernel.development.a5xelte` (full `d2s` XNU Mach-O kernel)
   - `d2s_v92_4gb.adt` (`1125x2436`, 4 GB DRAM layout, SMP)
   - `d2s_merged.dtb` (Exynos 9825 Linux DTB)

---

## 4. Step 2 — Stage a Clean `iosroot` Without `decmpfs` / `launchd` Panics

If booting `sda33` fails with:
```text
decmpfs.c:1831:decmpfs_read_compressed: <private>: decmpfs_fetch_uncompressed_data err 5
panic: Process 1 exec of /sbin/launchd failed, errno 8
```
compressed HFS+ resource forks (`com.apple.decmpfs`) were stripped or the image was flashed in the wrong format or truncated in `/tmp`.

1. On **macOS**, extract the `iPhone10,3` iOS 16.7.16 (`20H392`) IPSW and run [`tools/stage_d2s_iosroot.sh`](tools/stage_d2s_iosroot.sh) to build a **12 GB** `Case-sensitive Journaled HFS+` sparse image (`ios16-root.sparseimage`) with extended attributes intact (`rsync -aH --numeric-ids --extended-attributes`).
2. Keep the sparseimage attached (`hdiutil attach ios16-root.sparseimage -readwrite -owners on`, usually `/Volumes/iOSRoot`) for Step 3 below.

---

## 5. Step 3 — One-Command Fix (`tools/d2s_fix_all.sh`)

Download `d2s-userspace-bundle.tar.gz` (from GitHub Releases, or built via `tools/d2s_pack_userspace.sh`), boot your Galaxy Note 10+ into **OrangeFox / TWRP Recovery** and connect USB, then run:

```bash
chmod +x tools/d2s_fix_all.sh

./tools/d2s_fix_all.sh \
    --root /Volumes/iOSRoot \
    --bundle /path/to/d2s-userspace-bundle.tar.gz \
    --pull-vendor \
    --ssh-pubkey ~/.ssh/id_ed25519.pub
```

### What `d2s_fix_all.sh` Does Automatically
1. Backs up `<root>/usr/sbin/BlueTool` to `BlueTool.orig` (if not backed up) and extracts the clean userspace bundle (GPU Metal/EAGL/OSMesa/DRM, `HakiosAudio.driver`, `d2s-commcenter`, `BlueTool`, `dropbear`, `libd2s-sshd.dylib`).
2. Mounts `/vendor` read-only via `adb` on your Note 10+ and pulls **your own** Wi-Fi (`bcmdhd_sta.bin_b1` -> `/d2s-wifi/fw.bin`, `bcmdhd_clm.blob` -> `/d2s-wifi/clm.blob`, `nvram.txt_*_b1` -> `/d2s-wifi/nvram.txt`), Bluetooth (`bcm4375B1*.hcd` -> `/d2s-wifi/bt.hcd`), and Sensor Hub firmware (`bbd_patch.bin` -> `/d2s-ssp/bcm_sensorhub_a1.bin` via `tools/mk_d2s_ssp_fw.py`).
   - *Offline option:* If you already dumped vendor files to a folder, pass `--vendor-dir /path/to/vendor_dump` instead of `--pull-vendor`.
3. Backs up `/System/Library/xpc/launchd.plist` to `launchd.plist.orig` and patches it via `userspace/launchd_patch.py` to start `com.d2s.commcenter` (`Settings -> Wi-Fi` UI).
4. Creates `/private/etc/dropbear`, `scp`/`dropbearkey` symlinks, and installs your `--ssh-pubkey`.
5. Runs a full `[OK]` / `[MISSING]` verification checklist across all subsystems.

To inspect an existing mounted rootfs without modifying anything:
```bash
./tools/d2s_fix_all.sh --root /Volumes/iOSRoot --check-only
```

---

## 6. Step 4 — Convert, Partition `sda33` (50 GB), Flash Rootfs & `boot.img`

1. Detach `iOSRoot` and convert `.sparseimage` to a flat raw sector image (`.cdr`):
   ```bash
   hdiutil detach /Volumes/iOSRoot
   hdiutil convert ios16-root.sparseimage -format UDTO -o ios16-root.raw
   ```
2. In **OrangeFox / TWRP**, inspect UFS GPT with `adb shell "sgdisk --print /dev/block/sda"`, shrink Android `userdata` (`sda32`) by **50 GB (`51200 MiB`)**, create partition `33` (`iosroot`), and reboot recovery so `/dev/block/sda33` appears.
3. Stream the raw `.cdr` directly over USB (**never** copy multi-GB images to `/tmp`):
   ```bash
   adb shell "dd of=/dev/block/sda33 bs=4M" < ios16-root.raw.cdr
   adb shell sync
   ```
   *(After booting iOS, expand the 12 GB HFS+ filesystem to full 50 GB using `d2s-growhfs`.)*
4. Pack `boot_d2s_xnu.img` using `d2s_v92_4gb.adt` and the full production cmdline:
   ```bash
   python3 tools/d2s_make_boot.py \
       --stock /path/to/stock_boot.img \
       --kernel /path/to/kernel.development.a5xelte \
       --adt d2s_v92_4gb.adt \
       --dtb tools/d2s_merged.dtb \
       --out boot_d2s_xnu.img
   ```
   Flash `boot_d2s_xnu.img` via recovery or fastboot:
   ```bash
   adb push boot_d2s_xnu.img /tmp/boot_d2s_xnu.img
   adb shell "dd if=/tmp/boot_d2s_xnu.img of=/dev/block/platform/13d60000.ufs/by-name/boot bs=4096 && sync"
   adb reboot
   ```

---

## 7. Verification & Troubleshooting

| Symptom | Most Likely Cause | Fix |
| --- | --- | --- |
| Panic: `decmpfs_fetch_uncompressed_data err 5` / `launchd errno 8` | Copied files without HFS+ xattrs, flashed `.sparseimage` without `-format UDTO`, or `/tmp` overflow | Re-stage with `stage_d2s_iosroot.sh`, convert via `hdiutil convert ... -format UDTO`, stream with `< ios16-root.raw.cdr` |
| Brightness works, no GPU / Wi-Fi / BT / Audio | Kernel built without `xnu/d2s/` overlay, wrong ADT (`d2s.adt` instead of `d2s_v92_4gb.adt`), or missing userspace/vendor files on `sda33` | Rebuild XNU from latest `d2s-bringup` CI, pack with `d2s_v92_4gb.adt`, run `tools/d2s_fix_all.sh` |
| `Settings -> Wi-Fi` hangs or shows blank row | Missing `/d2s-wifi/{fw.bin,nvram.txt,clm.blob}`, missing `/usr/local/bin/d2s-commcenter`, or unpatched `launchd.plist` | Re-run `./tools/d2s_fix_all.sh --root ... --bundle ... --pull-vendor` |
| No Audio in iOS | Older kernel without `D2SAudio.h` or missing `/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver` | Verify `ls -l /dev/hakios-audio` on device and `HakiosAudio.driver` in `--check-only` |
| Sensor Hub shows `0` frames | Missing `/d2s-ssp/bcm_sensorhub_a1.bin` or missing `d2s_shub=6` in cmdline | Extract with `tools/mk_d2s_ssp_fw.py` (`d2s_fix_all.sh` does this automatically) |

---

## 8. For Maintainers: Building a Clean `d2s-userspace-bundle.tar.gz`

To generate a redistributable bundle for GitHub Releases **without** leaking personal keys, Wi-Fi configs, `.bak` files, or Apple/Samsung files:

```bash
chmod +x tools/d2s_pack_userspace.sh
./tools/d2s_pack_userspace.sh --out d2s-userspace-bundle.tar.gz
```

The script automatically strips `._*`, `.DS_Store`, and `*.bak`, checks `libd2s-eagl.dylib` hash prefix compatibility (`a3b176cc`), aborts if any key/credential filename is detected, and prints the archive listing + SHA-256 checksum.
