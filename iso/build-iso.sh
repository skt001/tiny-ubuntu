#!/bin/sh
# SPDX-License-Identifier: MIT
# Build a UEFI-bootable ISO from the finished tiny-ubuntu artifacts.
#
# Source (read-only, never written): $TINY_SRC (default
# ~/tiny-ubuntu): usb/tiny-ubuntu.img is the authoritative
# source of the kernel, initrd, EFI binaries and squashfs (all
# extracted from its ESP partition below); the kernel modules tree
# in workdata/rootfs supplies isofs.ko (CONFIG_ISO9660_FS=m)
# for the CD-capable initrd rebuilt here.
# Intermediate work goes to $WORKDATA/iso-work (not ./work).
#
# Output: ./tiny-ubuntu.iso (+ .sha256 sidecar) in this directory.
# Layout: El Torito UEFI FAT image /esp.img (shim, signed GRUB,
# kernel, CD-capable initrd) plus the same kernel/initrd and the
# squashfs on ISO9660 at /boot and /live; xorriso also exposes
# the El Torito image as a GPT EF00 partition (-efi-boot-part)
# so the ISO written to USB with dd boots via UEFI too.
set -eu

cd "$(dirname "$0")"
ROOT=$(pwd)
SRC=${TINY_SRC:-$HOME/tiny-ubuntu}
IMG=$SRC/usb/tiny-ubuntu.img
WORKDATA=$SRC/workdata
WORK=$WORKDATA/iso-work
SOURCES=$WORK/sources
ESP_TREE=$WORK/espiso-tree
ISO_ROOT=$WORK/iso-root
ESP_IMG=$WORK/esp.img
ESP_KIB=31744            # 31 MiB FAT image; El Torito load size
                         # 63488 sectors stays under the 65535 cap
VOLID=TINYUBUNTUISO

log() { printf '%s %s\n' "$(date -Is)" "$*"; }
die() { printf '%s ERROR: %s\n' "$(date -Is)" "$*" >&2; exit 1; }

[ -r "$IMG" ] || die "source image not readable: $IMG"
[ -r "$WORKDATA/rootfs/lib/modules" ] || die "kernel modules tree missing under $WORKDATA/rootfs/lib/modules"

# --- tools: binaries are NOT committed to the repository (see
# --- tools/README.md and NOTICE section 3). Resolution order:
# --- local copies under ./tools (gitignored) when present, else
# --- the system apt packages (xorriso, mtools, dosfstools, cpio).
# --- Local copies are bootstrapped from the read-only source
# --- tree under $WORKDATA when that tree has them extracted.
ensure_tools() {
    if [ ! -x ./tools/xorriso/bin/xorriso ] \
       && [ -x "$WORKDATA/scratch/tools/usr/bin/xorriso" ]; then
        log "copying xorriso toolset from source tree into ./tools (local only, not committed)"
        mkdir -p ./tools/xorriso/bin ./tools/xorriso/lib
        cp -a "$WORKDATA/scratch/tools/usr/bin/xorriso" \
              "$WORKDATA/scratch/tools/usr/bin/xorrisofs" ./tools/xorriso/bin/
        cp -a "$WORKDATA"/scratch/tools/usr/lib/x86_64-linux-gnu/libburn.so* \
              "$WORKDATA"/scratch/tools/usr/lib/x86_64-linux-gnu/libisoburn.so* \
              "$WORKDATA"/scratch/tools/usr/lib/x86_64-linux-gnu/libisofs.so* \
              ./tools/xorriso/lib/
    fi
    if [ ! -x ./tools/mtools/mtools ] \
       && [ -x "$WORKDATA/hosttools/usr/bin/mtools" ]; then
        log "copying mtools/mkfs.fat/cpio from source tree into ./tools (local only, not committed)"
        mkdir -p ./tools/mtools
        for b in mtools mformat mcopy mdir mtype mattrib cpio; do
            cp -a "$WORKDATA/hosttools/usr/bin/$b" ./tools/mtools/
        done
        cp -a "$WORKDATA/hosttools/usr/sbin/mkfs.fat" \
              "$WORKDATA/hosttools/usr/sbin/fsck.fat" ./tools/mtools/
    fi
}
ensure_tools

XORRISO=
if [ -x ./tools/xorriso/bin/xorriso ]; then
    XORRISO=$ROOT/tools/xorriso/bin/xorriso
    export LD_LIBRARY_PATH="$ROOT/tools/xorriso/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
elif command -v xorriso >/dev/null 2>&1; then
    XORRISO=$(command -v xorriso)
fi
[ -n "$XORRISO" ] || die "xorriso missing: sudo apt-get install xorriso (see tools/README.md)"
if [ -x ./tools/mtools/mtools ]; then
    export PATH="$ROOT/tools/mtools:$PATH"
fi
export MTOOLS_SKIP_CHECK=1
for c in sgdisk zstd gzip mcopy mkfs.fat fsck.fat cpio; do
    command -v "$c" >/dev/null 2>&1 \
        || die "required host tool missing from PATH: $c (sudo apt-get install xorriso mtools dosfstools cpio; see tools/README.md)"
done

# --- ESP partition offset in the source GPT image (sector 1).
STARTSEC=$(sgdisk -p "$IMG" | awk '$1 == "1" && $2 ~ /^[0-9]+$/ {print $2; exit}')
[ -n "$STARTSEC" ] || die "could not find partition 1 in $IMG"
OFFSET=$((STARTSEC * 512))
log "source ESP partition starts at sector $STARTSEC (byte offset $OFFSET)"

# --- extract authoritative files from the final image ESP.
mkdir -p "$SOURCES"
rm -rf "$SOURCES/EFI"
log "extracting EFI tree, kernel, initrd, squashfs from source image"
mcopy -o -s -i "$IMG@@$OFFSET" ::/EFI "$SOURCES/EFI"
mcopy -o -i "$IMG@@$OFFSET" ::/boot/vmlinuz "$SOURCES/vmlinuz"
mcopy -o -i "$IMG@@$OFFSET" ::/boot/initrd.img "$SOURCES/initrd.img.orig"
mcopy -o -i "$IMG@@$OFFSET" ::/live/filesystem.squashfs "$SOURCES/filesystem.squashfs"
for f in EFI/BOOT/BOOTX64.EFI EFI/BOOT/grubx64.efi vmlinuz initrd.img.orig filesystem.squashfs; do
    [ -s "$SOURCES/$f" ] || die "extraction produced no $f"
done

# --- rebuild initrd: original init + CD/ISO9660 media path
# --- (config/initramfs-init.iso) + isofs.ko (no dependencies).
STAGE=$WORK/initrd-stage
rm -rf "$STAGE"
mkdir -p "$STAGE"
log "unpacking original initrd, adding isofs.ko and CD-capable init"
(cd "$STAGE" && gzip -dc ../sources/initrd.img.orig | cpio -idmv >/dev/null 2>&1)
[ -f "$STAGE/init" ] || die "initrd unpack failed (no init)"
cp config/initramfs-init.iso "$STAGE/init"
chmod 755 "$STAGE/init"
sh -n "$STAGE/init" || die "modified init fails sh syntax check"
KVER=$(ls "$WORKDATA/rootfs/lib/modules")
ISOFS_ZST=$WORKDATA/rootfs/lib/modules/$KVER/kernel/fs/isofs/isofs.ko.zst
[ -r "$ISOFS_ZST" ] || die "isofs module not found: $ISOFS_ZST"
grep -q "^kernel/fs/isofs/isofs.ko.zst:$" \
    "$WORKDATA/rootfs/lib/modules/$KVER/modules.dep" \
    || die "isofs.ko dependency line unexpected in modules.dep"
zstd -dc "$ISOFS_ZST" > "$STAGE/modules/isofs.ko"
[ -s "$STAGE/modules/isofs.ko" ] || die "isofs.ko decompression empty"
(cd "$STAGE" && find . -print0 | cpio --null -o -H newc --owner root:root 2>/dev/null \
    | gzip -9n > ../sources/initrd.img)
[ -s "$SOURCES/initrd.img" ] || die "initrd repack empty"
log "new initrd: $(stat -c %s "$SOURCES/initrd.img") bytes"

# --- El Torito FAT image tree (EFI + boot; squashfs stays on ISO9660).
rm -rf "$ESP_TREE"
mkdir -p "$ESP_TREE/EFI/BOOT" "$ESP_TREE/EFI/ubuntu" "$ESP_TREE/boot/grub"
# fbx64.efi is deliberately NOT shipped next to the shim:
# when firmware loads the shim as BOOTX64.EFI, shim first
# tries the fallback loader fbx64.efi in the same directory.
# fbx is not a GRUB loader; it scans \EFI\<vendor>\BOOTX64.CSV
# for the CSV-named shimx64.efi (here \EFI\ubuntu\shimx64.efi,
# which this layout does not contain) and resets the system
# when it cannot find/boot it, looping firmware -> shim ->
# fbx -> reset before GRUB or the kernel ever run (observed
# in OVMF and VirtualBox). Without fbx64.efi shim loads
# grubx64.efi from its own directory directly.
for f in BOOTX64.EFI BOOTX64.CSV grubx64.efi mmx64.efi; do
    cp "$SOURCES/EFI/BOOT/$f" "$ESP_TREE/EFI/BOOT/$f"
done
cp config/grub.cfg.iso "$ESP_TREE/EFI/BOOT/grub.cfg"
cp config/grub.cfg.iso "$ESP_TREE/EFI/ubuntu/grub.cfg"
cp config/grub.cfg.iso "$ESP_TREE/boot/grub/grub.cfg"
cp "$SOURCES/vmlinuz" "$ESP_TREE/boot/vmlinuz"
cp "$SOURCES/initrd.img" "$ESP_TREE/boot/initrd.img"
NEED=$(du -sb "$ESP_TREE" | cut -f1)
[ "$NEED" -lt $((ESP_KIB * 1024 - 1048576)) ] \
    || die "EFI tree ($NEED bytes) does not fit ${ESP_KIB} KiB FAT image"
log "building ${ESP_KIB} KiB FAT El Torito image (content $NEED bytes)"
rm -f "$ESP_IMG"
# FAT16, not FAT32: a valid FAT32 needs >= 65525 clusters
# (over 32 MiB), but the El Torito 16-bit load-size field caps
# the boot image at 65535 sectors of 512 bytes. FAT16 is valid
# at this size and supported by UEFI firmware and GRUB.
mkfs.fat -C -F 16 -n TINYUBUNTU -S 512 "$ESP_IMG" "$ESP_KIB" >/dev/null
mcopy -s -i "$ESP_IMG" "$ESP_TREE"/* ::/
fsck.fat -n "$ESP_IMG" >/dev/null || die "fsck.fat failed on new esp.img"

# --- ISO9660 staging tree.
rm -rf "$ISO_ROOT"
mkdir -p "$ISO_ROOT/live" "$ISO_ROOT/boot/grub" \
         "$ISO_ROOT/EFI/BOOT" "$ISO_ROOT/EFI/ubuntu"
cp "$ESP_IMG" "$ISO_ROOT/esp.img"
ln -f "$SOURCES/filesystem.squashfs" "$ISO_ROOT/live/filesystem.squashfs" 2>/dev/null \
    || cp "$SOURCES/filesystem.squashfs" "$ISO_ROOT/live/filesystem.squashfs"
cp "$SOURCES/vmlinuz" "$ISO_ROOT/boot/vmlinuz"
cp "$SOURCES/initrd.img" "$ISO_ROOT/boot/initrd.img"
cp config/grub.cfg.iso "$ISO_ROOT/boot/grub/grub.cfg"
for f in BOOTX64.EFI BOOTX64.CSV grubx64.efi mmx64.efi; do
    cp "$SOURCES/EFI/BOOT/$f" "$ISO_ROOT/EFI/BOOT/$f"
done
cp config/grub.cfg.iso "$ISO_ROOT/EFI/BOOT/grub.cfg"
cp config/grub.cfg.iso "$ISO_ROOT/EFI/ubuntu/grub.cfg"
cp config/README-ISO.txt "$ISO_ROOT/README-ISO.txt"

# --- xorriso: UEFI El Torito on /esp.img plus GPT EF00 exposure.
log "writing tiny-ubuntu.iso with xorriso (El Torito UEFI, GPT ESP)"
rm -f tiny-ubuntu.iso
"$XORRISO" -as mkisofs -o tiny-ubuntu.iso -volid "$VOLID" \
    -R -J -iso-level 3 \
    -e esp.img -no-emul-boot -efi-boot-part --efi-boot-image \
    "$ISO_ROOT"
sha256sum tiny-ubuntu.iso > tiny-ubuntu.iso.sha256
log "done: tiny-ubuntu.iso $(stat -c %s tiny-ubuntu.iso) bytes sha256=$(cut -d' ' -f1 tiny-ubuntu.iso.sha256)"
