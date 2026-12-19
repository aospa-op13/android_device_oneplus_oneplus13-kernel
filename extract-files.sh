
#!/bin/bash
#
# Copyright (C) 2023 Paranoid Android
#
# SPDX-License-Identifier: Apache-2.0
#

set -e

### Setup
DUMP=
MY_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC_ROOT="${MY_DIR}/../../.."
SRC_ROOT="$(realpath "${SRC_ROOT}")"
TMP_DIR="$(mktemp -d)"
EXTRACT_KERNEL=true

declare -a MODULE_FOLDERS=("vendor_ramdisk" "vendor_dlkm" "system_dlkm")

# Cleanup temporary files
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

while [ "${#}" -gt 0 ]; do
    case "${1}" in
        -n | --no-kernel)
            EXTRACT_KERNEL=false
            ;;
        *)
            DUMP="${1}"
            ;;
    esac
    shift
done

[ -f "${MY_DIR}/Module.symvers" ] || touch "${MY_DIR}/Module.symvers"
[ -f "${MY_DIR}/System.map" ] || touch "${MY_DIR}/System.map"

# Check dump directory
if [ -z "${DUMP}" ]; then
    echo "Please specify the dump!"
    exit 1
elif [ ! -d "${DUMP}" ]; then
    echo "Unable to find dump at ${DUMP}!"
    exit 1
fi

DUMP="$(realpath "${DUMP}")"

echo "Extracting files from ${DUMP}:"

### Image extraction helper
extract_img() {
    local IMG_SRC="$1"
    local DEST_DIR="$2"
    local RAW_IMG="${TMP_DIR}/$(basename "${IMG_SRC}").raw"

    mkdir -p "${DEST_DIR}"

    if [ ! -f "${IMG_SRC}" ]; then
        echo "ERROR: Image not found: ${IMG_SRC}"
        return 1
    fi

    # Convert Android sparse image if necessary
    if [ "$(xxd -p -l4 "${IMG_SRC}")" == "3aff26ed" ]; then
        echo "Converting sparse image: $(basename "${IMG_SRC}")"
        simg2img "${IMG_SRC}" "${RAW_IMG}"
    else
        RAW_IMG="${IMG_SRC}"
    fi

    # EROFS filesystem
    if [ "$(xxd -p -s1024 -l4 "${RAW_IMG}")" == "e2e1f5e0" ]; then
        echo "Extracting EROFS image: $(basename "${IMG_SRC}")"
        fsck.erofs --extract="${DEST_DIR}" "${RAW_IMG}"

    # ext4 filesystem
    else
        echo "Extracting ext4 image: $(basename "${IMG_SRC}")"
        debugfs -R "rdump / ${DEST_DIR}" "${RAW_IMG}" > /dev/null 2>&1
    fi
}

### Kernel
if ${EXTRACT_KERNEL}; then
    echo "Extracting boot image..."

    if [ ! -f "${DUMP}/boot.img" ]; then
        echo "ERROR: boot.img not found!"
        exit 1
    fi

    "${SRC_ROOT}/system/tools/mkbootimg/unpack_bootimg.py" \
        --boot_img "${DUMP}/boot.img" \
        --out "${TMP_DIR}/boot.out" > /dev/null

    if [ ! -f "${TMP_DIR}/boot.out/kernel" ]; then
        echo "ERROR: Kernel image not found in boot.img!"
        exit 1
    fi

    cp -f "${TMP_DIR}/boot.out/kernel" "${MY_DIR}/Image"
    echo "  - Image"
fi

### DTBS
echo "Extracting vendor_boot image..."

if [ ! -f "${DUMP}/vendor_boot.img" ]; then
    echo "ERROR: vendor_boot.img not found!"
    exit 1
fi

# Cleanup / Preparation
rm -rf "${MY_DIR}/dtbs"
mkdir -p "${MY_DIR}/dtbs"

"${SRC_ROOT}/system/tools/mkbootimg/unpack_bootimg.py" \
    --boot_img "${DUMP}/vendor_boot.img" \
    --out "${TMP_DIR}/vendor_boot.out" > /dev/null

# Download DTB extraction script
curl -fSL \
    "https://raw.githubusercontent.com/PabloCastellano/extract-dtb/master/extract_dtb/extract_dtb.py" \
    -o "${TMP_DIR}/extract_dtb.py"

# Extract DTBs
if [ -f "${TMP_DIR}/vendor_boot.out/dtb" ]; then
    python3 "${TMP_DIR}/extract_dtb.py" \
        "${TMP_DIR}/vendor_boot.out/dtb" \
        -o "${TMP_DIR}/dtbs" > /dev/null

    find "${TMP_DIR}/dtbs" -type f -name "*.dtb" \
        -exec cp -f {} "${MY_DIR}/dtbs/" \; \
        -exec printf "  - dtbs/" \; \
        -exec basename {} \;
else
    echo "WARNING: No DTB found in vendor_boot.img"
fi

# Copy DTBO
if [ -f "${DUMP}/dtbo.img" ]; then
    cp -f "${DUMP}/dtbo.img" "${MY_DIR}/dtbs/dtbo.img"
    echo "  - dtbs/dtbo.img"
else
    echo "WARNING: dtbo.img not found, skipping"
fi

### Modules

# Cleanup / Preparation
for MODULE_FOLDER in "${MODULE_FOLDERS[@]}"; do
    rm -rf "${MY_DIR}/${MODULE_FOLDER}"
    mkdir -p "${MY_DIR}/${MODULE_FOLDER}"
done

# Extract vendor ramdisk
extract_vendor_ramdisk() {
    local RAMDISK
    local RAMDISK_NAME
    local RAMDISK_OUT
    local RAMDISK_CPIO
    local INDEX=0

    mkdir -p "${TMP_DIR}/vendor_ramdisk"

    # Find all vendor ramdisk fragments
    while IFS= read -r RAMDISK; do
        [ -n "${RAMDISK}" ] || continue

        RAMDISK_NAME="$(basename "${RAMDISK}")"
        RAMDISK_OUT="${TMP_DIR}/vendor_ramdisk_${INDEX}"
        RAMDISK_CPIO="${TMP_DIR}/vendor_ramdisk_${INDEX}.cpio"

        mkdir -p "${RAMDISK_OUT}"

        echo "Extracting ${RAMDISK_NAME}..."

        # Detect LZ4-compressed ramdisk
        if xxd -p -l4 "${RAMDISK}" | grep -qi "^02214c18"; then
            lz4 -q -d "${RAMDISK}" "${RAMDISK_CPIO}"
        else
            cp "${RAMDISK}" "${RAMDISK_CPIO}"
        fi

        # Extract CPIO archive
        if file "${RAMDISK_CPIO}" | grep -qi "cpio"; then
            (cd "${RAMDISK_OUT}" && cpio -idm --no-absolute-filenames < "${RAMDISK_CPIO}")
        else
            7z x "${RAMDISK_CPIO}" -o"${RAMDISK_OUT}" > /dev/null
        fi

        # Merge extracted fragment into common directory
        cp -a "${RAMDISK_OUT}/." "${TMP_DIR}/vendor_ramdisk/"

        INDEX=$((INDEX + 1))

    done < <(
        find "${TMP_DIR}/vendor_boot.out" -maxdepth 1 -type f \
            -name 'vendor_ramdisk*' | sort
    )

    if [ "${INDEX}" -eq 0 ]; then
        echo "WARNING: No vendor ramdisk fragments found"
        return 1
    fi
}

# Extract vendor ramdisk modules
extract_vendor_ramdisk || true

# Copy / Extract module folders
for MODULE_FOLDER in "${MODULE_FOLDERS[@]}"; do
    MODULE_SRC="${DUMP}/${MODULE_FOLDER}"

    case "${MODULE_FOLDER}" in
        vendor_ramdisk)
            MODULE_SRC="${TMP_DIR}/vendor_ramdisk"
            ;;

        vendor_dlkm)
            if [ ! -d "${MODULE_SRC}" ] && [ -f "${DUMP}/vendor_dlkm.img" ]; then
                echo "Extracting vendor_dlkm.img..."
                MODULE_SRC="${TMP_DIR}/vendor_dlkm"
                extract_img "${DUMP}/vendor_dlkm.img" "${MODULE_SRC}"
            fi
            ;;

        system_dlkm)
            if [ ! -d "${MODULE_SRC}" ] && [ -f "${DUMP}/system_dlkm.img" ]; then
                echo "Extracting system_dlkm.img..."
                MODULE_SRC="${TMP_DIR}/system_dlkm"
                extract_img "${DUMP}/system_dlkm.img" "${MODULE_SRC}"
            fi
            ;;
    esac

    if [ ! -d "${MODULE_SRC}" ]; then
        echo "Skipping ${MODULE_FOLDER}: directory not found"
        continue
    fi

    # system_dlkm: preserve original directory structure
    if [ "${MODULE_FOLDER}" == "system_dlkm" ]; then
        for DIR in flatten lib; do
            if [ -d "${MODULE_SRC}/${DIR}" ]; then
                mkdir -p "${MY_DIR}/${MODULE_FOLDER}/${DIR}"

                cp -a "${MODULE_SRC}/${DIR}/." \
                    "${MY_DIR}/${MODULE_FOLDER}/${DIR}/"

                find "${MODULE_SRC}/${DIR}" -type f \
                    -exec sh -c '
                        ROOT="$1"
                        FOLDER="$2"
                        shift 2
                        for FILE do
                            printf "  - %s/%s\n" \
                                "$FOLDER" "${FILE#"$ROOT"/}"
                        done
                    ' sh "${MODULE_SRC}/${DIR}" "${MODULE_FOLDER}/${DIR}" {} +
            fi
        done

        continue
    fi

    # vendor_ramdisk / vendor_dlkm modules
    if [ -d "${MODULE_SRC}/lib/modules" ]; then
        find "${MODULE_SRC}/lib/modules" -type f \
            -exec cp -a {} "${MY_DIR}/${MODULE_FOLDER}/" \; \
            -exec printf "  - ${MODULE_FOLDER}/" \; \
            -exec basename {} \;
    else
        echo "WARNING: No lib/modules directory in ${MODULE_FOLDER}"
    fi
done

echo "Extraction completed successfully!"
