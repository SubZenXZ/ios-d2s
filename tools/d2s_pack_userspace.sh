#!/bin/bash
# Package clean, redistributable d2s userspace GPU/Metal/Audio/Wi-Fi/BT/SSH
# binaries into a root-relative tarball (zero Apple files, Samsung vendor
# firmware blobs, SSH keys, or Wi-Fi credentials).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PARENT_DIR="$(cd "$REPO_ROOT/.." && pwd)"

MESA_OUT="${PARENT_DIR}/d2s-mesa-work/out"
METAL_OUT="${PARENT_DIR}/d2s-mesa-work/out-metal"
SSH_OUT="${PARENT_DIR}/d2s-ssh-work/out"
OUT_TAR="${REPO_ROOT}/d2s-userspace-bundle.tar.gz"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]
  --mesa-out DIR    Directory with libd2s-eagl.dylib, libOSMesa.8.dylib, libdrm.2.dylib, HakiosAudio.driver
                    (default: $MESA_OUT)
  --metal-out DIR   Directory with D2SMetalv1.bundle, libhakiosmetal.dylib, libhakiosair.dylib, libd2s-springboard.dylib
                    (default: $METAL_OUT)
  --ssh-out DIR     Directory with d2s-commcenter, BlueTool, dropbear, dash, libd2s-sshd.dylib, etc.
                    (default: $SSH_OUT)
  --out FILE        Output tarball path (default: $OUT_TAR)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mesa-out) MESA_OUT="$2"; shift 2 ;;
        --metal-out) METAL_OUT="$2"; shift 2 ;;
        --ssh-out) SSH_OUT="$2"; shift 2 ;;
        --out) OUT_TAR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

copy_req() {
    local src="$1" dst="$2" mode="$3"
    [[ -f "$src" ]] || { echo "ERROR: Missing required binary: $src" >&2; exit 1; }
    mkdir -p "$(dirname "$dst")"
    cp -f "$src" "$dst"
    chmod "$mode" "$dst"
}

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

# 1. Metal plugin bundle & core shims
copy_req "$METAL_OUT/D2SMetalv1.bundle/D2SMetalv1" "$STAGE/System/Library/Extensions/D2SMetalv1.bundle/D2SMetalv1" 0755
copy_req "$METAL_OUT/D2SMetalv1.bundle/Info.plist" "$STAGE/System/Library/Extensions/D2SMetalv1.bundle/Info.plist" 0644
if [[ -d "$METAL_OUT/D2SMetalv1.bundle/_CodeSignature" ]]; then
    mkdir -p "$STAGE/System/Library/Extensions/D2SMetalv1.bundle/_CodeSignature"
    cp -R "$METAL_OUT/D2SMetalv1.bundle/_CodeSignature/." "$STAGE/System/Library/Extensions/D2SMetalv1.bundle/_CodeSignature/"
fi

copy_req "$METAL_OUT/libhakiosmetal.dylib" "$STAGE/usr/local/lib/d2s-metal/libhakiosmetal.dylib" 0755
copy_req "$METAL_OUT/libhakiosair.dylib" "$STAGE/usr/local/lib/d2s-metal/libhakiosair.dylib" 0755
copy_req "$METAL_OUT/libd2s-springboard.dylib" "$STAGE/usr/local/lib/d2s-metal/libd2s-springboard.dylib" 0755

# 2. CoreAudio HAL driver
copy_req "$MESA_OUT/HakiosAudio.driver/HakiosAudio" "$STAGE/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver/HakiosAudio" 0755
copy_req "$MESA_OUT/HakiosAudio.driver/Info.plist" "$STAGE/Library/Audio/Plug-Ins/HAL/HakiosAudio.driver/Info.plist" 0644

# 3. EAGL + Mesa Panfrost + DRM libraries
EAGL_SRC="$MESA_OUT/libd2s-eagl.dylib"
[[ -f "$EAGL_SRC" ]] || { echo "ERROR: Missing $EAGL_SRC" >&2; exit 1; }
EAGL_HASH8="$(shasum -a 256 "$EAGL_SRC" | awk '{print substr($1,1,8)}')"
if [[ "$EAGL_HASH8" != "a3b176cc" ]]; then
    echo "[!] Warning: libd2s-eagl.dylib sha256 prefix is $EAGL_HASH8 (expected a3b176cc for default cmdline)" >&2
fi
copy_req "$EAGL_SRC" "$STAGE/usr/lib/libd2s-eagl-a3b176cc.dylib" 0755
copy_req "$MESA_OUT/libOSMesa.8.dylib" "$STAGE/usr/lib/libOSMesa.8.dylib" 0755
copy_req "$MESA_OUT/libdrm.2.dylib" "$STAGE/usr/lib/libdrm.2.dylib" 0755

# 4. SSH hook, BlueTool, and CLI tools
copy_req "$SSH_OUT/libd2s-sshd.dylib" "$STAGE/usr/local/lib/d2s-ssh/libd2s-sshd.dylib" 0755
copy_req "$SSH_OUT/BlueTool" "$STAGE/usr/sbin/BlueTool" 0755
for bin in d2s-commcenter d2s-sysctl d2s-growhfs d2s-readlog d2s-util dropbear dash; do
    copy_req "$SSH_OUT/$bin" "$STAGE/usr/local/bin/$bin" 0755
done

# Strip any extended attributes/resource forks/AppleDouble junk from staging
find "$STAGE" -name "*.bak" -o -name "._*" -o -name ".DS_Store" -delete

mkdir -p "$(dirname "$OUT_TAR")"
COPYFILE_DISABLE=1 tar -C "$STAGE" -czf "$OUT_TAR" .

# Safety audit: reject secrets, credentials, keys, or backup files
LISTING="$(tar -tzf "$OUT_TAR")"
if echo "$LISTING" | grep -Eqi 'ed25519|\.key$|wifi\.conf|last_join\.bin|\.bak$'; then
    echo "ERROR: Security check failed! Archive contains forbidden file names:" >&2
    echo "$LISTING" | grep -Eqi 'ed25519|\.key$|wifi\.conf|last_join\.bin|\.bak$' >&2
    rm -f "$OUT_TAR"
    exit 1
fi

echo "[+] Packaged clean bundle: $OUT_TAR"
echo "$LISTING"
shasum -a 256 "$OUT_TAR"
