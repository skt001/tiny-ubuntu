#!/bin/sh
# SPDX-License-Identifier: MIT
# Mechanical verification of tiny-ubuntu.iso (built by build-iso.sh).
# Checks ISO/El Torito/GPT structure, byte equality of payloads
# against the source tiny-ubuntu.img ESP, FAT and initrd contents,
# and absence of credential-looking material in the added files.
# VM/firmware boot is NOT tested here (no qemu//dev/kvm on this
# host); that remains unverified -- see done.txt.
set -u

cd "$(dirname "$0")"
ROOT=$(pwd)
SRC=${TINY_SRC:-$HOME/tiny-ubuntu}
IMG=$SRC/usb/tiny-ubuntu.img
WORKDATA=$SRC/workdata
ISO=./tiny-ubuntu.iso
PASS_N=0; FAIL_N=0
ok()  { PASS_N=$((PASS_N+1)); printf 'PASS  %s\n' "$*"; }
bad() { FAIL_N=$((FAIL_N+1)); printf 'FAIL  %s\n' "$*"; }
info(){ printf 'INFO  %s\n' "$*"; }

# Tools are not committed (see tools/README.md): use local copies
# under ./tools when present, else the system apt packages.
XORRISO=
if [ -x ./tools/xorriso/bin/xorriso ]; then
    XORRISO=$ROOT/tools/xorriso/bin/xorriso
    export LD_LIBRARY_PATH="$ROOT/tools/xorriso/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
elif command -v xorriso >/dev/null 2>&1; then
    XORRISO=$(command -v xorriso)
fi
[ -n "$XORRISO" ] || { echo "FAIL  missing tool xorriso (sudo apt-get install xorriso mtools dosfstools cpio; see tools/README.md)"; exit 1; }
if [ -x ./tools/mtools/mtools ]; then
    export PATH="$ROOT/tools/mtools:$PATH"
fi
export MTOOLS_SKIP_CHECK=1
for t in mcopy mkfs.fat fsck.fat cpio; do
    command -v "$t" >/dev/null 2>&1 || { echo "FAIL  missing tool $t (sudo apt-get install xorriso mtools dosfstools cpio; see tools/README.md)"; exit 1; }
done
for t in sgdisk sha256sum file python3 unsquashfs zstd gzip strings; do
    command -v "$t" >/dev/null 2>&1 || { echo "FAIL  missing host tool $t"; exit 1; }
done
[ -f "$ISO" ] || { echo "FAIL  $ISO not found"; exit 1; }

mkdir -p "$WORKDATA/iso-work"
TMPD=$(mktemp -d "$WORKDATA/iso-work/verify-tmp.XXXXXX") || exit 1
trap 'rm -rf "$TMPD"' EXIT INT TERM
mkdir -p "$TMPD/iso" "$TMPD/fat" "$TMPD/src" "$TMPD/bootimgs" "$TMPD/initrd" "$TMPD/originitrd"

echo "== ISO file and checksum =="
info "size: $(stat -c %s "$ISO") bytes"
info "sha256: $(sha256sum "$ISO" | cut -d' ' -f1)"
if sha256sum -c "$ISO.sha256" >/dev/null 2>&1; then ok "sha256 sidecar matches"; else bad "sha256 sidecar missing/mismatched"; fi
if file "$ISO" | grep -q "ISO 9660 CD-ROM filesystem data.*'TINYUBUNTUISO'.*bootable"; then
    ok "file(1) reports bootable ISO 9660 with volid TINYUBUNTUISO"
else bad "file(1) ISO/volid/bootable check failed: $(file "$ISO")"; fi

echo "== El Torito (UEFI) =="
ET=$("$XORRISO" -indev "$ISO" -report_el_torito 2>/dev/null)
printf '%s\n' "$ET" | grep -E "El Torito (boot img|img path|catalog)" | sed 's/^/INFO  /'
ETLINE=$(printf '%s\n' "$ET" | awk '/El Torito boot img/ && $7 == "UEFI" {print $6, $12, $13; exit}')
ETNUM=$(printf '%s\n' "$ETLINE" | cut -d' ' -f1)
LDSIZ=$(printf '%s\n' "$ETLINE" | cut -d' ' -f2)
ETLBA=$(printf '%s\n' "$ETLINE" | cut -d' ' -f3)
if [ -n "$ETNUM" ]; then ok "UEFI-platform El Torito entry $ETNUM present"; else bad "no UEFI El Torito entry"; fi
case $(printf '%s\n' "$ET" | awk -v n="$ETNUM" '/El Torito img path/ && $6 == n {print $7; exit}') in
    /esp.img) ok "El Torito entry $ETNUM boots /esp.img" ;;
    *) bad "El Torito entry $ETNUM does not boot /esp.img" ;;
esac
if [ -n "$LDSIZ" ] && [ "$LDSIZ" -gt 0 ] && [ "$LDSIZ" -le 65535 ] 2>/dev/null; then
    ok "El Torito load size $LDSIZ sectors within 16-bit cap (65535)"
else bad "El Torito load size unexpected: '$LDSIZ'"; fi
if [ -n "$LDSIZ" ] && [ "$((LDSIZ * 512))" -eq 32505856 ]; then
    ok "load size equals esp.img size (31744 KiB)"
else bad "load size $LDSIZ x512 != esp.img size 32505856"; fi

echo "== GPT (protective MBR + EF00 over El Torito image) =="
SA=$("$XORRISO" -indev "$ISO" -report_system_area 2>/dev/null)
printf '%s\n' "$SA" | grep -E "Boot record|MBR partition.*0xee|GPT" | sed 's/^/INFO  /' | head -n 6
if printf '%s\n' "$SA" | grep -q "0xee"; then ok "protective MBR (0xee) present"; else bad "no protective MBR"; fi
if sgdisk -v "$ISO" >/dev/null 2>&1; then ok "sgdisk -v finds no GPT problems"; else bad "sgdisk -v reports GPT problems"; fi
GPTLINE=$(sgdisk -p "$ISO" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $0 ~ /EF00/ {print $2, $3; exit}')
GSTART=$(printf '%s\n' "$GPTLINE" | cut -d' ' -f1)
GEND=$(printf '%s\n' "$GPTLINE" | cut -d' ' -f2)
if [ -n "$GSTART" ]; then ok "GPT EF00 partition at sectors $GSTART-$GEND"; else bad "no GPT EF00 partition"; fi
if [ -n "$GSTART" ] && [ -n "$ETLBA" ] && [ "$GSTART" -eq $((ETLBA * 4)) ] \
   && [ -n "$LDSIZ" ] && [ $((GEND - GSTART + 1)) -eq "$LDSIZ" ]; then
    ok "GPT EF00 range matches El Torito image LBA/size exactly"
else bad "GPT EF00 range ($GSTART-$GEND) != El Torito LBA $ETLBA size $LDSIZ"; fi

echo "== ISO file tree =="
LISTING=$("$XORRISO" -indev "$ISO" -find / -type f 2>/dev/null | tr -d "'")
printf '%s\n' "$LISTING" | sed 's/^/INFO  /'
for p in /esp.img /live/filesystem.squashfs /boot/vmlinuz /boot/initrd.img \
         /boot/grub/grub.cfg /EFI/BOOT/BOOTX64.EFI /EFI/BOOT/grubx64.efi \
         /EFI/BOOT/mmx64.efi /EFI/ubuntu/grub.cfg /README-ISO.txt; do
    if printf '%s\n' "$LISTING" | grep -Fxq "$p"; then ok "ISO contains $p"; else bad "ISO missing $p"; fi
done
# fbx64.efi must stay out of the shim's directory: shim (loaded
# as BOOTX64.EFI) tries fbx64.efi first; fbx looks for the
# CSV-named \EFI\ubuntu\shimx64.efi (absent here) and resets
# the system, looping before GRUB runs. See build-iso.sh.
if printf '%s\n' "$LISTING" | grep -Fxq "/EFI/BOOT/fbx64.efi"; then
    bad "ISO contains /EFI/BOOT/fbx64.efi (shim fallback reset loop)"
else ok "ISO has no /EFI/BOOT/fbx64.efi (no shim->fbx reset loop)"; fi

echo "== extract payloads from ISO and compare bytes =="
"$XORRISO" -osirrox on -indev "$ISO" \
    -extract /esp.img "$TMPD/iso/esp.img" \
    -extract /live/filesystem.squashfs "$TMPD/iso/filesystem.squashfs" \
    -extract /boot/vmlinuz "$TMPD/iso/vmlinuz" \
    -extract /boot/initrd.img "$TMPD/iso/initrd.img" \
    -extract /boot/grub/grub.cfg "$TMPD/iso/grub.cfg" \
    -extract /EFI/BOOT/BOOTX64.EFI "$TMPD/iso/BOOTX64.EFI" \
    -extract /EFI/BOOT/grubx64.efi "$TMPD/iso/grubx64.efi" >/dev/null 2>&1
for f in esp.img filesystem.squashfs vmlinuz initrd.img grub.cfg BOOTX64.EFI grubx64.efi; do
    [ -s "$TMPD/iso/$f" ] && ok "extracted $f ($(stat -c %s "$TMPD/iso/$f") bytes)" || bad "extraction failed for $f"
done

"$XORRISO" -osirrox on -indev "$ISO" -extract_boot_images "$TMPD/bootimgs" >/dev/null 2>&1
ETHASH=$(sha256sum "$TMPD/iso/esp.img" 2>/dev/null | cut -d' ' -f1)
for img in "$TMPD"/bootimgs/eltorito_img*.img "$TMPD"/bootimgs/gpt_part*.img; do
    [ -f "$img" ] || continue
    if [ "$(sha256sum "$img" | cut -d' ' -f1)" = "$ETHASH" ]; then
        ok "$(basename "$img") bytes identical to /esp.img"
    else bad "$(basename "$img") differs from /esp.img"; fi
done

echo "== compare against source tiny-ubuntu.img ESP (independent extraction) =="
STARTSEC=$(sgdisk -p "$IMG" | awk '$1 == "1" && $2 ~ /^[0-9]+$/ {print $2; exit}')
OFFSET=$((STARTSEC * 512))
mcopy -o -i "$IMG@@$OFFSET" ::/boot/vmlinuz "$TMPD/src/vmlinuz"
mcopy -o -i "$IMG@@$OFFSET" ::/live/filesystem.squashfs "$TMPD/src/filesystem.squashfs"
mcopy -o -i "$IMG@@$OFFSET" ::/EFI/BOOT/BOOTX64.EFI "$TMPD/src/BOOTX64.EFI"
mcopy -o -i "$IMG@@$OFFSET" ::/EFI/BOOT/grubx64.efi "$TMPD/src/grubx64.efi"
mcopy -o -i "$IMG@@$OFFSET" ::/boot/initrd.img "$TMPD/src/initrd.img.orig"
for pair in "vmlinuz vmlinuz" "filesystem.squashfs filesystem.squashfs" \
            "BOOTX64.EFI BOOTX64.EFI" "grubx64.efi grubx64.efi"; do
    set -- $pair
    if cmp -s "$TMPD/iso/$1" "$TMPD/src/$2"; then
        ok "ISO $1 byte-identical to source ESP $2"
    else bad "ISO $1 differs from source ESP $2"; fi
done
if cmp -s "$TMPD/iso/grub.cfg" config/grub.cfg.iso; then
    ok "ISO /boot/grub/grub.cfg identical to config/grub.cfg.iso"
else bad "ISO grub.cfg differs from config/grub.cfg.iso"; fi

echo "== FAT esp.img =="
if file "$TMPD/iso/esp.img" | grep -q "FAT (16 bit)" && file "$TMPD/iso/esp.img" | grep -q "TINYUBUNTU"; then
    ok "esp.img is FAT16 with label TINYUBUNTU"
else bad "esp.img file type: $(file "$TMPD/iso/esp.img")"; fi
FSCKOUT=$(fsck.fat -n "$TMPD/iso/esp.img" 2>&1); FSCKRC=$?
printf '%s\n' "$FSCKOUT" | sed 's/^/INFO  /'
[ "$FSCKRC" -eq 0 ] && ok "fsck.fat clean" || bad "fsck.fat rc=$FSCKRC"
MDIROUT=$(mdir -i "$TMPD/iso/esp.img" ::/EFI/BOOT ::/boot 2>/dev/null)
printf '%s\n' "$MDIROUT" | grep -q "BOOTX64" && ok "FAT /EFI/BOOT contains BOOTX64.EFI" || bad "FAT BOOTX64.EFI missing"
printf '%s\n' "$MDIROUT" | grep -q "grubx64" && ok "FAT /EFI/BOOT contains grubx64.efi" || bad "FAT grubx64.efi missing"
printf '%s\n' "$MDIROUT" | grep -q "vmlinuz" && ok "FAT /boot contains vmlinuz" || bad "FAT vmlinuz missing"
printf '%s\n' "$MDIROUT" | grep -qi "fbx64" && bad "FAT /EFI/BOOT contains fbx64.efi (shim fallback reset loop)" || ok "FAT has no fbx64.efi (no shim->fbx reset loop)"
mcopy -o -i "$TMPD/iso/esp.img" ::/boot/vmlinuz "$TMPD/fat/vmlinuz"
mcopy -o -i "$TMPD/iso/esp.img" ::/boot/initrd.img "$TMPD/fat/initrd.img"
mcopy -o -i "$TMPD/iso/esp.img" ::/EFI/BOOT/grub.cfg "$TMPD/fat/grub.cfg"
cmp -s "$TMPD/fat/vmlinuz" "$TMPD/iso/vmlinuz" && ok "FAT vmlinuz == ISO9660 vmlinuz" || bad "FAT and ISO vmlinuz differ"
cmp -s "$TMPD/fat/initrd.img" "$TMPD/iso/initrd.img" && ok "FAT initrd.img == ISO9660 initrd.img" || bad "FAT and ISO initrd differ"
cmp -s "$TMPD/fat/grub.cfg" config/grub.cfg.iso && ok "FAT grub.cfg == config/grub.cfg.iso" || bad "FAT grub.cfg differs"

echo "== EFI binaries are PE32+ x86-64 (shim/GRUB as in source ESP) =="
python3 - "$TMPD/iso/BOOTX64.EFI" "$TMPD/iso/grubx64.efi" <<'PYEOF' \
    && ok "BOOTX64.EFI and grubx64.efi both MZ/PE32+ machine 0x8664" \
    || bad "PE header check failed"
import struct, sys
for path in sys.argv[1:]:
    d = open(path, "rb").read(4096)
    assert d[:2] == b"MZ", path
    peoff = struct.unpack_from("<I", d, 0x3C)[0]
    assert d[peoff:peoff+4] == b"PE\0\0", path
    machine = struct.unpack_from("<H", d, peoff+4)[0]
    assert machine == 0x8664, (path, hex(machine))
print("PE check done", len(sys.argv) - 1, "files")
PYEOF

echo "== initrd: CD-capable init, isofs.ko, original modules preserved =="
gzip -t "$TMPD/iso/initrd.img" 2>/dev/null && ok "initrd gzip intact" || bad "initrd gzip corrupt"
(cd "$TMPD/initrd" && gzip -dc "$TMPD/iso/initrd.img" | cpio -idmv >/dev/null 2>&1)
(cd "$TMPD/originitrd" && gzip -dc "$TMPD/src/initrd.img.orig" | cpio -idmv >/dev/null 2>&1)
cmp -s "$TMPD/initrd/init" config/initramfs-init.iso && ok "initrd /init == config/initramfs-init.iso" || bad "initrd /init differs"
"$TMPD/initrd/bin/busybox" sh -n "$TMPD/initrd/init" && ok "busybox sh -n passes on init" || bad "busybox sh -n failed"
grep -q "mount -t iso9660" "$TMPD/initrd/init" && ok "init mounts ISO9660 CD media" || bad "init has no iso9660 mount"
grep -q "/dev/sr" "$TMPD/initrd/init" && ok "init scans /dev/sr* CD devices" || bad "init has no CD scan"
grep -Fq "/dev/sr[0-9]" "$TMPD/initrd/init" && ok "init CD glob uses digit suffix (/dev/sr[0-9]* matches sr0)" || bad "init CD glob does not match digit-suffixed sr0"
grep -Fq "/dev/sr[a-z]" "$TMPD/initrd/init" && bad "init CD glob still uses [a-z] (never matches sr0)" || ok "init has no [a-z] CD glob"
grep -q "mount -t vfat" "$TMPD/initrd/init" && ok "init keeps GPT ESP vfat scan" || bad "init lost vfat scan"
grep -Fq "mkdir -p /proc /sys /dev" "$TMPD/initrd/init" && ok "init creates /proc /sys /dev mountpoints before mounting" || bad "init does not create proc/sys/dev mountpoints"
grep -Fq "mount -t squashfs -o loop,ro" "$TMPD/initrd/init" && ok "init loop-mounts squashfs with explicit -t squashfs" || bad "init loop mount lacks explicit -t squashfs"
[ -s "$TMPD/initrd/modules/isofs.ko" ] && ok "initrd bundles modules/isofs.ko" || bad "isofs.ko missing"
ISOVER=$(strings "$TMPD/initrd/modules/isofs.ko" | grep -m1 '^vermagic=')
OVER=$(strings "$TMPD/initrd/modules/overlay.ko" | grep -m1 '^vermagic=')
info "isofs vermagic: $ISOVER"
if [ -n "$ISOVER" ] && [ "$ISOVER" = "$OVER" ]; then ok "isofs.ko vermagic matches kernel modules (overlay.ko)"; else bad "vermagic mismatch"; fi
MODDIFF=0
for ko in "$TMPD/originitrd"/modules/*.ko; do
    b=$(basename "$ko")
    cmp -s "$ko" "$TMPD/initrd/modules/$b" || { bad "module $b differs from original initrd"; MODDIFF=1; }
done
[ "$MODDIFF" -eq 0 ] && ok "all original initrd modules byte-identical"
NKO=$(ls "$TMPD/initrd/modules"/*.ko | wc -l)
[ "$NKO" -eq 20 ] && ok "initrd has 20 modules (19 original + isofs)" || bad "module count $NKO != 20"
cmp -s "$TMPD/initrd/bin/busybox" "$TMPD/originitrd/bin/busybox" && ok "busybox binary unchanged" || bad "busybox differs"

echo "== kernel config supports ISO boot path =="
KVER=$(ls "$WORKDATA/rootfs/lib/modules")
KCFG=$WORKDATA/rootfs/boot/config-$KVER
for sym in CONFIG_BLK_DEV_SR=y CONFIG_ISO9660_FS=m CONFIG_BLK_DEV_LOOP=y \
           CONFIG_SQUASHFS=y CONFIG_OVERLAY_FS=m CONFIG_FAT_FS=y CONFIG_VFAT_FS=y; do
    grep -qx "$sym" "$KCFG" && ok "$sym" || bad "$sym missing in $KCFG"
done
grep -q "^kernel/fs/isofs/isofs.ko.zst:$" "$WORKDATA/rootfs/lib/modules/$KVER/modules.dep" \
    && ok "isofs.ko has no module dependencies" || bad "isofs.ko dependencies unexpected"

echo "== GRUB configuration =="
grep -q "linux /boot/vmlinuz" "$TMPD/iso/grub.cfg" && ok "grub.cfg loads /boot/vmlinuz" || bad "grub.cfg kernel line missing"
grep -q "initrd /boot/initrd.img" "$TMPD/iso/grub.cfg" && ok "grub.cfg loads /boot/initrd.img" || bad "grub.cfg initrd line missing"
grep -q "search --no-floppy --label TINYUBUNTUISO" "$TMPD/iso/grub.cfg" && ok "grub.cfg has ISO9660-label fallback entries" || bad "grub.cfg fallback missing"
grep -q "insmod iso9660" "$TMPD/iso/grub.cfg" && ok "grub.cfg loads iso9660 module" || bad "grub.cfg iso9660 insmod missing"
grep -q "chainloader /EFI/BOOT/BOOTX64.EFI" "$TMPD/iso/grub.cfg" && ok "grub.cfg has installed-disk chainloader entry" || bad "grub.cfg chainloader entry missing"
grep -q "installed disk, UEFI fallback" "$TMPD/iso/grub.cfg" && ok "grub.cfg has installed-disk menu entry" || bad "grub.cfg installed-disk menu entry missing"
grep -q "live USB, UEFI fallback" "$TMPD/iso/grub.cfg" && grep -q "search --no-floppy --label TINYUBUNTU" "$TMPD/iso/grub.cfg" && ok "grub.cfg has live-USB menu entry (TINYUBUNTU label)" || bad "grub.cfg live-USB menu entry missing"
grep -q "UEFI firmware settings" "$TMPD/iso/grub.cfg" && grep -qE "^[[:space:]]*fwsetup[[:space:]]*$" "$TMPD/iso/grub.cfg" && ok "grub.cfg has UEFI firmware settings entry (fwsetup)" || bad "grub.cfg UEFI firmware settings entry missing"
grep -qE "if search .*--label EFI " "$TMPD/iso/grub.cfg" && grep -qE "if search .*--label TINYUBUNTU " "$TMPD/iso/grub.cfg" && ok "grub.cfg media entries are label-probed (if search --label)" || bad "grub.cfg media entries are not label-probed"
grep -v "^[[:space:]]*#" "$TMPD/iso/grub.cfg" | grep -qE "(^|[[:space:]])--fs-label([[:space:]]|$)" && bad "grub.cfg uses --fs-label (unsupported by signed GRUB search; use --label)" || ok "grub.cfg has no --fs-label search (signed GRUB supports --label only)"

echo "== squashfs validity =="
if unsquashfs -stat "$TMPD/iso/filesystem.squashfs" 2>/dev/null | grep -q "valid SQUASHFS"; then
    ok "unsquashfs reads a valid squashfs superblock"
else bad "unsquashfs cannot read ISO squashfs"; fi
SQN=$(unsquashfs -lln "$TMPD/iso/filesystem.squashfs" 2>/dev/null | wc -l)
info "squashfs listing entries: $SQN"
[ "$SQN" -gt 30000 ] && ok "squashfs listing is complete (>30000 entries)" || bad "squashfs listing short: $SQN"

echo "== disk installer package sources (universe) =="
# Regression guard for the VirtualBox HDD-install failure: the
# installer debootstraps the target with debootstrap's default
# single component (main), so its in-chroot apt cannot find the
# universe desktop packages (openbox, lightdm, xterm, Xorg
# drivers). The installer inside this ISO's squashfs must pass
# --components containing at least main and universe. Non-comment
# logical lines only, so a comment mentioning universe cannot
# fake a pass (mirrors usb/verify.sh).
unsquashfs -cat "$TMPD/iso/filesystem.squashfs" \
    usr/local/bin/tiny-install-to-disk > "$TMPD/tiny-install-to-disk" 2>/dev/null
python3 - "$TMPD/tiny-install-to-disk" <<'PYEOF' \
    && ok "disk installer debootstrap --components includes main and universe" \
    || bad "disk installer debootstrap lacks universe in --components (universe packages unfetchable on target)"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
joined = []
buf = ""
for l in lines:
    buf = (buf + " " + l.strip()) if buf else l.strip()
    if buf.rstrip().endswith("\\"):
        buf = buf.rstrip()[:-1]
        continue
    joined.append(buf)
    buf = ""
if buf:
    joined.append(buf)
cmds = [l for l in joined if re.search(r"(^|\s)debootstrap\s", l)]
if not cmds:
    sys.exit(1)
for l in cmds:
    m = re.search(r"--components=([A-Za-z0-9_,-]+)", l) \
        or re.search(r"--components\s+([A-Za-z0-9_,-]+)", l)
    if not m or not {"main", "universe"} <= set(m.group(1).split(",")):
        sys.exit(1)
sys.exit(0)
PYEOF

echo "== disk installer target user / unmount / boot entry =="
# Same installer regressions as usb/verify.sh, checked on the copy
# inside this ISO: optional target user (default live) validated
# before sgdisk with no hardcoded live account creation or
# autologin, recursive final unmount of the rbind-mounted /dev
# and /sys, and an explicit initramfs plus root=UUID= boot entry
# on the installed disk.
python3 - "$TMPD/tiny-install-to-disk" <<'PYEOF' \
    && ok "disk installer: target user validated before sgdisk, parameterised, no hardcoded live; recursive warn-not-fail tree unmount; initrd + root=UUID; initramfs-tools explicit + chroot PATH; live-media menu entries; wired DHCP NM config + network diagnostics + PATH written to target" \
    || bad "disk installer in ISO lacks target-user validation/parameterisation, recursive tree unmount, initrd/root=UUID, explicit initramfs-tools/PATH, live-media menu entries, or wired-DHCP/diagnostics/PATH target writes"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
text = "\n".join(lines)
val = text.find('validate_target_user "$TARGET_USER"')
sgdisk = text.find("sgdisk --zap-all")
if val < 0 or sgdisk < 0 or val > sgdisk:
    sys.exit(1)
if not re.search(r"TARGET_USER=.*:-live", text):
    sys.exit(1)
if not re.search(r'useradd\s+-m\s+-s\s+/bin/bash\s+"\$TARGET_USER"', text):
    sys.exit(1)
if "autologin-user=live" in text:
    sys.exit(1)
if "unmount_target_tree()" not in text or 'umount -R "$_mnt"' not in text:
    sys.exit(1)
if "umount -l" not in text or "mountpoint -q" not in text:
    sys.exit(1)
if "ERROR: could not unmount" in text:
    sys.exit(1)
_ucall = text.find('unmount_target_tree "$target"')
if _ucall < 0 or _ucall > text.find('echo "Done.'):
    sys.exit(1)
# Wired DHCP NM config written to the target (same setting as
# live: autoconnect ethernet, DHCP method=auto, no interface
# pinning), before the final unmount.
for needle in ("id=tiny-wired-dhcp",
               "uuid=303feb9d-ed30-4c8a-beda-ccd7ddc09738",
               "type=ethernet", "autoconnect=true",
               "except:type:ethernet",
               'chmod 0600 "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection"',
               'chmod 0700 "$target/etc/NetworkManager/system-connections"'):
    if needle not in text:
        sys.exit(1)
if text.count("method=auto") < 2:
    sys.exit(1)
if re.search(r"^\s*interface-name=", text, re.M):
    sys.exit(1)
if text.find("tiny-wired-dhcp.nmconnection") > _ucall:
    sys.exit(1)
# PATH entry points written to the target.
for needle in ("etc/profile.d/00-tiny-path.sh", "tiny-ubuntu-path",
               'PATH="/usr/local/sbin:/usr/local/bin:'):
    if needle not in text:
        sys.exit(1)
if text.find("00-tiny-path.sh") > _ucall:
    sys.exit(1)
if "update-initramfs" not in text or "root=UUID=" not in text:
    sys.exit(1)
# Reported abort "update-initramfs: not found": initramfs-tools
# must be an explicit token of the apt-get install logical line
# installing the kernel (the kernel only Recommends it, and
# --no-install-recommends drops recommends), the chroot PATH
# must be set explicitly, and the fallback must be guarded.
joined = []
buf = ""
for l in lines:
    buf = (buf + " " + l.strip()) if buf else l.strip()
    if buf.rstrip().endswith("\\"):
        buf = buf.rstrip()[:-1]
        continue
    joined.append(buf)
    buf = ""
if buf:
    joined.append(buf)
kern = [l for l in joined if "apt-get install" in l and "linux-image-generic" in l]
if not kern or not any(re.search(r"(^|\s)initramfs-tools(\s|$)", l) for l in kern):
    sys.exit(1)
# Network diagnostics on the target: same explicit set as live.
_diag = ["iputils-ping", "iputils-tracepath", "iproute2", "bind9-dnsutils",
         "traceroute", "tcpdump", "net-tools", "ethtool", "curl", "wget"]
if not any(all(re.search(rf"(^|\s){re.escape(p)}(\s|$)", l) for p in _diag) for l in kern):
    sys.exit(1)
if "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" not in text:
    sys.exit(1)
if "command -v update-initramfs" not in text:
    sys.exit(1)
# Installed-side live-media menu entries (USB/CD/UEFI) with
# grub.d regeneration, and no firmware boot-order helper.
for needle in ("40_tiny-live-menu", "live USB, UEFI fallback",
               "live CD", "TINYUBUNTUISO", "UEFI firmware settings"):
    if needle not in text:
        sys.exit(1)
if re.search(r"(^|\s)efibootmgr(\s|$)", text):
    sys.exit(1)
# Label searches must use --label (signed GRUB has no
# --fs-label option; probes with it silently never match).
if "--fs-label" in text:
    sys.exit(1)
if "--label TINYUBUNTUISO" not in text:
    sys.exit(1)
sys.exit(0)
PYEOF

echo "== disk installer Tailscale / SSH on installed system =="
# Installed-side Tailscale + SSH, checked on the installer copy
# inside this ISO (mirrors usb/verify.sh): Tailscale must be
# installed on the target via the same official apt repository as
# live (suite probe with noble fallback, signed-by keyring,
# sources.list.d entry), enabled as tailscaled with its wants
# link verified, and any login state deleted; DISTRO must reach
# the chroot, the install must sit after grub-install and before
# the final unmount, and no non-echo line may run a login. SSH
# must write the key-only sshd drop-in to the target and keep
# ssh.socket enable + persistent host keys + sshd presence checks.
python3 - "$TMPD/tiny-install-to-disk" <<'PYEOF' \
    && ok "disk installer in ISO installs Tailscale on target via official apt repo (same as live), enables and verifies tailscaled, ships no login state" \
    || bad "disk installer in ISO does not install/enable Tailscale on target (installed system would have no tailscale command)"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
joined = []
buf = ""
for l in lines:
    buf = (buf + " " + l.strip()) if buf else l.strip()
    if buf.rstrip().endswith("\\"):
        buf = buf.rstrip()[:-1]
        continue
    joined.append(buf)
    buf = ""
if buf:
    joined.append(buf)
text = "\n".join(lines)
for needle in ("pkgs.tailscale.com/stable/ubuntu/dists/",
               "pkgs.tailscale.com/stable/ubuntu/$ts_suite.noarmor.gpg",
               "tailscale-archive-keyring.gpg",
               "/etc/apt/sources.list.d/tailscale.list",
               "signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg",
               "ts_suite=noble",
               "find /var/lib/tailscale -mindepth 1 -delete",
               "ERROR: systemctl enable did not create a wants link for tailscaled",
               "tailscaled.service",
               '[ -x "$target/usr/bin/tailscale" ]',
               '[ -x "$target/usr/sbin/tailscaled" ]',
               "ERROR: tailscale command missing on the installed system",
               "ERROR: tailscaled is not enabled on the installed system"):
    if needle not in text:
        sys.exit(1)
if 'DISTRO="$DISTRO"' not in text:
    sys.exit(1)
if not any("apt-get install" in l and re.search(r"(^|\s)tailscale(\s|$)", l) for l in joined):
    sys.exit(1)
if not any("systemctl" in l and "enable" in l and re.search(r"(^|\s)tailscaled(\s|$)", l) for l in lines):
    sys.exit(1)
_ti = text.find("apt-get install -y --no-install-recommends tailscale")
_uc = text.find('unmount_target_tree "$target"')
_gr = text.find("grub-install --target=x86_64-efi")
_oc = text.find("ERROR: tailscale command missing on the installed system")
_done = text.find('echo "Done.')
if _ti < 0 or _uc < 0 or _gr < 0 or _ti > _uc or _gr > _ti:
    sys.exit(1)
if _oc < 0 or _done < 0 or not (_ti < _oc < _done) or _oc > _uc:
    sys.exit(1)
for l in lines:
    if "echo" in l:
        continue
    if re.search(r"(^|\s)tailscale\s+up(\s|$)", l):
        sys.exit(1)
sys.exit(0)
PYEOF
# Execution proof for the chroot -c argument (mirrors
# usb/verify.sh): execute the exact chroot command line from the
# installer copy inside this ISO under /bin/sh with a stub chroot
# that dumps argv, and assert the -c script arrives as one
# argument containing the tailscale block. A single-quote
# character inside the inner script previously truncated the
# -c string (dash concatenation + word splitting), so the
# tailscale lines never ran in the target while every textual
# check passed and the install still printed Done.
python3 - "$TMPD/tiny-install-to-disk" "$TMPD" <<'PYEOF' \
    && ok "disk installer in ISO chroot -c argument (as executed by /bin/sh) contains the full tailscale block; no single-quote truncation" \
    || bad "disk installer in ISO chroot -c argument is truncated by an inner single quote (tailscale block would never run on the target)"
import re, subprocess, sys
try:
    lines = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
except OSError:
    sys.exit(1)
try:
    start = next(i for i, l in enumerate(lines) if 'chroot "$target" /bin/sh -eu -c ' in l)
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "'")
except StopIteration:
    sys.exit(1)
proof = sys.argv[2] + "/ts-chroot-proof.sh"
harness = ["#!/bin/sh", "set -eu", "target=/nonexistent-target",
           "dev=/dev/null; DISTRO=resolute; TARGET_USER=live; TARGET_PW=",
           'chroot() { i=0; for a in "$@"; do i=$((i+1)); printf "ARG%d-BEGIN\\n%s\\nARG%d-END\\n" "$i" "$a" "$i"; done; }']
harness += lines[start:end + 1]
harness.append("echo OUTER-CONTINUED-AFTER-CHROOT")
open(proof, "w").write("\n".join(harness) + "\n")
proc = subprocess.run(["/bin/sh", proof], cwd=sys.argv[2], capture_output=True, text=True, timeout=30)
if proc.returncode != 0 or "OUTER-CONTINUED-AFTER-CHROOT" not in proc.stdout:
    sys.exit(1)
args = re.findall(r"ARG\d+-BEGIN\n(.*?)\nARG\d+-END\n", proc.stdout, re.S)
if len(args) != 5:
    sys.exit(1)
script = args[4]
for needle in ("apt-get install -y --no-install-recommends tailscale",
               "systemctl --root=/ enable tailscaled",
               "wants link for tailscaled",
               "wants link for ssh.socket",
               "does not resolve to lightdm",
               "grub-install --target=x86_64-efi"):
    if needle not in script:
        sys.exit(1)
sys.exit(0)
PYEOF
python3 - "$TMPD/tiny-install-to-disk" <<'PYEOF' \
    && ok "disk installer in ISO writes key-only sshd config to target and verifies sshd, persistent host keys and ssh.socket enable" \
    || bad "disk installer in ISO lacks target key-only sshd config, host-key/sshd presence check, or ssh.socket enable"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
text = "\n".join(lines)
for needle in ('"$target/etc/ssh/sshd_config.d/10-tiny.conf"',
               "PasswordAuthentication no",
               "KbdInteractiveAuthentication no",
               "PubkeyAuthentication yes",
               "PermitRootLogin no",
               "ssh-keygen -A",
               "ssh_host_",
               'usr/sbin/sshd"',
               "ssh.socket"):
    if needle not in text:
        sys.exit(1)
if not any("systemctl" in l and "enable" in l and "ssh.socket" in l for l in lines):
    sys.exit(1)
_cfg = text.find("sshd_config.d/10-tiny.conf")
_uc = text.find('unmount_target_tree "$target"')
if _cfg < 0 or _uc < 0 or _cfg > _uc:
    sys.exit(1)
sys.exit(0)
PYEOF

echo "== wired DHCP defaults in squashfs =="
# Regression guard for the VirtualBox report (link DOWN, no DHCP,
# no route, empty resolv.conf): the squashfs must shadow Ubuntu's
# globally-unmanaged snippet so Ethernet is managed, and ship an
# autoconnect ethernet DHCP connection with no interface-name
# pinning. Listing lines carry mode/owner like verify.sh's own_is.
SQLIST="$TMPD/squashfs-listing.txt"
unsquashfs -lln "$TMPD/iso/filesystem.squashfs" > "$SQLIST" 2>/dev/null
grep -Eq '^-rw------- 0/0 .*squashfs-root/etc/NetworkManager/system-connections/tiny-wired-dhcp\.nmconnection$' "$SQLIST" \
    && ok "tiny-wired-dhcp.nmconnection present (0600 root:root)" \
    || bad "tiny-wired-dhcp.nmconnection missing or wrong mode/owner"
grep -Eq '^drwx------ 0/0 .*squashfs-root/etc/NetworkManager/system-connections$' "$SQLIST" \
    && ok "NM system-connections directory present (0700 root:root)" \
    || bad "NM system-connections directory missing or wrong mode/owner"
grep -Eq '^-rw-r--r-- 0/0 .*squashfs-root/etc/NetworkManager/conf\.d/10-globally-managed-devices\.conf$' "$SQLIST" \
    && ok "NM globally-managed-devices override present (0644 root:root)" \
    || bad "NM globally-managed-devices override missing or wrong mode/owner"
if unsquashfs -cat "$TMPD/iso/filesystem.squashfs" etc/NetworkManager/conf.d/10-globally-managed-devices.conf 2>/dev/null \
    | grep -Eq '^unmanaged-devices=\*,except:type:ethernet'; then
    ok "NM conf.d shadow excepts ethernet from unmanaged-devices"
else bad "NM conf.d shadow does not except ethernet"; fi
if unsquashfs -cat "$TMPD/iso/filesystem.squashfs" etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection 2>/dev/null \
    | grep -q '^type=ethernet$'; then
    ok "tiny-wired-dhcp is ethernet"
else bad "tiny-wired-dhcp is not ethernet"; fi
if unsquashfs -cat "$TMPD/iso/filesystem.squashfs" etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection 2>/dev/null \
    | grep -q '^interface-name='; then
    bad "tiny-wired-dhcp pins an interface-name"
else ok "tiny-wired-dhcp pins no interface-name"; fi
# Network diagnostics + PATH snippet in the squashfs: ping must
# exist (iputils-ping was absent in earlier images), with dig,
# ip and tcpdump alongside, and the tiny PATH profile.d snippet
# must ship so /usr/local/bin helpers resolve by bare name.
for _p in usr/bin/ping usr/bin/dig usr/bin/ip usr/bin/tcpdump; do
    grep -Eq "squashfs-root/${_p}( -> .*)?\$" "$SQLIST" \
        && ok "network diagnostic present in squashfs: $_p" \
        || bad "network diagnostic missing in squashfs: $_p"
done
grep -Eq '^-rw-r--r-- 0/0 .*squashfs-root/etc/profile\.d/00-tiny-path\.sh$' "$SQLIST" \
    && ok "tiny PATH profile.d snippet present (0644 root:root)" \
    || bad "tiny PATH profile.d snippet missing or wrong mode/owner"
if unsquashfs -cat "$TMPD/iso/filesystem.squashfs" etc/profile.d/00-tiny-path.sh 2>/dev/null \
    | grep -q '/usr/local/bin'; then
    ok "PATH snippet in squashfs puts /usr/local/bin on PATH"
else bad "PATH snippet in squashfs lacks /usr/local/bin"; fi
if unsquashfs -cat "$TMPD/iso/filesystem.squashfs" etc/bash.bashrc 2>/dev/null \
    | grep -q 'tiny-ubuntu-path'; then
    ok "bash.bashrc PATH snippet present in squashfs"
else bad "bash.bashrc PATH snippet missing in squashfs"; fi

echo "== secret / credential scan =="
# Added/modified text files only (this script contains the scan
# patterns themselves, so it is excluded). Public CA certificates
# under etc/ssl/certs in the stock squashfs are not secrets and
# are not matched by the filename patterns below.
if grep -R -I -n -E "BEGIN [A-Z ]*PRIVATE KEY|BEGIN OPENSSH|aws_secret_access_key|api[_-]?key[[:space:]]*=|password[[:space:]]*=" \
        config build-iso.sh config/README-ISO.txt tiny-ubuntu.iso.sha256 2>/dev/null; then
    bad "credential-like pattern found in added text files"
else ok "no credential-like patterns in added text files"; fi
if printf '%s\n' "$LISTING" | grep -E "id_rsa|id_ed25519|ssh_host_[^/]*_key|authorized_keys|/\.ssh/"; then
    bad "credential-like filename in ISO tree"
else ok "no credential-like filenames in ISO tree"; fi
SQSUSP=$(unsquashfs -lln "$TMPD/iso/filesystem.squashfs" 2>/dev/null \
    | grep -E "ssh_host_[A-Za-z0-9_]*_key( |$)|authorized_keys$|/id_rsa( |$)|/id_ed25519( |$)|/\.ssh/" || true)
if [ -n "$SQSUSP" ]; then
    printf '%s\n' "$SQSUSP" | sed 's/^/INFO  /'
    bad "credential-like path inside squashfs"
else ok "no ssh host keys / authorized_keys / .ssh paths inside squashfs"; fi

echo "== source tree untouched (read-only) =="
if [ "$(sha256sum "$IMG" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$IMG.sha256")" ]; then
    ok "source tiny-ubuntu.img sha256 still matches its sidecar"
else bad "source tiny-ubuntu.img sha256 changed!"; fi
info "source mtime: $(stat -c %y "$IMG")"

echo "== VM / firmware boot =="
# This script itself never boots a VM. Boot verification is
# separate: ./boot-test-iso.py (QEMU + OVMF). On the build
# host for this issue it was run with a copied qemu-system-
# x86_64 + OVMF under TCG (no /dev/kvm): the broken ISO
# reset-looped in BdsDxe, the fixed ISO boots to the live
# desktop. VirtualBox itself was not run (see done.txt).
if command -v qemu-system-x86_64 >/dev/null 2>&1; then
    info "qemu-system-x86_64 in PATH: run ./boot-test-iso.py to boot-test the ISO"
elif [ -x "$WORKDATA/qemu-diag/root/usr/bin/qemu-system-x86_64" ]; then
    info "copied qemu under workdata/qemu-diag/root: boot-test-iso.py can use it via QEMU_BIN"
else
    info "no qemu-system-x86_64 found: VM boot tested separately, see done.txt"
fi

echo "RESULT: $PASS_N passed, $FAIL_N failed"
[ "$FAIL_N" -eq 0 ]
