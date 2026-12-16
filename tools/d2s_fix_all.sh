#!/bin/bash
# All-in-one installer/verifier for d2s (Galaxy Note 10+) iosroot:
# Installs redistributable GPU/Metal/Audio/Wi-Fi/BT/SSH userspace binaries,
# pulls/copies your own device's vendor firmware blobs, patches launchd.plist,
# configures SSH keys/dirs, and runs a complete readiness check.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

IOS_ROOT=""
BUNDLE_TAR=""
VENDOR_DIR=""
PULL_VENDOR=0
PATCH_LAUNCHD="auto"
SSH_PUBKEY=""
CHECK_ONLY=0

usage() {
    cat <<EOF
Usage: $(basename "$0") --root <MOUNTED_IOSROOT> [options]

Options:
  --root DIR            Path to mounted iOSRoot partition (e.g. /Volumes/iOSRoot) [required]
  --bundle FILE         Path to d2s-userspace-bundle.tar.gz (GPU, Audio, BlueTool, CommCenter, SSH)
  --pull-vendor         Pull Wi-Fi / BT / Sensor Hub blobs from your own Note 10+ in recovery via adb
  --vendor-dir DIR      Install Wi-Fi / BT / Sensor Hub blobs from a local folder instead of adb
  --patch-launchd       Patch <root>/System/Library/xpc/launchd.plist for com.d2s.commcenter (default: auto)
  --no-patch-launchd    Do not modify launchd.plist
  --ssh-pubkey FILE     Add your SSH public key to /private/var/root/.ssh/authorized_keys
  --check-only          Only verify installed files without modifying anything
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --root) IOS_ROOT="$2"; shift 2 ;;
        --bundle) BUNDLE_TAR="$2"; shift 2 ;;
        --vendor-dir) VENDOR_DIR="$2"; shift 2 ;;
        --pull-vendor) PULL_VENDOR=1; shift ;;
        --patch-launchd) PATCH_LAUNCHD="yes"; shift ;;
        --no-patch-launchd) PATCH_LAUNCHD="no"; shift ;;
        --ssh-pubkey) SSH_PUBKEY="$2"; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

[[ -n "$IOS_ROOT" ]] || { echo "ERROR: --root <DIR> is required." >&2; usage >&2; exit 1; }
[[ -d "$IOS_ROOT" ]] || { echo "ERROR: Root directory does not exist: $IOS_ROOT" >&2; exit 1; }

copy_first_match() {
    local dst="$1"; shift
    for cand in "$@"; do
        if [[ -n "$cand" && -f "$cand" ]]; then
            mkdir -p "$(dirname "$dst")"
            cp -f "$cand" "$dst"
            chmod 0644 "$dst"
            echo "[+] Installed $(basename "$cand") -> $dst"
            return 0
        fi
    done
    return 1
}

install_vendor_from_dir() {
    local dir="$1"
    mkdir -p "$IOS_ROOT/d2s-wifi" "$IOS_ROOT/d2s-ssp"

    copy_first_match "$IOS_ROOT/d2s-wifi/fw.bin" \
        "$dir/fw.bin" "$dir/bcmdhd_sta.bin_b1" "$dir/etc/wifi/bcmdhd_sta.bin_b1" \
        || echo "[!] Warning: Wi-Fi firmware (fw.bin / bcmdhd_sta.bin_b1) not found in $dir" >&2

    copy_first_match "$IOS_ROOT/d2s-wifi/clm.blob" \
        "$dir/clm.blob" "$dir/bcmdhd_clm.blob" "$dir/etc/wifi/bcmdhd_clm.blob" \
        || echo "[!] Warning: Wi-Fi CLM blob (clm.blob / bcmdhd_clm.blob) not found in $dir" >&2

    shopt -s nullglob
    local nvram_cands=(
        "$dir/nvram.txt"
        "$dir/nvram.txt_CS01_semco_b1"
        "$dir/nvram.txt_1rh_es43_b1"
        "$dir"/nvram.txt_*_b1
        "$dir"/nvram.txt_*
        "$dir/etc/wifi/nvram.txt_CS01_semco_b1"
        "$dir"/etc/wifi/nvram.txt_*_b1
    )
    local bt_cands=(
        "$dir/bt.hcd"
        "$dir/bcm4375B1_semco.hcd"
        "$dir/bcm4375B1_murata.hcd"
        "$dir/bcm4375B1_semco_sem.hcd"
        "$dir"/bcm4375B1*.hcd
        "$dir"/firmware/bcm4375B1*.hcd
        "$dir"/etc/bluetooth/bcm4375B1*.hcd
    )
    shopt -u nullglob

    if [[ ${#nvram_cands[@]} -gt 0 ]]; then
        copy_first_match "$IOS_ROOT/d2s-wifi/nvram.txt" "${nvram_cands[@]}" \
            || echo "[!] Warning: Wi-Fi nvram.txt not found in $dir" >&2
    else
        echo "[!] Warning: Wi-Fi nvram.txt not found in $dir" >&2
    fi

    if [[ ${#bt_cands[@]} -gt 0 ]]; then
        copy_first_match "$IOS_ROOT/d2s-wifi/bt.hcd" "${bt_cands[@]}" \
            || echo "[!] Warning: Bluetooth firmware (bt.hcd / bcm4375B1*.hcd) not found in $dir" >&2
    else
        echo "[!] Warning: Bluetooth firmware (bt.hcd / bcm4375B1*.hcd) not found in $dir" >&2
    fi

    if ! copy_first_match "$IOS_ROOT/d2s-ssp/bcm_sensorhub_a1.bin" \
            "$dir/bcm_sensorhub_a1.bin" "$dir/ssp_fw/bcm_sensorhub_a1.bin"; then
        local bbd_raw=""
        for cand in "$dir/bbd_patch.bin" "$dir/ssp_fw/bbd_patch.bin"; do
            [[ -f "$cand" ]] && bbd_raw="$cand" && break
        done
        if [[ -n "$bbd_raw" ]]; then
            echo "[*] Extracting bcm_sensorhub_a1.bin from $bbd_raw..."
            python3 "$SCRIPT_DIR/mk_d2s_ssp_fw.py" "$bbd_raw" "$IOS_ROOT/d2s-ssp/bcm_sensorhub_a1.bin"
        else
            echo "[!] Warning: Sensor Hub firmware (bcm_sensorhub_a1.bin / bbd_patch.bin) not found in $dir" >&2
        fi
    fi
}

pull_vendor_from_adb() {
    command -v adb >/dev/null 2>&1 || { echo "ERROR: adb not found in PATH" >&2; exit 1; }
    local TMP_V
    TMP_V="$(mktemp -d)"
    trap 'rm -rf "$TMP_V"' RETURN

    echo "[*] Checking device in OrangeFox/TWRP recovery via adb..."
    adb get-state >/dev/null
    adb shell 'mkdir -p /vendor && (mount /vendor 2>/dev/null || mount -o ro /dev/block/by-name/vendor /vendor 2>/dev/null || true)'

    local pulled=0
    for remote in \
        "/vendor/etc/wifi/bcmdhd_sta.bin_b1" \
        "/vendor/etc/wifi/bcmdhd_clm.blob" \
        "/vendor/etc/wifi/nvram.txt_CS01_semco_b1" \
        "/vendor/etc/wifi/nvram.txt_1rh_es43_b1" \
        "/vendor/firmware/bcm4375B1_semco.hcd" \
        "/vendor/firmware/bcm4375B1_murata.hcd" \
        "/vendor/firmware/bcm4375B1_semco_sem.hcd" \
        "/vendor/etc/bluetooth/bcm4375B1_semco.hcd" \
        "/vendor/firmware/ssp/bbd_patch.bin"
    do
        if adb shell "[ -f '$remote' ]" >/dev/null 2>&1; then
            adb pull "$remote" "$TMP_V/$(basename "$remote")" >/dev/null && pulled=$((pulled + 1))
        fi
    done

    # Fallback: pull first matching nvram.txt / bcm4375B1*.hcd if named differently
    if ! ls "$TMP_V"/nvram.txt* >/dev/null 2>&1; then
        local first_nvram
        first_nvram="$(adb shell 'ls /vendor/etc/wifi/nvram.txt* 2>/dev/null | head -n 1' | tr -d '\r')"
        [[ -n "$first_nvram" ]] && adb pull "$first_nvram" "$TMP_V/$(basename "$first_nvram")" >/dev/null && pulled=$((pulled + 1))
    fi
    if ! ls "$TMP_V"/bcm4375B1*.hcd >/dev/null 2>&1; then
        local first_hcd
        first_hcd="$(adb shell 'ls /vendor/firmware/bcm4375B1*.hcd /vendor/etc/bluetooth/bcm4375B1*.hcd 2>/dev/null | head -n 1' | tr -d '\r')"
        [[ -n "$first_hcd" ]] && adb pull "$first_hcd" "$TMP_V/$(basename "$first_hcd")" >/dev/null && pulled=$((pulled + 1))
    fi

    # Try /dev/bbd_patch if bbd_patch.bin wasn't on /vendor
    if [[ ! -f "$TMP_V/bbd_patch.bin" ]]; then
        if adb shell '[ -e /dev/bbd_patch ]' >/dev/null 2>&1; then
            echo "[*] Reading Sensor Hub firmware from /dev/bbd_patch..."
            adb shell 'cat /dev/bbd_patch' > "$TMP_V/bbd_patch.bin" 2>/dev/null || rm -f "$TMP_V/bbd_patch.bin"
        fi
    fi

    echo "[*] Pulled $pulled vendor blob file(s) from device."
    install_vendor_from_dir "$TMP_V"
}

if [[ "$CHECK_ONLY" -eq 0 ]]; then
    if [[ -n "$BUNDLE_TAR" ]]; then
        [[ -f "$BUNDLE_TAR" ]] || { echo "ERROR: Bundle not found: $BUNDLE_TAR" >&2; exit 1; }
        # Preserve original Apple BlueTool if present
        if [[ -f "$IOS_ROOT/usr/sbin/BlueTool" && ! -f "$IOS_ROOT/usr/sbin/BlueTool.orig" ]]; then
            cp -p "$IOS_ROOT/usr/sbin/BlueTool" "$IOS_ROOT/usr/sbin/BlueTool.orig"
            echo "[+] Backed up BlueTool -> BlueTool.orig"
        fi
        echo "[*] Extracting userspace bundle into $IOS_ROOT..."
        tar -xzf "$BUNDLE_TAR" -C "$IOS_ROOT"
    fi

    if [[ -n "$VENDOR_DIR" ]]; then
        install_vendor_from_dir "$VENDOR_DIR"
    fi

    if [[ "$PULL_VENDOR" -eq 1 ]]; then
        pull_vendor_from_adb
    fi

    # Set up Dropbear directories and symlinks if dropbear is installed
    if [[ -x "$IOS_ROOT/usr/local/bin/dropbear" ]]; then
        mkdir -p "$IOS_ROOT/private/etc/dropbear" "$IOS_ROOT/private/var/root/.ssh"
        chmod 0700 "$IOS_ROOT/private/etc/dropbear" "$IOS_ROOT/private/var/root/.ssh"
        ln -sf /usr/local/bin/dropbear "$IOS_ROOT/usr/local/bin/scp"
        ln -sf /usr/local/bin/dropbear "$IOS_ROOT/usr/local/bin/dropbearkey"
        if [[ -n "$SSH_PUBKEY" ]]; then
            [[ -f "$SSH_PUBKEY" ]] || { echo "ERROR: SSH pubkey not found: $SSH_PUBKEY" >&2; exit 1; }
            cp -f "$SSH_PUBKEY" "$IOS_ROOT/private/var/root/.ssh/authorized_keys"
            chmod 0600 "$IOS_ROOT/private/var/root/.ssh/authorized_keys"
            echo "[+] Installed SSH public key -> /private/var/root/.ssh/authorized_keys"
        fi
    fi

    # Patch launchd.plist for com.d2s.commcenter (Wi-Fi UI + CoreTelephony XPC)
    PLIST="$IOS_ROOT/System/Library/xpc/launchd.plist"
    if [[ "$PATCH_LAUNCHD" == "yes" ]] || [[ "$PATCH_LAUNCHD" == "auto" && -x "$IOS_ROOT/usr/local/bin/d2s-commcenter" ]]; then
        if [[ -f "$PLIST" ]]; then
            if [[ ! -f "$PLIST.orig" ]]; then
                cp -p "$PLIST" "$PLIST.orig"
                echo "[+] Backed up launchd.plist -> launchd.plist.orig"
            fi
            python3 "$REPO_ROOT/userspace/launchd_patch.py" "$PLIST" "$PLIST.tmp"
            mv -f "$PLIST.tmp" "$PLIST"
            chmod 0644 "$PLIST"
        else
            echo "[!] Warning: $PLIST not found; skipping launchd.plist patch" >&2
        fi
    fi
fi

# Verification checklist
echo ""
echo "=== d2s iosroot Verification Checklist ($IOS_ROOT) ==="
MISSING=0
check_path() {
    local label="$1" rel="$2" kind="${3:-f}"
    if [[ "$kind" == "d" && -d "$IOS_ROOT/$rel" ]] || [[ "$kind" == "f" && -f "$IOS_ROOT/$rel" ]]; then
        printf "  [OK]      %-28s %s\n" "$label" "/$rel"
    else
        printf "  [MISSING] %-28s %s\n" "$label" "/$rel"
        MISSING=$((MISSING + 1))
    fi
}

check_path "GPU Metal bundle"        "System/Library/Extensions/D2SMetalv1.bundle/D2SMetalv1"
check_path "GPU libhakiosmetal"      "usr/local/lib/d2s-metal/libhakiosmetal.dylib"
check_path "GPU libhakiosair"        "usr/local/lib/d2s-metal/libhakiosair.dylib"
check_path "UI SpringBoard shim"     "usr/local/lib/d2s-metal/libd2s-springboard.dylib"
check_path "GPU EAGL shim"           "usr/lib/libd2s-eagl-a3b176cc.dylib"
check_path "GPU OSMesa"              "usr/lib/libOSMesa.8.dylib"
check_path "GPU libdrm"              "usr/lib/libdrm.2.dylib"
check_path "Audio CoreAudio HAL"     "Library/Audio/Plug-Ins/HAL/HakiosAudio.driver/HakiosAudio"
check_path "Wi-Fi firmware"          "d2s-wifi/fw.bin"
check_path "Wi-Fi NVRAM"             "d2s-wifi/nvram.txt"
check_path "Wi-Fi CLM blob"          "d2s-wifi/clm.blob"
check_path "Wi-Fi CommCenter stub"   "usr/local/bin/d2s-commcenter"
check_path "Bluetooth firmware"      "d2s-wifi/bt.hcd"
check_path "Bluetooth BlueTool stub" "usr/sbin/BlueTool"
check_path "Sensor Hub firmware"     "d2s-ssp/bcm_sensorhub_a1.bin"
check_path "SSH dropbear"            "usr/local/bin/dropbear"
check_path "SSH dyld launcher"       "usr/local/lib/d2s-ssh/libd2s-sshd.dylib"

PLIST="$IOS_ROOT/System/Library/xpc/launchd.plist"
if [[ -f "$PLIST" ]]; then
    if python3 - "$PLIST" <<'PY' 2>/dev/null
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    d = plistlib.load(f)
sys.exit(0 if "/System/Library/LaunchDaemons/com.d2s.commcenter.plist" in d.get("LaunchDaemons", {}) else 1)
PY
    then
        printf "  [OK]      %-28s %s\n" "launchd CommCenter entry" "/System/Library/xpc/launchd.plist"
    else
        printf "  [MISSING] %-28s %s\n" "launchd CommCenter entry" "/System/Library/xpc/launchd.plist (unpatched)"
        MISSING=$((MISSING + 1))
    fi
else
    printf "  [MISSING] %-28s %s\n" "launchd.plist" "/System/Library/xpc/launchd.plist"
    MISSING=$((MISSING + 1))
fi

echo ""
if [[ "$MISSING" -eq 0 ]]; then
    echo "[+] All checked components are present."
else
    echo "[!] $MISSING component(s) missing. See messages above or D2S_FIX_ALL_GUIDE.md."
    exit 1
fi
