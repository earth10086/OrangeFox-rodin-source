#!/usr/bin/env bash
set -euo pipefail

DEVICE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ -n "${ORANGEFOX_TOP:-}" ]]; then
    TOP_DIR="$(cd -- "${ORANGEFOX_TOP}" && pwd -P)"
elif [[ -n "${RODIN_TOP_DIR:-}" ]]; then
    TOP_DIR="$(cd -- "${RODIN_TOP_DIR}" && pwd -P)"
elif [[ -f "${DEVICE_DIR}/../../../build/envsetup.sh" ]]; then
    TOP_DIR="$(cd -- "${DEVICE_DIR}/../../.." && pwd -P)"
elif [[ -f "${DEVICE_DIR}/../fox_14.1/build/envsetup.sh" ]]; then
    TOP_DIR="$(cd -- "${DEVICE_DIR}/../fox_14.1" && pwd -P)"
else
    echo "ERROR: OrangeFox 14.1 source tree not found." >&2
    echo "Place this repository at device/xiaomi/rodin inside the OrangeFox tree," >&2
    echo "keep it beside fox_14.1, or set ORANGEFOX_TOP." >&2
    exit 1
fi
PRODUCT_OUT="${1:-${OUT_DIR:-${TOP_DIR}/out}/target/product/rodin}"

AVB_MODE="${RODIN_AVB_MODE:-enabled}"

case "$AVB_MODE" in
    enabled)
        DEFAULT_OUTPUT="${PRODUCT_OUT}/OrangeFox-R12.0-NEESCHAL-rodin-HOS-AVB-ENABLED.img"
        ;;
    disabled)
        DEFAULT_OUTPUT="${PRODUCT_OUT}/OrangeFox-R12.0-NEESCHAL-rodin-HOS-AVB-DISABLED.img"
        ;;
    *)
        echo "unsupported RODIN_AVB_MODE: $AVB_MODE" >&2
        exit 1
        ;;
esac

OUTPUT_IMAGE="${2:-$DEFAULT_OUTPUT}"

PLATFORM="${DEVICE_DIR}/prebuilt/unified/vendor_ramdisk00"
PLATFORM_SHA="c83f0401f833383f174f2ad9153f3565367ea3e1b723c656ef2b48526f73d618"

DTB="${DEVICE_DIR}/prebuilt/dtb/mt6899-rodin.dtb"
DTB_SHA="80fccd0292996739ed0b194bcd8ac7ffe1513600cbdbd7a88d869be31bf70283"

DTB_TOOL="${DEVICE_DIR}/tools/make-recovery-host-dtb.py"
RECOVERY="${PRODUCT_OUT}/obj/PACKAGING/vendor_ramdisk_fragments_intermediates/recovery.cpio.lz4"

HOST_OUT="${PRODUCT_OUT%/target/product/rodin}/host/linux-x86"
LZ4="${HOST_OUT}/bin/lz4"
MKBOOTFS="${HOST_OUT}/bin/mkbootfs"
MKBOOTIMG="${HOST_OUT}/bin/mkbootimg"
AVBTOOL="${HOST_OUT}/bin/avbtool"

for f in \
    "$PLATFORM" "$DTB" "$DTB_TOOL" "$RECOVERY" \
    "$LZ4" "$MKBOOTFS" "$MKBOOTIMG" "$AVBTOOL"; do
    test -f "$f" || {
        echo "missing build input: $f" >&2
        exit 1
    }
done

command -v zstd >/dev/null || {
    echo "missing host command: zstd" >&2
    exit 1
}

check_hash() {
    local file="$1"
    local expected="$2"
    local actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    test "$actual" = "$expected" || {
        echo "hash mismatch: $file" >&2
        echo "expected: $expected" >&2
        echo "actual:   $actual" >&2
        exit 1
    }
}

check_hash "$PLATFORM" "$PLATFORM_SHA"
check_hash "$DTB" "$DTB_SHA"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rodin-unified-hos.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The prebuilt is Zstd-compressed for repository efficiency, but mkbootimg
# does not consume Zstd directly and would embed the .zst file verbatim.
# Decompress to a raw cpio, unpack, drop files that are not needed by the
# OrangeFox recovery fragment, then re-pack with mkbootfs and lz4 so the
# platform ramdisk fits inside the 64 MiB vendor_boot partition.
zstd -d -q -f \
    "$PLATFORM" \
    -o "$WORK/platform.cpio"

mkdir -p "$WORK/platform"
(
    cd "$WORK/platform"
    cpio -idm --quiet --no-absolute-filenames \
        < "$WORK/platform.cpio"
)

# Remove the stock recovery binary; OrangeFox lives in the recovery fragment.
if [ -f "$WORK/platform/system/bin/recovery" ]; then
    rm -f "$WORK/platform/system/bin/recovery"
fi

# A/B sideload is handled by OrangeFox, not the platform ramdisk.
if [ -f "$WORK/platform/system/bin/update_engine_sideload" ]; then
    rm -f "$WORK/platform/system/bin/update_engine_sideload"
fi

# The full Mediatek DRM/MML display stack is not required for recovery mode;
# OrangeFox renders via simplefb. Drop the main modules and their load entries
# to keep the lz4-compressed platform ramdisk under the partition limit.
for ko in \
    "$WORK/platform/lib/modules/mediatek-drm.ko" \
    "$WORK/platform/lib/modules/mtk-mml.ko" \
    "$WORK/platform/lib/modules/mtk-mml-mt6899.ko"; do
    if [ -f "$ko" ]; then
        rm -f "$ko"
    fi
done

MODULES_LOAD="$WORK/platform/lib/modules/modules.load.recovery"
if [ -f "$MODULES_LOAD" ]; then
    sed -E -i \
        '/^(mtk-mml\.ko|mtk-mml-mt6899\.ko|mediatek-drm\.ko)$/d' \
        "$MODULES_LOAD"
fi

if [ "$AVB_MODE" = disabled ]; then
    FSTAB="$WORK/platform/first_stage_ramdisk/fstab.mt6899"

    sed -E -i \
        's/,avb_keys=[^,[:space:]]+//g;
         s/,avb=[^,[:space:]]+//g;
         s/,avb,/,/g;
         s/,avb$//g;
         s/,avb / /g' \
        "$FSTAB"

    if grep -qE 'avb(=|,|$)|avb_keys=' "$FSTAB"; then
        echo "failed to disable AVB in first-stage fstab" >&2
        exit 1
    fi
fi

"$MKBOOTFS" "$WORK/platform" \
    > "$WORK/platform-repacked.cpio"

"$LZ4" -l -12 --favor-decSpeed -f \
    "$WORK/platform-repacked.cpio" \
    "$WORK/platform-repacked.cpio.lz4" >/dev/null

ACTIVE_PLATFORM="$WORK/platform-repacked.cpio.lz4"

"$LZ4" -d -f \
    "$RECOVERY" \
    "$WORK/recovery.cpio" >/dev/null

RECOVERY_MODULES="$(
    cpio -it --quiet < "$WORK/recovery.cpio" |
    awk '/^lib\/modules\/.*\.ko$/ {n++} END {print n+0}'
)"

test "$RECOVERY_MODULES" -le 7 || {
    echo "recovery fragment contains $RECOVERY_MODULES modules; expected <= 7" >&2
    exit 1
}

PLATFORM_SIZE="$(stat -c %s "$ACTIVE_PLATFORM")"
RECOVERY_SIZE="$(stat -c %s "$RECOVERY")"

python3 \
    "$DTB_TOOL" \
    "$DTB" \
    "$WORK/recovery-host.dtb"

"$MKBOOTIMG" \
    --dtb "$WORK/recovery-host.dtb" \
    --base 0x3fff8000 \
    --pagesize 4096 \
    --vendor_cmdline "bootopt=64S3,32N2,64N2 erofs.reserved_pages=64" \
    --header_version 4 \
    --kernel_offset 0x00008000 \
    --ramdisk_offset 0x26f08000 \
    --tags_offset 0x07c88000 \
    --dtb_offset 0x07c88000 \
    --vendor_ramdisk "$ACTIVE_PLATFORM" \
    --ramdisk_type RECOVERY \
    --ramdisk_name recovery \
    --vendor_ramdisk_fragment "$RECOVERY" \
    --vendor_boot "$WORK/vendor_boot.img"

VENDOR_BOOT_SIZE="$(stat -c %s "$WORK/vendor_boot.img")"
test "$VENDOR_BOOT_SIZE" -le 67108864 || {
    echo "generated vendor_boot image too large: $VENDOR_BOOT_SIZE (max 67108864)" >&2
    exit 1
}

FINGERPRINT="$(cat "${PRODUCT_OUT}/build_fingerprint.txt")"

"$AVBTOOL" add_hash_footer \
    --image "$WORK/vendor_boot.img" \
    --partition_size 67108864 \
    --partition_name vendor_boot \
    --prop "com.android.build.vendor_boot.fingerprint:${FINGERPRINT}"

mkdir -p "$(dirname "$OUTPUT_IMAGE")"
mv -f "$WORK/vendor_boot.img" "$OUTPUT_IMAGE"

sha256sum "$OUTPUT_IMAGE" > "${OUTPUT_IMAGE}.sha256"

cp -fp "$OUTPUT_IMAGE" "${PRODUCT_OUT}/vendor_boot.img"
cp -fp "$OUTPUT_IMAGE" "${PRODUCT_OUT}/OrangeFox-R12.0-Unofficial-rodin.img"

md5sum "${PRODUCT_OUT}/OrangeFox-R12.0-Unofficial-rodin.img" \
    > "${PRODUCT_OUT}/OrangeFox-R12.0-Unofficial-rodin.img.md5"

rm -f \
    "${PRODUCT_OUT}/OrangeFox-R12.0-Unofficial-rodin.zip" \
    "${PRODUCT_OUT}/OrangeFox-R12.0-Unofficial-rodin.zip.md5"

echo "===== UNIFIED HOS COMPLETE ====="
echo "AVB:          $AVB_MODE"
echo "PLATFORM:     $PLATFORM_SIZE bytes lz4"
echo "RECOVERY:     $RECOVERY_SIZE bytes LZ4"
echo "VENDOR_BOOT:  $VENDOR_BOOT_SIZE bytes"
echo "OUTPUT:       $OUTPUT_IMAGE"
cat "${OUTPUT_IMAGE}.sha256"
