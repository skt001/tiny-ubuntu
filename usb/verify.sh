#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tiny Ubuntu image mechanical verification (no booting involved).
# Checks the raw USB image structure and the live rootfs contents:
# GPT layout, ESP/FAT contents, Secure Boot signatures on the EFI
# binaries (shim + GRUB), kernel/initrd/squashfs presence and
# consistency with config/, package manifest vs the in-image dpkg
# status, numeric squashfs ownership exceptions, SSH host-key
# generation ordering, and that no secrets ship in the image.
# A missing tool, a missing file or a failed extraction is a FAIL,
# never a silent pass: this script only passes when every check ran.
# Usage: ./verify.sh [tiny-ubuntu.img]   (default: tiny-ubuntu.img in
# the script's own directory, regardless of the caller's cwd)
set -u

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf 'PASS  %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
CALLER_PWD=$(pwd)

# Signer anchors are pinned constants in config/pe-verify.py and
# are never read from the environment. If the old override
# variables happen to be set in the caller's environment, say so
# loudly and drop them for child processes, so a stale CI setting
# can neither change the enforced anchors nor leave the reader
# believing verification used a different anchor than the pinned
# one. (pe-verify.py itself ignores the environment as well; this
# is belt-and-braces plus operator visibility.)
for _anchor_var in MS_UEFI_CA2011_SHA256 CANONICAL_LEAF_SHA256; do
    if [ -n "${!_anchor_var:-}" ]; then
        printf 'WARNING: %s is set in the environment but IGNORED (pinned anchors in config/pe-verify.py are enforced)\n' "$_anchor_var"
    fi
done
unset MS_UEFI_CA2011_SHA256 CANONICAL_LEAF_SHA256 _anchor_var

# Resolve the image argument against the caller's cwd first, then
# switch to the script directory so relative config/ and
# PACKAGES.txt lookups work from any cwd (previously running from
# the wrong cwd silently skipped those checks and still passed).
IMG_ARG=${1:-tiny-ubuntu.img}
case "$IMG_ARG" in
    /*) IMG=$IMG_ARG ;;
    *)
        if [ -f "$IMG_ARG" ]; then
            IMG=$(pwd)/$IMG_ARG
        else
            IMG=$(cd "$(dirname "$0")" && pwd)/$IMG_ARG
        fi
        ;;
esac
cd "$(cd "$(dirname "$0")" && pwd)" || exit 2

[ -f "$IMG" ] || { echo "image not found: $IMG" >&2; exit 2; }
for c in sgdisk mdir mcopy file sha256sum python3 unsquashfs zcat cpio cmp openssl fsck.vfat; do
    have "$c" || bad "missing required tool: $c (verification incomplete)"
done

echo "== image: $IMG ($(stat -c %s "$IMG") bytes)"
if have sha256sum; then
    s256=$(sha256sum "$IMG" | awk '{print $1}')
    echo "   sha256: $s256"
    if [ -f "$IMG.sha256" ]; then
        grep -q "^$s256" "$IMG.sha256" \
            && ok "sha256 sidecar matches" || bad "sha256 sidecar mismatch"
    else
        bad "sha256 sidecar missing: $IMG.sha256"
    fi
fi

echo "== GPT layout"
PSTART=2048; PEND=""
if have sgdisk; then
    sgdisk -p "$IMG" 2>/dev/null | sed 's/^/   /'
    sgdisk -p "$IMG" 2>/dev/null | grep -q "EF00" \
        && ok "GPT has an EFI System (EF00) partition" \
        || bad "no EF00 partition found"
    PSTART=$(sgdisk -i 1 "$IMG" 2>/dev/null | awk -F': ' '/First sector/{split($2, a, " "); print a[1]}')
    PEND=$(sgdisk -i 1 "$IMG" 2>/dev/null | awk -F': ' '/Last sector/{split($2, a, " "); print a[1]}')
    [ -n "${PSTART:-}" ] && ok "partition 1 first sector: $PSTART" \
                        || bad "cannot read partition 1 start"
    # Full GPT consistency (primary + backup tables), not only the
    # presence of an EF00 entry.
    if sgdisk -v "$IMG" 2>/dev/null | grep -q "No problems found"; then
        ok "GPT verification clean (sgdisk -v, backup table consistent)"
    else
        bad "sgdisk -v reports GPT problems (or backup table inconsistent)"
    fi
else
    echo "   (sgdisk missing; assuming partition 1 starts at sector 2048)"
fi

echo "== ESP access (partition 1)"
TMPD=$(mktemp -d)
# Prefer mtools' @@byte-offset syntax: read the ESP straight from the
# image without copying the whole partition to a temp file first
# (the copy plus the squashfs extraction can overflow a small /tmp).
ESP_SPEC="$IMG@@$(( ${PSTART:-2048} * 512 ))"
if have mdir && mdir -i "$ESP_SPEC" :: >/dev/null 2>&1; then
    ESP="$ESP_SPEC"
else
    ESP="$TMPD/esp.img"
    if [ -n "${PSTART:-}" ] && [ -n "${PEND:-}" ]; then
        dd if="$IMG" of="$ESP" bs=512 skip="$PSTART" count=$((PEND - PSTART + 1)) status=none 2>/dev/null
    else
        dd if="$IMG" of="$ESP" bs=512 skip="${PSTART:-2048}" status=none 2>/dev/null
    fi
    [ -s "$ESP" ] || bad "could not read ESP partition 1 from image"
fi
# ESP filesystem size: probe with mdir; trim handled by mtools itself.
if have mdir; then
    mdir -i "$ESP" -s :: 2>/dev/null | sed 's/^/   /'
fi

check_file() { # path-on-esp description
    if have mdir && mdir -i "$ESP" "::${1}" >/dev/null 2>&1; then
        ok "ESP contains $1 ($2)"
    else
        bad "ESP missing $1 ($2)"
    fi
}
check_file "/EFI/BOOT/BOOTX64.EFI" "shim EFI binary"
check_file "/EFI/BOOT/grubx64.efi" "signed GRUB EFI binary"
check_file "/EFI/BOOT/grub.cfg" "GRUB config"
check_file "/EFI/ubuntu/grub.cfg" "GRUB config (signed-GRUB prefix)"
check_file "/boot/vmlinuz" "kernel"
check_file "/boot/initrd.img" "initramfs"
check_file "/live/filesystem.squashfs" "live rootfs squashfs"
# Shim helper files that belong to the Secure Boot chain next to
# BOOTX64.EFI (build.sh now requires them; absence was previously
# silently tolerated).
check_file "/EFI/BOOT/BOOTX64.CSV" "shim policy CSV"
check_file "/EFI/BOOT/mmx64.efi" "MOK manager"
# fbx64.efi must stay OUT of the shim's directory: shim (loaded as
# BOOTX64.EFI) tries fbx64.efi first; fbx looks for the
# BOOTX64.CSV-named EFI/ubuntu/shimx64.efi (absent in this layout,
# EFI/ubuntu holds only grub.cfg) and resets the system when it
# cannot boot it, looping firmware -> shim -> fbx -> reset before
# GRUB ever runs. Without fbx shim loads grubx64.efi directly.
# Regression guard for the reset loop seen in OVMF/VirtualBox.
check_absent() { # path-on-esp description
    if ! have mdir; then
        bad "could not verify absence of $1 (mdir missing)"
    elif mdir -i "$ESP" "::${1}" >/dev/null 2>&1; then
        bad "ESP contains $1 ($2)"
    else
        ok "ESP has no $1 ($2)"
    fi
}
check_absent "/EFI/BOOT/fbx64.efi" "shim fallback loader must be absent (reset loop)"

# PE Authenticode verification via config/pe-verify.py: it
# recomputes the Authenticode digest of the binary and requires
# it to equal the signed digest (a signature transplanted from
# another binary fails), verifies the signed attributes, and
# checks the signer chain against pinned anchors (Microsoft
# UEFI CA 2011 for shim-family binaries, Canonical Secure Boot
# Signing leaf for GRUB-family binaries). Every WIN_CERTIFICATE
# entry is tried, so the dualsigned shim (Canonical entry first)
# passes through its Microsoft entry. A mere signer-name match
# is NOT accepted: a self-signed certificate can claim any name.
pe_check() { # file microsoft|canonical label
    local out
    if [ ! -f config/pe-verify.py ]; then
        bad "$3 Authenticode verification unavailable (config/pe-verify.py missing)"
        return
    fi
    if ! have openssl; then
        bad "$3 Authenticode verification incomplete (openssl missing)"
        return
    fi
    out=$(python3 config/pe-verify.py "$2" "$1" 2>&1) \
        && ok "$3 Authenticode digest+chain OK ($(printf '%s' "$out" | grep '^OK' | head -n1))" \
        || bad "$3 Authenticode verification failed: $(printf '%s' "$out" | tr '\n' ' ')"
}

if have mdir && have mcopy; then
    mkdir -p "$TMPD/x"
    mcopy -i "$ESP" ::/EFI/BOOT/BOOTX64.EFI "$TMPD/x/" >/dev/null 2>&1
    if [ -f "$TMPD/x/BOOTX64.EFI" ]; then
        ftype=$(file -b "$TMPD/x/BOOTX64.EFI")
        echo "   BOOTX64.EFI: $ftype"
        case "$ftype" in
            *x86-64*|*EFI*PE32*|*"MS-DOS"*) ok "BOOTX64.EFI looks like an x86-64 EFI binary" ;;
            *) bad "BOOTX64.EFI unexpected file type" ;;
        esac
        pe_check "$TMPD/x/BOOTX64.EFI" microsoft "BOOTX64.EFI (shim)"
    else
        bad "could not extract BOOTX64.EFI from ESP"
    fi
    mcopy -i "$ESP" ::/EFI/BOOT/grubx64.efi "$TMPD/x/" >/dev/null 2>&1
    if [ -f "$TMPD/x/grubx64.efi" ]; then
        pe_check "$TMPD/x/grubx64.efi" canonical "grubx64.efi (signed GRUB)"
    else
        bad "could not extract grubx64.efi from ESP"
    fi
    # Shim helper EFI binaries are part of the Secure Boot chain
    # too (MOK manager): verify their signatures, not only their
    # presence. (fbx64.efi is deliberately absent; see the
    # check_absent regression guard above.)
    for aux in mmx64.efi; do
        mcopy -i "$ESP" "::/EFI/BOOT/$aux" "$TMPD/x/" >/dev/null 2>&1
        if [ -f "$TMPD/x/$aux" ]; then
            pe_check "$TMPD/x/$aux" canonical "EFI/BOOT/$aux"
        else
            bad "could not extract $aux from ESP"
        fi
    done
    # All three grub.cfg copies on the ESP must match
    # config/grub.cfg (EFI/BOOT, EFI/ubuntu and boot/grub: the
    # signed GRUB prefix selects one of them).
    cfg_i=0
    for esp_cfg in ::/EFI/BOOT/grub.cfg ::/EFI/ubuntu/grub.cfg ::/boot/grub/grub.cfg; do
        cfg_i=$((cfg_i+1))
        cfg_name="esp-grub-$cfg_i.cfg"
        mcopy -o -i "$ESP" "$esp_cfg" "$TMPD/x/$cfg_name" >/dev/null 2>&1
        if [ -f "$TMPD/x/$cfg_name" ] && cmp -s "$TMPD/x/$cfg_name" config/grub.cfg; then
            ok "ESP $esp_cfg matches config/grub.cfg"
        else
            bad "ESP $esp_cfg does not match config/grub.cfg"
        fi
    done
    # The live menu must offer booting an installed system on
    # another disk (chainload the installer ESP shim fallback).
    # These menu checks grep the ESP-extracted grub.cfg copies
    # (esp-grub-*.cfg from the loop above), not config/grub.cfg:
    # grepping the source config let a stale image pass every
    # menu check while its ESP still carried the old menu (the
    # byte-match checks above caught it, but these must fail on
    # their own against an old image too).
    if grep -q 'chainloader /EFI/BOOT/BOOTX64.EFI' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        && grep -q 'installed disk, UEFI fallback' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null; then
        ok "GRUB menu has installed-disk UEFI fallback entry"
    else
        bad "GRUB menu lacks installed-disk UEFI fallback entry"
    fi
    # Round-trip menu entries (live side): a live USB entry, a
    # live CD entry, and a UEFI firmware setup entry. Media
    # entries must be label-probed (if search) so an absent
    # medium is not offered; entries are menu choices only and
    # must not rewrite the firmware boot order.
    if grep -q 'live USB, UEFI fallback' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        && grep -q 'search --no-floppy --label TINYUBUNTU' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null; then
        ok "GRUB menu has live-USB UEFI fallback entry (TINYUBUNTU label)"
    else
        bad "GRUB menu lacks live-USB UEFI fallback entry"
    fi
    if grep -q 'live CD' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        && grep -q 'search --no-floppy --label TINYUBUNTUISO' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null; then
        ok "GRUB menu has live-CD entry (TINYUBUNTUISO label)"
    else
        bad "GRUB menu lacks live-CD entry"
    fi
    if grep -q 'UEFI firmware settings' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        && grep -qE '^[[:space:]]*fwsetup[[:space:]]*$' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null; then
        ok "GRUB menu has UEFI firmware settings entry (fwsetup)"
    else
        bad "GRUB menu lacks UEFI firmware settings entry (fwsetup)"
    fi
    if grep -qE 'if search .*--label EFI ' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        && grep -qE 'if search .*--label TINYUBUNTU ' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null; then
        ok "GRUB media entries are label-probed at boot (if search --label; absent media not offered)"
    else
        bad "GRUB media entries are not label-probed (if search --label missing)"
    fi
    # Regression guard for the QEMU finding: the signed GRUB
    # core has no --fs-label search option, so any shipped
    # --fs-label search silently never matches ("unspecified
    # search type"). Forbid it in the ESP-extracted configs;
    # label searches must use --label.
    if grep -h -v '^[[:space:]]*#' "$TMPD"/x/esp-grub-*.cfg 2>/dev/null \
        | grep -qE '(^|[[:space:]])--fs-label([[:space:]]|$)'; then
        bad "GRUB config uses --fs-label (unsupported by signed GRUB search; use --label)"
    else
        ok "GRUB config has no --fs-label search (signed GRUB supports --label only)"
    fi
    # ESP kernel kept for the identity check against the squashfs
    # kernel below (a mismatched pair would silently combine a
    # kernel with another kernel's modules/config).
    mcopy -i "$ESP" ::/boot/vmlinuz "$TMPD/x/ESP-vmlinuz" >/dev/null 2>&1
    [ -s "$TMPD/x/ESP-vmlinuz" ] \
        && ok "ESP kernel extracted for identity check" \
        || bad "could not extract ESP kernel /boot/vmlinuz"
    mcopy -i "$ESP" ::/boot/initrd.img "$TMPD/x/" >/dev/null 2>&1
    if [ -f "$TMPD/x/initrd.img" ]; then
        listing=$(zcat "$TMPD/x/initrd.img" 2>/dev/null | cpio -t 2>/dev/null)
        echo "$listing" | grep -qx -e "./init" -e "init" \
            && ok "initrd contains /init" || bad "initrd missing /init"
        echo "$listing" | grep -q "busybox" \
            && ok "initrd contains busybox" || bad "initrd missing busybox"
        # Extract the initrd: /init must match config/initramfs-init,
        # and every bin/ symlink must be a real busybox applet in
        # this busybox build (a symlink alone proves nothing).
        mkdir -p "$TMPD/initrd"
        (cd "$TMPD/initrd" && zcat "$TMPD/x/initrd.img" 2>/dev/null | cpio -idm --quiet 2>/dev/null)
        if [ -f "$TMPD/initrd/init" ] && cmp -s "$TMPD/initrd/init" config/initramfs-init; then
            ok "initrd /init matches config/initramfs-init"
        else
            bad "initrd /init does not match config/initramfs-init"
        fi
        # Device-glob regression guard: NVMe/mmcblk/Xen partitions.
        # Search non-comment lines only: a pattern mentioned in a
        # comment must not fake the presence of the real glob in
        # the scan loop (same trap as the old xz_dec text search).
        init_code="$TMPD/init-code.txt"
        grep -v '^[[:space:]]*#' "$TMPD/initrd/init" > "$init_code" 2>/dev/null || true
        for pat in '/dev/nvme*n*p*' '/dev/mmcblk*p*' '/dev/xvd[a-z]*'; do
            grep -qF "$pat" "$init_code" \
                && ok "initramfs init searches $pat" \
                || bad "initramfs init does not search $pat (media on such a disk would not be found)"
        done
        # proc/sys/dev mkdir + explicit squashfs fstype regression
        # guards: the initramfs cpio ships no proc/sys/dev dirs, so
        # without the mkdir the proc mount fails ENOENT and busybox
        # loop autodetection (via /proc/filesystems) fails the
        # squashfs mount with ENOENT. Non-comment lines only, as
        # above, so a comment mentioning the patterns cannot fake
        # the real commands.
        grep -qF 'mkdir -p /proc /sys /dev' "$init_code" \
            && ok "initramfs init creates /proc /sys /dev before mounting" \
            || bad "initramfs init does not create /proc /sys /dev before mounting (proc mount would fail ENOENT)"
        grep -qF 'mount -t squashfs -o loop,ro' "$init_code" \
            && ok "initramfs init loop-mounts squashfs with explicit -t squashfs" \
            || bad "initramfs init does not use explicit -t squashfs for the loop mount (fstype autodetection needs /proc)"
        if [ -x "$TMPD/initrd/bin/busybox" ]; then
            applets="$TMPD/applets.txt"
            if "$TMPD/initrd/bin/busybox" --list > "$applets" 2>/dev/null; then
                for link in "$TMPD/initrd/bin/"*; do
                    app=$(basename "$link")
                    [ "$app" = busybox ] && continue
                    if grep -qx "$app" "$applets"; then
                        ok "initrd busybox applet present: $app"
                    else
                        bad "initrd bin/$app is a symlink but busybox has no such applet"
                    fi
                done
            else
                bad "could not run initrd busybox --list"
            fi
        else
            bad "initrd busybox binary missing or not executable"
        fi
    else
        bad "could not extract initrd.img from ESP"
    fi
    # ESP FAT integrity: extract partition 1 to a temp file and run
    # a read-only fsck. Done before the squashfs copy below so the
    # two large temp files never coexist (small tmpfs /tmp). The
    # 512-byte sector assumption is the same one used for the
    # mtools @@offset access above; mdir succeeding there (and the
    # partition bounds from sgdisk) is what validates it for this
    # image. A missing fsck.vfat is already flagged as a missing
    # required tool at startup; only bounds/extract failures are
    # reported here.
    if have fsck.vfat; then
        if [ -n "${PSTART:-}" ] && [ -n "${PEND:-}" ]; then
            ESPFS="$TMPD/esp-fsck.img"
            dd if="$IMG" of="$ESPFS" bs=512 skip="$PSTART" \
               count=$((PEND - PSTART + 1)) status=none 2>/dev/null
            if [ -s "$ESPFS" ]; then
                if fsck.vfat -n "$ESPFS" >/dev/null 2>&1; then
                    ok "ESP FAT filesystem clean (fsck.vfat -n)"
                else
                    bad "fsck.vfat -n reports ESP filesystem errors"
                fi
                rm -f "$ESPFS"
            else
                bad "could not extract ESP partition 1 for fsck.vfat"
            fi
        else
            bad "partition 1 bounds unknown; ESP fsck.vfat check could not run"
        fi
    fi
    mcopy -i "$ESP" ::/live/filesystem.squashfs "$TMPD/x/" >/dev/null 2>&1
    [ -s "$TMPD/x/filesystem.squashfs" ] || bad "could not extract filesystem.squashfs from ESP"
    # Free the ESP temp copy (fallback path only) before unsquashfs
    # extracts its subset; together they can exceed a small tmpfs /tmp.
    case "$ESP" in
        "$TMPD"/*) rm -f "$ESP" ;;
    esac
else
    bad "ESP extraction checks skipped (mtools missing)"
fi

echo "== rootfs contents (from squashfs, read-only listing)"
SQ="$TMPD/x/filesystem.squashfs"
if [ -s "$SQ" ] && have unsquashfs; then
    LIST="$TMPD/sq-list.txt"
    if unsquashfs -lln "$SQ" > "$LIST" 2>/dev/null && [ -s "$LIST" ]; then
        ok "squashfs listing obtained (numeric ids)"
    else
        bad "could not list squashfs contents"
    fi
    need_path() {
        # Exact-path match anchored at the listing path end (or a
        # symlink arrow): an unanchored substring grep let e.g.
        # "usr/bin/snap" match a "snapd" line.
        local ep
        ep=$(printf '%s' "$1" | sed 's/\./\\./g')
        grep -Eq "squashfs-root/${ep}( -> .*)?\$" "$LIST" \
            && ok "rootfs has $2" || bad "rootfs missing $2 ($1)"
    }
    need_path "usr/sbin/tailscaled" "Tailscale daemon"
    need_path "usr/sbin/sshd" "OpenSSH server"
    need_path "usr/sbin/lightdm" "LightDM"
    need_path "usr/bin/openbox" "Openbox"
    need_path "usr/bin/xterm" "console (xterm)"
    need_path "usr/bin/snap" "snapd (Chromium delivery)"
    need_path "usr/share/xsessions/openbox.desktop" "Openbox session definition"
    # Signed binaries must also ship inside the live rootfs: the
    # disk installer runs grub-install (in the target chroot, and
    # as a host fallback capability) and needs them on this side.
    need_path "usr/lib/shim/shimx64.efi.signed" "signed shim in live rootfs"
    need_path "usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" "signed GRUB in live rootfs"
    need_path "etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf" "autologin config"
    need_path "etc/xdg/openbox/autostart" "openbox autostart"
    need_path "usr/local/bin/tiny-browser" "Chromium launcher"
    need_path "usr/local/bin/tiny-install-to-disk" "disk installer (opt-in)"
    # Network diagnostics must ship in the live image itself: a
    # DOWN wired link / missing DHCP lease has to be probed from
    # the console (ping gateway, ip addr/route, ss, dig DNS,
    # traceroute path, tcpdump capture, ethtool link state).
    # iputils-ping was absent in earlier images, so not even
    # "ping" existed. traceroute.db is the real file behind the
    # update-alternatives /usr/bin/traceroute symlink.
    need_path "usr/bin/ping" "network diagnostic ping (iputils-ping)"
    need_path "usr/bin/tracepath" "network diagnostic tracepath"
    need_path "usr/bin/ip" "network diagnostic ip (iproute2)"
    need_path "usr/bin/ss" "network diagnostic ss (iproute2)"
    need_path "usr/bin/dig" "network diagnostic dig (bind9-dnsutils)"
    need_path "usr/bin/traceroute.db" "network diagnostic traceroute"
    need_path "usr/bin/tcpdump" "network diagnostic tcpdump"
    need_path "usr/sbin/ethtool" "network diagnostic ethtool"
    need_path "usr/sbin/ifconfig" "network diagnostic ifconfig (net-tools)"
    need_path "etc/profile.d/00-tiny-path.sh" "tiny PATH profile.d snippet"
    if grep -q "ssh_host_.*_key" "$LIST"; then
        bad "SSH host keys present in rootfs (must be generated per boot)"
    else
        ok "no SSH host keys in rootfs"
    fi
    # No shipped credentials of the other kinds either: no
    # authorized_keys with pre-seeded login keys, and no Tailscale
    # login state (files under var/lib/tailscale/; the directory
    # itself is created at boot and may be absent or empty here).
    # Match the exact filename (end of the listing path, or a
    # symlink arrow after it): a plain substring grep also matches
    # the stock man page usr/share/man/man5/authorized_keys.5.gz,
    # which is not a login key file.
    if grep -Eq '/authorized_keys2?( ->.*)?$' "$LIST"; then
        bad "authorized_keys present in rootfs (no login keys may ship)"
    else
        ok "no authorized_keys in rootfs"
    fi
    if grep -E "squashfs-root/var/lib/tailscale/.+" "$LIST" >/dev/null; then
        bad "Tailscale state files present in rootfs (login must happen after boot)"
    else
        ok "no Tailscale state files in rootfs"
    fi
    # Enabled-service symlinks must exist and must not leak build-host
    # absolute paths (fakechroot systemctl creates e.g.
    # multi-user.target.wants/ssh.service -> /home/builder/.../rootfs/...
    # which dangles at boot; build.sh repairs these).
    for u in ssh tailscaled NetworkManager tiny-firstboot; do
        grep -q "multi-user.target.wants/$u.service" "$LIST" \
            && ok "service enabled: $u" || bad "service not enabled: $u"
    done
    grep -q "sockets.target.wants/snapd.socket" "$LIST" \
        && ok "service enabled: snapd.socket" \
        || bad "snapd.socket not enabled (Chromium snap delivery needs it)"
    grep -q "display-manager.service" "$LIST" \
        && ok "display manager enabled (lightdm alias)" || bad "display-manager.service symlink missing"
    # Link resolution, not only names: display-manager.service must
    # resolve to lightdm.service, and every systemd wants/requires
    # link must resolve to a path that exists inside the squashfs
    # (fakechroot builds leaked build-host absolute targets that
    # exist by name here but dangle at boot).
    python3 - "$LIST" <<'PYEOF' \
        && ok "display-manager.service resolves to lightdm.service" \
        || bad "display-manager.service does not resolve to lightdm.service"
import os, sys
paths, links = set(), []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    i = line.find("squashfs-root/")
    if i < 0:
        continue
    rest = line[i + len("squashfs-root/"):].rstrip("\n")
    if " -> " in rest:
        p, t = rest.split(" -> ", 1)
        paths.add(p.strip()); links.append((p.strip(), t.strip()))
    else:
        paths.add(rest.strip())
dm = [t for p, t in links if p == "etc/systemd/system/display-manager.service"]
sys.exit(0 if dm and os.path.basename(dm[0]) == "lightdm.service" else 1)
PYEOF
    python3 - "$LIST" <<'PYEOF' \
        && ok "all systemd wants/requires links resolve inside the image" \
        || bad "dangling systemd wants/requires links found (listed above)"
import os, sys
paths, links = set(), []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    i = line.find("squashfs-root/")
    if i < 0:
        continue
    rest = line[i + len("squashfs-root/"):].rstrip("\n")
    if " -> " in rest:
        p, t = rest.split(" -> ", 1)
        paths.add(p.strip()); links.append((p.strip(), t.strip()))
    else:
        paths.add(rest.strip())
def exists(p):
    p = p.strip("/")
    return p in paths or any(q.startswith(p + "/") for q in paths)
# Follow symlink components of the target path itself: on this
# usrmerged rootfs /lib -> usr/lib (also bin, sbin), and stock
# wants links point at /lib/systemd/system/..., which exists only
# under usr/lib/... in the listing. Resolve component by
# component through the listing's own symlinks (bounded loop for
# chains) before testing existence, so real dangling links (for
# example build-host absolute targets) still fail.
linkmap = dict(links)
def resolve(p):
    for _ in range(40):
        parts = p.split("/")
        cur = ""
        changed = False
        for i, comp in enumerate(parts):
            cur = comp if not cur else cur + "/" + comp
            if cur in linkmap:
                t = linkmap[cur]
                if t.startswith("/"):
                    base = os.path.normpath(t.strip("/"))
                else:
                    parent = "/".join(parts[:i])
                    base = os.path.normpath(os.path.join(parent, t)) if parent \
                        else os.path.normpath(t)
                rest = parts[i+1:]
                p = base + ("/" + "/".join(rest) if rest else "")
                changed = True
                break
        if not changed:
            return p
    return p
dangling = []
for p, t in links:
    if ".target.wants/" not in p and ".target.requires/" not in p \
            and not p.endswith("display-manager.service"):
        continue
    resolved = t.lstrip("/") if t.startswith("/") \
        else os.path.normpath(os.path.join(os.path.dirname(p), t))
    if not exists(resolve(resolved)):
        dangling.append(p + " -> " + t)
for d in dangling[:10]:
    print("   dangling:", d)
sys.exit(1 if dangling else 0)
PYEOF
    if grep -E "\-> /home/[^ ]*\.work/rootfs" "$LIST" >/dev/null; then
        bad "symlinks leak build-host rootfs path (dangling at boot)"
    else
        ok "no build-host paths leaked into symlinks"
    fi

    # --- numeric ownership exceptions (pseudo-file) -------------------
    # Resolve expected ids from the squashfs's own passwd/group, then
    # compare against the -lln numeric listing. Name-based listings
    # resolve through the verifying host's databases and mislead.
    id_of() { # account-db-file name field(3=uid,4=gid for passwd; 3 for group) expected
        python3 - "$TMPD/rootfs/etc/$1" "$2" "$3" <<'PYEOF'
import sys
path, name, field = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    for line in open(path, encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split(":")
        if f and f[0] == name:
            print(f[field - 1]); break
except OSError:
    pass
PYEOF
    }
    # Extract every content file in a single unsquashfs run (a second
    # extraction into the same destination fails because the
    # intermediate directories already exist).
    unsquashfs -d "$TMPD/rootfs" "$SQ" \
        etc/passwd etc/group \
        etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf \
        usr/local/bin/tiny-browser usr/local/bin/tiny-install-browser \
        usr/local/bin/tiny-install-to-disk \
        etc/xdg/openbox/autostart etc/xdg/openbox/menu.xml \
        etc/ssh/sshd_config.d/10-tiny.conf \
        etc/systemd/system/ssh.service.d/10-tiny-hostkey.conf \
        etc/systemd/system/tiny-firstboot.service \
        etc/NetworkManager/conf.d/10-globally-managed-devices.conf \
        etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection \
        etc/profile.d/00-tiny-path.sh etc/environment etc/bash.bashrc \
        etc/sudoers \
        usr/lib/systemd/system/ssh.service \
        etc/shadow etc/gshadow etc/sudoers.d/live \
        var/lib/dpkg/status \
        usr/lib/shim/shimx64.efi.signed \
        usr/lib/shim/shimx64.efi.signed.latest \
        etc/alternatives/shimx64.efi.signed \
        usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed \
        boot/vmlinuz-* \
        boot/config-* >/dev/null 2>&1 || true
    LIVE_UID=$(id_of passwd live 3);  LIVE_GID=$(id_of passwd live 4)
    APT_UID=$(id_of passwd _apt 3);   NOGROUP_GID=$(id_of group nogroup 3)
    MSG_UID=$(id_of passwd messagebus 3); MSG_GID=$(id_of group messagebus 3)
    SHADOW_GID=$(id_of group shadow 3); SSLCERT_GID=$(id_of group ssl-cert 3)
    own_is() { # path expected-uid/gid description [expected-mode]
        line=$(grep "squashfs-root/$1\$" "$LIST" | head -n1)
        if [ -z "$line" ]; then
            bad "$3 not found in squashfs listing ($1)"
            return
        fi
        mode=$(printf '%s' "$line" | awk '{print $1}')
        owner=$(printf '%s' "$line" | awk '{print $2}')
        if [ "$owner" != "$2" ]; then
            bad "$3 owned by $owner in squashfs, expected $2 (pseudo-file not applied?)"
            return
        fi
        if [ -n "${4:-}" ] && [ "$mode" != "$4" ]; then
            bad "$3 mode $mode in squashfs, expected $4"
            return
        fi
        ok "$3 owned by $2${4:+ mode $4}"
    }
    # The fixed pseudo-file paths are each checked with their
    # mode as well as their numeric owner (18 paths at the time of
    # writing: every entry build.sh's pseudo generator emits for
    # the current package set, including home/live/.bashrc and
    # .bash_logout). Modes below are the stock modes recorded
    # there. Checking owners only let a wrong mode on these paths
    # (e.g. a world-readable shadow handled as "owner right, mode
    # unchecked") pass silently. Scope note: the generator walks
    # whole trees (home/live, lightdm dirs), so a future tree
    # gaining new files would extend pseudo.txt beyond these fixed
    # representative paths; the documents describe the check as
    # these fixed paths, not as an unbounded "all pseudo entries
    # forever" guarantee.
    if [ -n "$LIVE_UID" ] && [ -n "$LIVE_GID" ]; then
        own_is "home/live" "$LIVE_UID/$LIVE_GID" "live home directory" "drwxr-x---"
        own_is "home/live/.profile" "$LIVE_UID/$LIVE_GID" "live .profile" "-rw-r--r--"
        own_is "home/live/.bashrc" "$LIVE_UID/$LIVE_GID" "live .bashrc" "-rw-r--r--"
        own_is "home/live/.bash_logout" "$LIVE_UID/$LIVE_GID" "live .bash_logout" "-rw-r--r--"
    else
        bad "live user missing from squashfs /etc/passwd"
    fi
    [ -n "$SHADOW_GID" ] \
        && own_is "etc/shadow" "0/$SHADOW_GID" "/etc/shadow" "-rw-r-----" \
        || bad "shadow group missing from squashfs /etc/group"
    if [ -n "$MSG_UID" ] && [ -n "$MSG_GID" ]; then
        own_is "var/lib/dbus" "$MSG_UID/$MSG_GID" "/var/lib/dbus" "drwxr-xr-x"
        own_is "usr/lib/dbus-1.0/dbus-daemon-launch-helper" "0/$MSG_GID" "dbus-daemon-launch-helper" "-rwsr-xr--"
    else
        bad "messagebus user/group missing from squashfs accounts"
    fi
    if [ -n "$APT_UID" ] && [ -n "$NOGROUP_GID" ]; then
        own_is "var/lib/apt/lists" "$APT_UID/$NOGROUP_GID" "/var/lib/apt/lists" "drwxr-xr-x"
        own_is "var/cache/apt/archives" "$APT_UID/$NOGROUP_GID" "/var/cache/apt/archives" "drwxr-xr-x"
        own_is "var/cache/apt/archives/partial" "$APT_UID/$NOGROUP_GID" "/var/cache/apt/archives/partial" "drwx------"
        own_is "var/cache/apt/archives/lock" "$APT_UID/$NOGROUP_GID" "/var/cache/apt/archives/lock" "-rw-r-----"
    else
        bad "_apt user or nogroup group missing from squashfs accounts"
    fi
    [ -n "$SSLCERT_GID" ] \
        && own_is "etc/ssl/private" "0/$SSLCERT_GID" "/etc/ssl/private" "drwx--x---" \
        || bad "ssl-cert group missing from squashfs /etc/group"
    own_is "etc/sudoers.d/live" "0/0" "sudoers.d/live" "-r--r-----"
    # Wired-DHCP defaults (build.sh pseudo-file singles): the NM
    # keyfile plugin only accepts system connections in a 0700
    # root-owned directory with 0600 files, and the conf.d shadow
    # of Ubuntu's globally-unmanaged snippet must be a plain
    # root-owned 0644 file. Without these contents a wired link
    # stays DOWN at boot (no DHCP, no route, no DNS).
    own_is "etc/NetworkManager/system-connections" "0/0" \
        "NM system-connections directory" "drwx------"
    own_is "etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection" "0/0" \
        "tiny-wired-dhcp.nmconnection" "-rw-------"
    own_is "etc/NetworkManager/conf.d/10-globally-managed-devices.conf" "0/0" \
        "NM globally-managed-devices override" "-rw-r--r--"
    own_is "etc/profile.d/00-tiny-path.sh" "0/0" \
        "tiny PATH profile.d snippet" "-rw-r--r--"
    own_is "etc/environment" "0/0" \
        "/etc/environment" "-rw-r--r--"
    # Remaining pseudo-file entries: gshadow (like shadow),
    # the journal directory (setgid stock mode 2755), and the
    # lightdm directory trees. Mode-divergent entries that
    # fakechroot can produce are caught by the mode checks here.
    [ -n "$SHADOW_GID" ] \
        && own_is "etc/gshadow" "0/$SHADOW_GID" "/etc/gshadow" "-rw-r-----" \
        || bad "shadow group missing for /etc/gshadow check"
    JOURNAL_GID=$(id_of group systemd-journal 3)
    LIGHTDM_UID=$(id_of passwd lightdm 3); LIGHTDM_GID=$(id_of group lightdm 3)
    if [ -n "$JOURNAL_GID" ]; then
        own_is "var/log/journal" "0/$JOURNAL_GID" "/var/log/journal" "drwxr-sr-x"
    else
        bad "systemd-journal group missing from squashfs /etc/group"
    fi
    if [ -n "$LIGHTDM_UID" ] && [ -n "$LIGHTDM_GID" ]; then
        own_is "var/lib/lightdm" "$LIGHTDM_UID/$LIGHTDM_GID" "/var/lib/lightdm" "drwxr-x---"
        own_is "var/log/lightdm" "$LIGHTDM_UID/$LIGHTDM_GID" "/var/log/lightdm" "drwxr-xr-x"
        own_is "var/cache/lightdm" "$LIGHTDM_UID/$LIGHTDM_GID" "/var/cache/lightdm" "drwxr-xr-x"
    else
        bad "lightdm user/group missing from squashfs accounts"
    fi
    # Signed EFI binaries shipped inside the live rootfs (the disk
    # installer host carries them): verify Authenticode+chain,
    # not mere presence in the listing.
    # usr/lib/shim/shimx64.efi.signed is an alternatives symlink
    # (-> /etc/alternatives/... -> shimx64.efi.signed.latest):
    # verify the real file it resolves to in the image.
    if [ -L "$TMPD/rootfs/usr/lib/shim/shimx64.efi.signed" ]; then
        ok "rootfs shimx64.efi.signed is the alternatives symlink ($(readlink "$TMPD/rootfs/usr/lib/shim/shimx64.efi.signed"))"
    else
        bad "rootfs shimx64.efi.signed symlink missing (expected alternatives chain)"
    fi
    if [ -f "$TMPD/rootfs/usr/lib/shim/shimx64.efi.signed.latest" ]; then
        pe_check "$TMPD/rootfs/usr/lib/shim/shimx64.efi.signed.latest" microsoft "rootfs usr/lib/shim/shimx64.efi.signed.latest"
    else
        bad "rootfs signed shim could not be extracted for signature check"
    fi
    if [ -f "$TMPD/rootfs/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" ]; then
        pe_check "$TMPD/rootfs/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" canonical "rootfs signed GRUB"
    else
        bad "rootfs signed GRUB could not be extracted for signature check"
    fi

    # --- content checks against config/ ------------------------------
    # (Files were extracted in the single unsquashfs run above.)
    cmp_config() { # squashfs-path config-path description
        if [ -f "$TMPD/rootfs/$1" ] && cmp -s "$TMPD/rootfs/$1" "$2"; then
            ok "$3 matches $2"
        else
            bad "$3 does not match $2"
        fi
    }
    cmp_config "usr/local/bin/tiny-browser" config/tiny-browser "tiny-browser"
    cmp_config "usr/local/bin/tiny-install-browser" config/tiny-install-browser "tiny-install-browser"
    cmp_config "usr/local/bin/tiny-install-to-disk" config/install-to-disk.sh "tiny-install-to-disk"
    cmp_config "etc/xdg/openbox/autostart" config/openbox-autostart "openbox autostart"
    cmp_config "etc/xdg/openbox/menu.xml" config/openbox-menu.xml "openbox menu"
    # Live desktop route to the UEFI firmware setup (in
    # addition to the GRUB fwsetup entry): a menu item that
    # reboots with the firmware-setup flag via passwordless sudo.
    # Grep the squashfs-extracted menu, not the source config,
    # so a stale image fails here on its own.
    if [ -f "$TMPD/rootfs/etc/xdg/openbox/menu.xml" ] \
        && grep -q 'systemctl reboot --firmware-setup' "$TMPD/rootfs/etc/xdg/openbox/menu.xml"; then
        ok "live openbox menu has UEFI firmware setup item (systemctl reboot --firmware-setup)"
    else
        bad "live openbox menu lacks UEFI firmware setup item"
    fi
    cmp_config "etc/ssh/sshd_config.d/10-tiny.conf" config/sshd-tiny.conf "sshd tiny config"
    cmp_config "etc/systemd/system/ssh.service.d/10-tiny-hostkey.conf" config/ssh-hostkey-dropin.conf "ssh hostkey drop-in"
    cmp_config "etc/systemd/system/tiny-firstboot.service" config/tiny-firstboot.service "tiny-firstboot service"
    cmp_config "etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf" config/lightdm-tiny-autologin.conf "lightdm autologin config"
    cmp_config "etc/profile.d/00-tiny-path.sh" config/tiny-path.sh "tiny PATH profile.d snippet"
    if [ -f "$TMPD/rootfs/etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf" ]; then
        grep -q "autologin-user=live" "$TMPD/rootfs/etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf" \
            && ok "autologin-user=live configured" || bad "autologin-user missing"
    else
        bad "autologin config could not be extracted"
    fi
    # shadow: live and root passwords must be locked (! or *).
    if [ -f "$TMPD/rootfs/etc/shadow" ]; then
        for acct in live root; do
            fld=$(awk -F: -v a="$acct" '$1==a{print $2}' "$TMPD/rootfs/etc/shadow")
            case "$fld" in
                '!'*|'*'|'') ok "shadow account $acct is locked" ;;
                *) bad "shadow account $acct is NOT locked (password field set)" ;;
            esac
        done
    else
        bad "/etc/shadow could not be extracted"
    fi
    if [ -f "$TMPD/rootfs/etc/sudoers.d/live" ]; then
        grep -q "^live ALL=(ALL) NOPASSWD: ALL" "$TMPD/rootfs/etc/sudoers.d/live" \
            && ok "sudoers.d/live grants live passwordless sudo (documented trade-off)" \
            || bad "sudoers.d/live content unexpected"
    else
        bad "sudoers.d/live could not be extracted"
    fi
    # Wired Ethernet must come up by itself at boot: Ubuntu's
    # 10-globally-managed-devices.conf snippet leaves Ethernet
    # strictly unmanaged unless shadowed, and no connection
    # profile existed in earlier images (link DOWN, no DHCP,
    # no default route, empty resolv.conf). The /etc shadow must
    # except ethernet, and the shipped connection must be an
    # autoconnect ethernet DHCP profile with no interface-name
    # pinning (any terminal's NIC name must work).
    NMD="$TMPD/rootfs/etc/NetworkManager/conf.d/10-globally-managed-devices.conf"
    if [ -f "$NMD" ]; then
        grep -Eq '^unmanaged-devices=\*,except:type:ethernet(,except:type:wifi)?(,except:type:gsm(,except:type:cdma)?)?$' "$NMD" \
            && ok "NM conf.d shadow makes ethernet managed (except:type:ethernet)" \
            || bad "NM conf.d shadow does not except ethernet from unmanaged-devices"
        grep -q 'enp0s3' "$NMD" \
            && bad "NM conf.d shadow hardcodes an interface name" \
            || ok "NM conf.d shadow names no interface"
    else
        bad "NM globally-managed-devices override could not be extracted"
    fi
    NMC="$TMPD/rootfs/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection"
    if [ -f "$NMC" ]; then
        grep -q '^type=ethernet$' "$NMC" && grep -q '^autoconnect=true$' "$NMC" \
            && ok "tiny-wired-dhcp is an autoconnect ethernet connection" \
            || bad "tiny-wired-dhcp is not autoconnect ethernet"
        awk '/^\[ipv4\]/{f=1;next} /^\[/{f=0} f' "$NMC" | grep -q '^method=auto$' \
            && awk '/^\[ipv6\]/{f=1;next} /^\[/{f=0} f' "$NMC" | grep -q '^method=auto$' \
            && ok "tiny-wired-dhcp uses DHCP for ipv4 and ipv6 (method=auto)" \
            || bad "tiny-wired-dhcp lacks ipv4/ipv6 method=auto"
        grep -q '^interface-name=' "$NMC" \
            && bad "tiny-wired-dhcp pins an interface-name" \
            || ok "tiny-wired-dhcp pins no interface-name (any NIC name works)"
        grep -q 'enp0s3' "$NMC" \
            && bad "tiny-wired-dhcp hardcodes an interface name" \
            || ok "tiny-wired-dhcp names no interface"
    else
        bad "tiny-wired-dhcp.nmconnection could not be extracted"
    fi
    # PATH: the tiny-* helpers live in /usr/local/bin and must be
    # runnable by bare name (tiny-install-to-disk without a full
    # path was reported "not found"). /etc/environment and sudo
    # secure_path alone only cover pam_env / sudo sessions, so
    # every entry point is checked on the extracted files: the
    # profile.d snippet (byte-compared above), bash.bashrc for
    # interactive non-login shells (the Openbox console), the
    # Openbox autostart export that seeds that console, a PATH
    # line in /etc/environment, and secure_path in /etc/sudoers.
    _path_ok=1
    grep -q 'tiny-ubuntu-path' "$TMPD/rootfs/etc/bash.bashrc" 2>/dev/null || _path_ok=0
    grep -q '\*:/usr/local/bin:\*' "$TMPD/rootfs/etc/bash.bashrc" 2>/dev/null || _path_ok=0
    grep -q '\*:/usr/local/sbin:\*' "$TMPD/rootfs/etc/bash.bashrc" 2>/dev/null || _path_ok=0
    grep -q '\*:/usr/local/bin:\*' "$TMPD/rootfs/etc/xdg/openbox/autostart" 2>/dev/null || _path_ok=0
    grep -Eq '^PATH="[^"]*:/usr/local/bin:' "$TMPD/rootfs/etc/environment" 2>/dev/null || _path_ok=0
    grep -Eq 'secure_path="[^"]*:/usr/local/bin' "$TMPD/rootfs/etc/sudoers" 2>/dev/null || _path_ok=0
    [ "$_path_ok" = 1 ] \
        && ok "PATH covers /usr/local/bin at every entry point (profile.d, bash.bashrc, autostart, environment, sudo secure_path)" \
        || bad "PATH entry point missing /usr/local/bin (tiny-* helpers need a full path)"
    unset _path_ok
    # SSH host-key generation must run before sshd -t: the drop-in
    # resets ExecStartPre, then runs ssh-keygen -A, then sshd -t.
    python3 - "$TMPD/rootfs/etc/systemd/system/ssh.service.d/10-tiny-hostkey.conf" <<'PYEOF' \
        && ok "ssh hostkey drop-in generates keys before sshd -t" \
        || bad "ssh hostkey drop-in does not order ssh-keygen -A before sshd -t"
import sys
try:
    lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8", errors="replace")]
except OSError:
    sys.exit(1)
pre = [l for l in lines if l.startswith("ExecStartPre=")]
if not pre or pre[0] != "ExecStartPre=":
    sys.exit(1)
rest = pre[1:]
ki = next((i for i, l in enumerate(rest) if "ssh-keygen -A" in l), -1)
ti = next((i for i, l in enumerate(rest) if l.rstrip().endswith("sshd -t")), -1)
sys.exit(0 if 0 <= ki < ti else 1)
PYEOF
    # tiny-firstboot must stay detached and must not fetch firmware
    # (linux-firmware is a kernel dependency and ships in the image).
    if [ -f "$TMPD/rootfs/etc/systemd/system/tiny-firstboot.service" ]; then
        fb="$TMPD/rootfs/etc/systemd/system/tiny-firstboot.service"
        grep -q "tiny-install-browser" "$fb" \
            && ok "tiny-firstboot spawns the browser installer" \
            || bad "tiny-firstboot does not spawn tiny-install-browser"
        if grep -q "linux-firmware" "$fb"; then
            bad "tiny-firstboot still tries to fetch linux-firmware at boot"
        else
            ok "tiny-firstboot does not fetch linux-firmware at boot"
        fi
    else
        bad "tiny-firstboot service could not be extracted"
    fi
    # Chromium install must have exactly one executor and no
    # window: tiny-install-browser (started by tiny-firstboot at
    # boot, or by tiny-browser when Chromium is requested before
    # the boot install finished) serialises installs with flock,
    # returns quietly when the snap is already present or an
    # install is already running, and never prompts. tiny-browser
    # must neither open an install window nor install on its own
    # (that race produced the spurious "change in progress"
    # failure window on the desktop).
    if [ -f "$TMPD/rootfs/usr/local/bin/tiny-install-browser" ]; then
        ib="$TMPD/rootfs/usr/local/bin/tiny-install-browser"
        grep -q 'flock' "$ib" \
            && ok "tiny-install-browser serialises installs with flock (single installer)" \
            || bad "tiny-install-browser has no flock serialisation"
        grep -q 'snap install chromium' "$ib" \
            && ok "tiny-install-browser runs snap install chromium" \
            || bad "tiny-install-browser does not run snap install chromium"
        if grep -q 'Press Enter' "$ib"; then
            bad "tiny-install-browser still prompts interactively (failure window)"
        else
            ok "tiny-install-browser never prompts (no failure window)"
        fi
    else
        bad "tiny-install-browser could not be extracted for lock checks"
    fi
    if [ -f "$TMPD/rootfs/usr/local/bin/tiny-browser" ]; then
        tb="$TMPD/rootfs/usr/local/bin/tiny-browser"
        if grep -q 'Installing Chromium' "$tb"; then
            bad "tiny-browser still opens an install window"
        else
            ok "tiny-browser opens no install window"
        fi
        if grep -q 'snap install' "$tb"; then
            bad "tiny-browser installs the snap itself (second installer)"
        else
            ok "tiny-browser never runs snap install (single installer path)"
        fi
    else
        bad "tiny-browser could not be extracted for window checks"
    fi
    # tiny-install-to-disk must produce a system somebody can log
    # into: autologin desktop config plus live-user password handling.
    inst="$TMPD/rootfs/usr/local/bin/tiny-install-to-disk"
    if [ -f "$inst" ]; then
        grep -q "60-tiny-autologin.conf" "$inst" \
            && ok "disk installer installs autologin config" \
            || bad "disk installer does not install an autologin config"
        if grep -q "chpasswd" "$inst" && grep -q "lightdm" "$inst"; then
            ok "disk installer sets live password and enables lightdm"
        else
            bad "disk installer lacks live password handling or lightdm enable"
        fi
        # The enable itself must be verified in the installer: an
        # unchecked "systemctl enable ... || true" can silently
        # fail, leaving the target (live and root both locked)
        # without its autologin login path. Require the wants-link
        # verification loop and the display-manager alias test on
        # non-comment lines, mirroring customize-in-chroot.sh.
        if grep -v '^[[:space:]]*#' "$inst" | grep -q 'display-manager.service' \
            && grep -v '^[[:space:]]*#' "$inst" | grep -q '\.wants/\*' \
            && grep -v '^[[:space:]]*#' "$inst" | grep -q 'ssh\.socket'; then
            ok "disk installer verifies systemctl enable results (wants links + display-manager alias)"
        else
            bad "disk installer does not verify systemctl enable results (a failed enable would be silent)"
        fi
        # partprobe is not in the live image (parted is not
        # shipped): the installer must call it only when present
        # and fall back to partx (util-linux, shipped), never hide
        # a missing command behind an unconditional || true.
        if grep -v '^[[:space:]]*#' "$inst" | grep -q 'command -v partprobe' \
            && grep -v '^[[:space:]]*#' "$inst" | grep -q 'partx -u'; then
            ok "disk installer re-reads partitions via conditional partprobe / partx fallback"
        else
            bad "disk installer partition re-read is not conditional-partprobe/partx (partprobe is absent from the live image)"
        fi
        # Secure Boot install path, checked structurally on
        # non-comment logical lines (backslash continuations
        # joined): the removable-fallback grub-install must come
        # FIRST (the chroot runs set -e, so an NVRAM-first order
        # would skip the fallback when efivars is missing), the
        # NVRAM pass must tolerate failure (|| guard), efivars
        # must be mounted for the target, an fstab must be
        # written, and the copied resolv.conf must be cleared.
        # (What grub-install then actually places on the target
        # ESP can only be confirmed by running the installer --
        # see VERIFICATION.md unconfirmed items.)
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer GRUB order: removable fallback first, NVRAM pass failure-tolerant" \
            || bad "disk installer GRUB order wrong (removable must precede the tolerant NVRAM pass)"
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
grubs = [l for l in joined if "grub-install" in l and "--uefi-secure-boot" in l]
if len(grubs) < 2:
    sys.exit(1)
removable = [i for i, l in enumerate(grubs) if "--removable" in l]
nvram = [i for i, l in enumerate(grubs) if "--removable" not in l]
if not removable or not nvram or removable[0] > nvram[0]:
    sys.exit(1)
if "||" not in grubs[nvram[0]]:
    sys.exit(1)
sys.exit(0)
PYEOF
        if grep -v '^[[:space:]]*#' "$inst" | grep -q "efivarfs"; then
            ok "disk installer mounts efivars for the target chroot"
        else
            bad "disk installer does not mount efivars (NVRAM entry depends on live automount)"
        fi
        if grep -v '^[[:space:]]*#' "$inst" | grep -q '/etc/fstab'; then
            ok "disk installer writes /etc/fstab on the target (ESP mountable at runtime)"
        else
            bad "disk installer writes no fstab (target ESP not mountable at runtime)"
        fi
        if grep -v '^[[:space:]]*#' "$inst" | grep -q 'rm -f "$target/etc/resolv.conf"'; then
            ok "disk installer clears the copied resolv.conf on the target"
        else
            bad "disk installer ships the live resolv.conf to the target"
        fi
        # The target package sources come from the installer's
        # debootstrap run: without --components it defaults to main
        # only, and the desktop packages it then apt-installs in the
        # chroot (openbox, lightdm, xterm, xserver-xorg-video-all,
        # xserver-xorg-input-libinput) are all in universe, so the
        # install dies "package not found". Require every
        # debootstrap invocation (non-comment logical lines, so a
        # comment mentioning universe cannot fake a pass) to carry
        # --components containing at least main and universe.
        python3 - "$inst" <<'PYEOF' \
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
        # The copied desktop files must not reference the live
        # browser launcher, which is not installed on the target.
        if grep -q "tiny-browser" "$inst"; then
            bad "disk installer still references the live browser launcher (absent on target)"
        else
            ok "disk installer does not reference the live browser launcher"
        fi
        # Arbitrary target user: the installer must take an optional
        # user name (default live, so the one-argument call still
        # works), validate it BEFORE sgdisk touches the disk, and
        # parameterise user creation, the sudoers drop-in and the
        # autologin user by it. A custom-named install must not
        # create or reference the "live" account at all.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer target user: validated before sgdisk, useradd/sudoers/autologin parameterised, no hardcoded live" \
            || bad "disk installer target user handling wrong (validation order, hardcoded live, or missing parameterisation)"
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
if re.search(r"useradd\s+-m\s+-s\s+/bin/bash\s+live\b", text):
    sys.exit(1)
if "sudoers.d/$TARGET_USER" not in text and 'sudoers.d/"$TARGET_USER"' not in text and "sudoers.d/${TARGET_USER}" not in text:
    sys.exit(1)
if "autologin-user=live" in text:
    sys.exit(1)
if "write_autologin_conf" not in text:
    sys.exit(1)
if "validate_target_user()" not in text:
    sys.exit(1)
sys.exit(0)
PYEOF
        # Final unmount: the whole target tree (root, ESP at
        # boot/efi, and the proc/sys/dev/run bind mounts with
        # their submounts) must come off recursively in one
        # operation via the unmount_target_tree helper, which
        # syncs first, retries once, falls back to a lazy detach,
        # verifies that neither the target root nor the ESP
        # remains mounted, and warns instead of failing -- a
        # busy mountpoint after GRUB is installed must not turn
        # a finished, synced install into an ERROR exit. The old
        # per-mount sequence (plain umount of boot/efi/run/proc
        # with "ERROR: could not unmount" + exit 1, plus -R only
        # on dev/sys) is exactly the reported failure shape.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer unmounts whole target tree recursively (helper: sync, umount -R retry, lazy fallback, mountpoint verify, warn-not-fail)" \
            || bad "disk installer final unmount is not the recursive warn-not-fail helper (busy mountpoint would fail a finished install)"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
text = "\n".join(lines)
if "unmount_target_tree()" not in text:
    sys.exit(1)
if 'umount -R "$_mnt"' not in text:
    sys.exit(1)
if "umount -l" not in text:
    sys.exit(1)
if "mountpoint -q" not in text:
    sys.exit(1)
if text.count("sync") < 4:
    sys.exit(1)
if "ERROR: could not unmount" in text:
    sys.exit(1)
if 'umount "$target/boot/efi"' in text or 'umount "$target/proc"' in text:
    sys.exit(1)
call = text.find('unmount_target_tree "$target"')
done = text.find('echo "Done.')
if call < 0 or done < 0 or call > done:
    sys.exit(1)
sys.exit(0)
PYEOF
        # Installed-side wired Ethernet: the installer must write
        # the same NetworkManager setting the live image ships
        # (conf.d shadow excepting ethernet + autoconnect DHCP
        # nmconnection with no interface pinning, modes
        # 0700/0600/0644) into the still-mounted target, before
        # the final unmount. Without it the stock Ubuntu snippet
        # leaves the wired NIC unmanaged on the installed disk:
        # link DOWN, no DHCP address/route/DNS. Non-comment
        # lines only, so a comment describing the files cannot
        # fake the check.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer writes live-identical wired DHCP NM config to target (autoconnect, method=auto, no interface pin, 0700/0600/0644)" \
            || bad "disk installer does not write the wired DHCP NM config to the target (installed wired link would stay DOWN/unmanaged)"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
text = "\n".join(lines)
for needle in ("id=tiny-wired-dhcp",
               "uuid=303feb9d-ed30-4c8a-beda-ccd7ddc09738",
               "type=ethernet", "autoconnect=true",
               "except:type:ethernet",
               'chmod 0700 "$target/etc/NetworkManager/system-connections"',
               'chmod 0600 "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection"',
               'chmod 0644 "$target/etc/NetworkManager/conf.d/10-globally-managed-devices.conf"'):
    if needle not in text:
        sys.exit(1)
if text.count("method=auto") < 2:
    sys.exit(1)
if re.search(r"^\s*interface-name=", text, re.M):
    sys.exit(1)
w = text.find("tiny-wired-dhcp.nmconnection")
call = text.find('unmount_target_tree "$target"')
if w < 0 or call < 0 or w > call:
    sys.exit(1)
sys.exit(0)
PYEOF
        # Installed-side diagnostics + PATH: the target apt line
        # must carry the same diagnostic package set as the live
        # image (ping & friends), and the installer must write
        # the PATH entry points (profile.d snippet, bash.bashrc
        # marker, /etc/environment) into the target, all before
        # the final unmount.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer installs network diagnostics on target and writes PATH entry points there" \
            || bad "disk installer lacks target network diagnostics (iputils-ping etc.) or target PATH files"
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
kern = [l for l in joined if "apt-get install" in l and "linux-image-generic" in l]
diag = ["iputils-ping", "iputils-tracepath", "iproute2", "bind9-dnsutils",
        "traceroute", "tcpdump", "net-tools", "ethtool", "curl", "wget"]
if not kern or not any(all(re.search(rf"(^|\s){re.escape(p)}(\s|$)", l) for p in diag) for l in kern):
    sys.exit(1)
text = "\n".join(lines)
for needle in ("etc/profile.d/00-tiny-path.sh", "tiny-ubuntu-path",
               'PATH="/usr/local/sbin:/usr/local/bin:'):
    if needle not in text:
        sys.exit(1)
call = text.find('unmount_target_tree "$target"')
if call < 0 or text.find("00-tiny-path.sh") > call:
    sys.exit(1)
sys.exit(0)
PYEOF
        # Installed-side Tailscale: the installer must put the
        # tailscale package on the target through the same official
        # apt repository the live customize step uses (suite probe
        # at pkgs.tailscale.com with noble fallback, signed-by
        # keyring, sources.list.d entry), enable tailscaled and
        # verify its wants link, and delete any login state so no
        # credentials ship (login happens after the first boot and
        # then persists on the installed disk). Without this the
        # installed system has no tailscale command at all -- the
        # reported HDD-install gap -- even though the live image
        # carries it. The install must run after grub-install (a
        # fetch failure must not leave a disk with no bootloader)
        # and before the final unmount, DISTRO must be passed into
        # the chroot for the suite probe, and no non-echo line may
        # execute a login ("tailscale up" in the final guidance
        # echo is not an execution). Non-comment lines only, so a
        # comment describing the repository cannot fake a pass.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer installs Tailscale on target via official apt repo (same as live), enables and verifies tailscaled, ships no login state" \
            || bad "disk installer does not install/enable Tailscale on target (installed system would have no tailscale command)"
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
        # Execution proof for the chroot -c argument: the textual
        # checks above are quote-blind. One single-quote character
        # inside the single-quoted inner script (the tailscale
        # printf/find lines used them) ends the -c string early;
        # dash then concatenates the pieces and word-splits the
        # unquoted parts into extra chroot arguments, the inner
        # shell runs only the head segment yet exits 0, and the
        # install completes with Done guidance while the tailscale
        # block never ran in the target -- the reported failure,
        # with every textual check passing. Execute the exact
        # chroot command line from the shipped installer under
        # /bin/sh with a stub chroot that dumps argv, and assert
        # the -c script arrives as one argument containing the
        # tailscale install/enable/verify lines.
        python3 - "$inst" "$TMPD" <<'PYEOF' \
            && ok "disk installer chroot -c argument (as executed by /bin/sh) contains the full tailscale block; no single-quote truncation" \
            || bad "disk installer chroot -c argument is truncated by an inner single quote (tailscale block would never run on the target)"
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
        # Installed-side SSH: the installer must write the key-only
        # sshd policy to the target (same directives as the live
        # sshd-tiny.conf), keep openssh-server with ssh.socket
        # enabled (checked above) and the persistent host keys from
        # ssh-keygen -A, and refuse to finish if sshd or every host
        # key is missing on the target. Without the drop-in the
        # installed system would silently use stock sshd defaults
        # instead of the documented key-only policy. Non-comment
        # lines only (the heredoc directives are not comments), and
        # the config must be written before the final unmount.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer writes key-only sshd config to target and verifies sshd, persistent host keys and ssh.socket enable" \
            || bad "disk installer lacks target key-only sshd config, host-key/sshd presence check, or ssh.socket enable"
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
        # Boot correctness of the installed disk: the installer
        # must ensure an initramfs exists on the target and force
        # root=UUID=<target root> into the generated grub.cfg (a
        # rootless linux line panics with unknown-block(0,0)).
        if grep -v '^[[:space:]]*#' "$inst" | grep -q 'update-initramfs' \
            && grep -v '^[[:space:]]*#' "$inst" | grep -q '/boot/initrd.img-'; then
            ok "disk installer ensures a target initramfs (update-initramfs + presence check)"
        else
            bad "disk installer does not ensure a target initramfs"
        fi
        if grep -v '^[[:space:]]*#' "$inst" | grep -q 'root=UUID=' \
            && grep -v '^[[:space:]]*#' "$inst" | grep -q 'fix_grub_root'; then
            ok "disk installer forces root=UUID into target grub.cfg (fix_grub_root)"
        else
            bad "disk installer does not force root=UUID into target grub.cfg (unknown-block(0,0) panic)"
        fi
        # Regression guard for the reported VirtualBox abort
        # "/bin/sh: 62: update-initramfs: not found": the mere
        # presence of the fallback call (checked above) is not
        # enough, because the target had no update-initramfs at
        # all -- linux-image-<ver> only Recommends
        # linux-initramfs-tool (initramfs-tools) and the
        # installer's --no-install-recommends skips recommends.
        # Require initramfs-tools as a token of the apt-get
        # install logical line that installs the kernel, an
        # explicit PATH inside the chroot (update-initramfs
        # lives in /usr/sbin), and the command -v guard that
        # turns any residual absence into a named error.
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer installs initramfs-tools explicitly, sets chroot PATH, guards update-initramfs with command -v" \
            || bad "disk installer lacks explicit initramfs-tools (kernel only Recommends it; --no-install-recommends drops it -> update-initramfs not found)"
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
kern = [l for l in joined if "apt-get install" in l and "linux-image-generic" in l]
if not kern:
    sys.exit(1)
if not any(re.search(r"(^|\s)initramfs-tools(\s|$)", l) for l in kern):
    sys.exit(1)
text = "\n".join(lines)
if not re.search(r"export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", text):
    sys.exit(1)
if "command -v update-initramfs" not in text:
    sys.exit(1)
sys.exit(0)
PYEOF
        # Installed-side round-trip entries: the installer must
        # write live USB (TINYUBUNTU chainload) and live CD
        # (TINYUBUNTUISO) menu entries plus a firmware-setup
        # entry into the target menu, keep them regenerable
        # via a grub.d script, and must not touch the firmware
        # boot order (no non-comment NVRAM-order helper: ISO and
        # USB fallback selection must survive the install).
        python3 - "$inst" <<'PYEOF' \
            && ok "disk installer adds live USB/CD + UEFI entries to target menu (grub.d), without NVRAM boot-order changes" \
            || bad "disk installer lacks live-media menu entries / grub.d regeneration, or changes firmware boot order"
import re, sys
try:
    raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
except OSError:
    sys.exit(1)
lines = [l for l in raw.splitlines() if not l.strip().startswith("#")]
text = "\n".join(lines)
for needle in ("40_tiny-live-menu", "live USB, UEFI fallback",
               "live CD", "TINYUBUNTUISO", "UEFI firmware settings"):
    if needle not in text:
        sys.exit(1)
if not re.search(r"^\s*fwsetup\s*$", text, re.M):
    sys.exit(1)
if "etc/grub.d/40_tiny-live-menu" not in text:
    sys.exit(1)
# Label searches must use --label (signed GRUB has no
# --fs-label option; probes with it silently never match).
if "--fs-label" in text:
    sys.exit(1)
if "--label TINYUBUNTU " not in text and "--label TINYUBUNTU\n" not in text \
        and "--label TINYUBUNTU --" not in text:
    sys.exit(1)
if "--label TINYUBUNTUISO" not in text:
    sys.exit(1)
# Boot-order guard on non-comment lines only (installer
# comments legitimately mention the tool name).
if re.search(r"(^|\s)efibootmgr(\s|$)", text):
    sys.exit(1)
if "--bootorder" in text or "BootOrder" in text:
    sys.exit(1)
sys.exit(0)
PYEOF
    else
        bad "tiny-install-to-disk could not be extracted"
    fi
    # PACKAGES.txt must equal the in-image dpkg status (name+version).
    if [ -f "$TMPD/rootfs/var/lib/dpkg/status" ]; then
        python3 - "$TMPD/rootfs/var/lib/dpkg/status" > "$TMPD/expected-packages.txt" <<'PYEOF'
import sys
pkgs, cur = [], {}
def flush():
    # Same rule as build.sh's manifest generator: only installed
    # stanzas count (Status field checked, not just Package).
    if cur.get("Package") and cur.get("Status") == "install ok installed":
        pkgs.append(cur)
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    if line == "\n":
        flush()
        cur = {}
    elif ": " in line:
        k, v = line.split(": ", 1)
        cur[k] = v.strip()
flush()
for p in sorted(pkgs, key=lambda p: p["Package"]):
    print(f"{p['Package']} {p.get('Version', '?')}")
PYEOF
        if [ -f PACKAGES.txt ] && cmp -s "$TMPD/expected-packages.txt" <(grep -v '^#' PACKAGES.txt); then
            ok "PACKAGES.txt matches in-image dpkg status exactly"
        else
            bad "PACKAGES.txt does not match in-image dpkg status"
        fi
        grep -q "^linux-firmware " "$TMPD/expected-packages.txt" \
            && ok "linux-firmware present in image (kernel dependency, no firmware knob)" \
            || bad "linux-firmware missing from image package set"
    else
        bad "dpkg status could not be extracted from squashfs"
    fi
    # initrd modules vs kernel config: the bundled set must be
    # exactly the modules.dep dependency closure of the =m seeds
    # (live-image chain AND boot-media storage drivers: USB
    # storage/UAS, NVMe, MMC/SDHCI, AHCI), and init must insmod
    # every one of them with dependencies first. The init check
    # parses the actual for-loop module list from non-comment
    # lines only -- a full-text find() let the comment "xz_dec.ko
    # comes before squashfs.ko" fake a passing load order even
    # with xz_dec removed from the insmod list.
    KCFG=$(ls "$TMPD"/rootfs/boot/config-* 2>/dev/null | head -n1)
    KVER=""
    [ -n "$KCFG" ] && KVER=$(basename "$KCFG" | sed 's/^config-//')
    # ESP kernel must be the very kernel the squashfs modules and
    # config belong to (hash identity, KVER from the config name).
    if [ -n "$KVER" ] && [ -s "$TMPD/x/ESP-vmlinuz" ] \
            && [ -s "$TMPD/rootfs/boot/vmlinuz-$KVER" ]; then
        esp_kern_sha=$(sha256sum "$TMPD/x/ESP-vmlinuz" | awk '{print $1}')
        sq_kern_sha=$(sha256sum "$TMPD/rootfs/boot/vmlinuz-$KVER" | awk '{print $1}')
        [ "$esp_kern_sha" = "$sq_kern_sha" ] \
            && ok "ESP kernel is identical to squashfs kernel vmlinuz-$KVER ($esp_kern_sha)" \
            || bad "ESP kernel differs from squashfs kernel vmlinuz-$KVER (config/modules would not match the booted kernel)"
    else
        bad "kernel identity check could not run (ESP/squashfs kernel or KVER missing)"
    fi
    if [ -n "$KCFG" ] && [ -d "$TMPD/initrd/modules" ]; then
        # modules.dep lives at a KVER-dependent path the first
        # single-pass extraction cannot name (KVER comes from the
        # extracted config), so extract it now into its own tree
        # (a second extraction into the same destination fails;
        # a separate destination is fine).
        DEPPATH="$TMPD/rootfs/usr/lib/modules/$KVER/modules.dep"
        if [ ! -f "$DEPPATH" ] && [ -n "$KVER" ] && [ -s "${SQ:-}" ]; then
            unsquashfs -d "$TMPD/moddep" "$SQ" "usr/lib/modules/$KVER/modules.dep" \
                >/dev/null 2>&1 || true
            [ -f "$TMPD/moddep/usr/lib/modules/$KVER/modules.dep" ] \
                && DEPPATH="$TMPD/moddep/usr/lib/modules/$KVER/modules.dep"
        fi
        python3 - "$KCFG" "$DEPPATH" "$TMPD/initrd/init" "$TMPD/initrd/modules" <<'PYEOF' \
            && ok "initrd bundles the full =m dependency closure (incl. storage drivers) and init loads it in dependency order" \
            || bad "initrd module closure/load-order mismatch (details above)"
import os, re, sys
kconfig_path, dep_path, init_path, mod_dir = sys.argv[1:5]
# Keep in sync with the SEEDS in build.sh (same list, same crit flags).
SEEDS = [
    ("CONFIG_BLK_DEV_LOOP", "loop", True),
    ("CONFIG_SQUASHFS", "squashfs", True),
    ("CONFIG_SQUASHFS_XZ", "xz_dec", False),
    ("CONFIG_OVERLAY_FS", "overlay", True),
    ("CONFIG_NLS_CODEPAGE_437", "nls_cp437", False),
    ("CONFIG_NLS_UTF8", "nls_utf8", False),
    ("CONFIG_NLS_ISO8859_1", "nls_iso8859-1", False),
    ("CONFIG_FAT_FS", "fat", False),
    ("CONFIG_VFAT_FS", "vfat", False),
    ("CONFIG_USB_STORAGE", "usb-storage", True),
    ("CONFIG_USB_UAS", "uas", False),
    ("CONFIG_BLK_DEV_NVME", "nvme", True),
    ("CONFIG_NVME_CORE", "nvme-core", False),
    ("CONFIG_NVME_KEYRING", "nvme-keyring", False),
    ("CONFIG_NVME_AUTH", "nvme-auth", False),
    ("CONFIG_CRYPTO_HKDF", "hkdf", False),
    ("CONFIG_SATA_AHCI", "ahci", True),
    ("CONFIG_MMC_BLOCK", "mmc_block", True),
    ("CONFIG_MMC_SDHCI_PCI", "sdhci-pci", False),
    ("CONFIG_MMC_SDHCI_ACPI", "sdhci-acpi", False),
    ("CONFIG_MMC_SDHCI", "sdhci", False),
    ("CONFIG_MMC_SDHCI_UHS2", "sdhci-uhs2", False),
    ("CONFIG_MMC_CQHCI", "cqhci", False),
    ("CONFIG_RPMB", "rpmb-core", False),
]
errors = []
cfg = {}
for line in open(kconfig_path, encoding="utf-8", errors="replace"):
    m = re.match(r"^(CONFIG_[A-Z0-9_]+)=([ym])\s*$", line.strip())
    if m:
        cfg[m.group(1)] = m.group(2)
seeds = []
for sym, mod, crit in SEEDS:
    v = cfg.get(sym)
    if v == "m":
        seeds.append(mod)
    elif v is None and crit:
        errors.append(f"{mod}: {sym} neither =y nor =m (critical)")
def base(p):
    return re.sub(r"\.ko(\.(xz|zst))?$", "", p.rsplit("/", 1)[-1])
deps = {}
try:
    dep_lines = open(dep_path, encoding="utf-8", errors="replace").readlines()
except OSError:
    dep_lines = []
    errors.append(f"modules.dep could not be extracted ({dep_path})")
for line in dep_lines:
    line = line.strip()
    if not line or ":" not in line:
        continue
    head, rest = line.split(":", 1)
    deps[base(head.strip())] = [base(p) for p in rest.split()]
ordered, seen = [], set()
def visit(mod):
    if mod in seen or mod not in deps:
        return
    for d in deps[mod]:
        visit(d)
    seen.add(mod)
    ordered.append(mod)
for s in seeds:
    if s not in deps:
        errors.append(f"seed {s} absent from modules.dep")
    visit(s)
expected = set(ordered)
bundled = set()
try:
    for f in os.listdir(mod_dir):
        if f.endswith(".ko"):
            bundled.add(f[:-3])
except OSError:
    errors.append("initrd modules directory unreadable")
for m in sorted(expected - bundled):
    errors.append(f"initrd missing bundled module {m}.ko (needed by =m closure)")
for m in sorted(bundled - expected):
    errors.append(f"initrd bundles unexpected module {m}.ko (not in =m closure)")
try:
    init_text = open(init_path, encoding="utf-8", errors="replace").read()
except OSError:
    init_text = ""
    errors.append("initrd /init unreadable")
init_lines = [l for l in init_text.splitlines() if not l.strip().startswith("#")]
init_mods = []
in_for = False
for l in init_lines:
    if not in_for and re.search(r"\bfor\s+ko\s+in\b", l):
        in_for = True
    if in_for:
        init_mods += re.findall(r"/modules/([A-Za-z0-9_.-]+)\.ko\b", l)
        if re.search(r";\s*do\b", l) or l.rstrip().endswith(" do"):
            break
if not init_mods:
    errors.append("could not parse init insmod list")
pos = {m: i for i, m in enumerate(init_mods)}
for m in sorted(expected):
    if m not in pos:
        errors.append(f"init does not load bundled {m}.ko")
        continue
    for d in deps.get(m, []):
        if d in expected and pos.get(d, 1 << 30) > pos[m]:
            errors.append(f"init loads {m}.ko before dependency {d}.ko")
for e in errors:
    print(f"   module check: {e}")
sys.exit(1 if errors else 0)
PYEOF
    else
        bad "kernel config or initrd modules could not be extracted for module check"
    fi
else
    bad "squashfs content checks could not run (squashfs or unsquashfs missing)"
fi

echo "== package manifest"
if [ -f PACKAGES.txt ]; then
    for p in tailscale openssh-server lightdm openbox xterm snapd network-manager linux-image-generic linux-firmware iputils-ping iputils-tracepath iproute2 bind9-dnsutils traceroute tcpdump net-tools ethtool; do
        grep -q "^$p " PACKAGES.txt && ok "PACKAGES.txt lists $p" || bad "PACKAGES.txt missing $p"
    done
else
    bad "PACKAGES.txt not present"
fi

echo "== secret scan (deliverable text files)"
LEAK=0; SCANNED=0
for f in build.sh verify.sh README.md VERIFICATION.md PACKAGES.txt config/grub.cfg config/tiny-browser \
         config/tiny-install-browser config/tiny-firstboot.service \
         config/lightdm-tiny-autologin.conf config/openbox-autostart \
         config/openbox-menu.xml config/sshd-tiny.conf \
         config/ssh-hostkey-dropin.conf config/install-to-disk.sh config/tiny-path.sh \
         config/10-globally-managed-devices.conf config/tiny-wired-dhcp.nmconnection \
         config/initramfs-init config/hooks/customize-in-chroot.sh \
         config/audit-shim.c config/pe-verify.py; do
    if [ ! -f "$f" ]; then
        bad "secret-scan target missing: $f"; continue
    fi
    SCANNED=$((SCANNED+1))
    # ([A-Z ]* rather than .* so this pattern line cannot match itself)
    if grep -E "tskey-(auth|api)-[A-Za-z0-9]|BEGIN [A-Z ]*PRIVATE KEY|AKIA[0-9A-Z]{16}" "$f" >/dev/null; then
        bad "secret-looking string in $f"; LEAK=1
    fi
done
if [ "$SCANNED" -gt 0 ] && [ "$LEAK" = 0 ]; then
    ok "no credentials/private keys in shipped text files ($SCANNED files scanned)"
fi

echo "== secret scan (image trees: etc, home, root, Tailscale state)"
SCAN2="$TMPD/scan-rootfs"
mkdir -p "$SCAN2"
if [ -s "${SQ:-}" ]; then
    unsquashfs -d "$SCAN2" "$SQ" etc home root var/lib/tailscale \
        >/dev/null 2>&1 || true
fi
if [ -d "$SCAN2/etc" ]; then
    if grep -rE "tskey-(auth|api)-[A-Za-z0-9]|BEGIN [A-Z ]*PRIVATE KEY|AKIA[0-9A-Z]{16}" \
            "$SCAN2" >/dev/null 2>&1; then
        bad "secret-looking string inside image trees (etc/home/root/tailscale)"
    else
        ok "no credentials/private keys inside image trees (etc/home/root/tailscale)"
    fi
else
    bad "could not extract image trees for secret scan (verification incomplete)"
fi

echo "== ISO image (stale/manual ISO guard; build.sh generates no ISO)"
# build.sh no longer generates an ISO at all (the former
# PRODUCE_ISO=1 ISO could not boot: the initramfs init has no
# CD-ROM/ISO9660 media path), and PRODUCE_ISO=1 now fails the
# build immediately. This section is retained purely as a guard
# against a stale or manually built ISO being mistaken for a
# product of this builder: if an ISO is found it must carry a
# UEFI-platform El Torito boot image paired with /esp.img -- a
# BIOS-only El Torito ISO FAILs here (the old check only looked
# for the words "boot image" anywhere in the report, so a
# BIOS-boot ISO passed both ISO checks).
# Discovery: an explicit OUT_ISO (resolved against the caller's
# cwd first, then the script dir) MUST exist and be checked --
# silently skipping an explicitly requested ISO hid the old
# xorriso -e failure. Without OUT_ISO, a tiny-ubuntu.iso in the
# caller's cwd or script dir is checked if present; absence is
# the normal case (build.sh produces the raw image only) and is
# reported, not counted.
ISO_FOUND=""
ISO_REQUIRED=0
if [ -n "${OUT_ISO:-}" ]; then
    ISO_REQUIRED=1
    case "$OUT_ISO" in
        /*) ISO_CAND=$OUT_ISO ;;
        *)  if [ -f "$CALLER_PWD/$OUT_ISO" ]; then ISO_CAND="$CALLER_PWD/$OUT_ISO"
            else ISO_CAND="$(pwd)/$OUT_ISO"; fi ;;
    esac
    [ -f "$ISO_CAND" ] && ISO_FOUND=$ISO_CAND
else
    for cand in "$CALLER_PWD/tiny-ubuntu.iso" "tiny-ubuntu.iso"; do
        if [ -f "$cand" ]; then ISO_FOUND=$cand; break; fi
    done
fi
if [ -n "$ISO_FOUND" ]; then
    ISO_SHA=$(sha256sum "$ISO_FOUND" 2>/dev/null | awk '{print $1}')
    if [ -n "$ISO_SHA" ] && [ -f "$ISO_FOUND.sha256" ] \
            && grep -q "^$ISO_SHA" "$ISO_FOUND.sha256"; then
        ok "ISO sha256 sidecar matches ($ISO_FOUND)"
    else
        bad "ISO sha256 sidecar missing or mismatched ($ISO_FOUND)"
    fi
    if have xorriso; then
        ISO_LISTING=$(xorriso -indev "$ISO_FOUND" -find / -type f 2>/dev/null)
        if printf '%s\n' "$ISO_LISTING" | grep -Eq "^'?/esp\.img'?$"; then
            ok "ISO contains the esp.img payload at /esp.img"
        else
            bad "ISO does not contain esp.img payload at /esp.img (unexpected ISO layout)"
        fi
        ISO_ETORITO=$(xorriso -indev "$ISO_FOUND" -report_el_torito 2>/dev/null)
        # The platform column is load-bearing: xorriso reports
        # "El Torito boot img :   1  UEFI  y ..." for a UEFI El
        # Torito image and "...  BIOS  y ..." for a BIOS one. The
        # old grep for the words "boot image" passed both, so a
        # BIOS-only ISO (with esp.img present as a plain file)
        # passed every ISO check while being unbootable on UEFI.
        # Require a UEFI/EFI platform entry, then require that
        # same entry number's boot image path to be /esp.img.
        ISO_UEFI_N=$(printf '%s\n' "$ISO_ETORITO" \
            | awk '/El Torito boot img/ && ($7 == "UEFI" || $7 == "EFI") {print $6; exit}')
        if [ -n "$ISO_UEFI_N" ]; then
            ok "ISO carries a UEFI-platform El Torito boot image (entry $ISO_UEFI_N, not BIOS)"
        else
            bad "ISO has no UEFI-platform El Torito boot image (BIOS-only or no boot image; UEFI boot from ISO would not start)"
        fi
        if [ -n "$ISO_UEFI_N" ] && printf '%s\n' "$ISO_ETORITO" \
            | awk -v n="$ISO_UEFI_N" '/El Torito img path/ && $6 == n && $7 == "/esp.img" {found=1} END {exit !found}'; then
            ok "ISO UEFI El Torito entry $ISO_UEFI_N boots /esp.img"
        else
            bad "ISO UEFI El Torito boot image is not paired with /esp.img (entry ${ISO_UEFI_N:-none})"
        fi
    else
        bad "xorriso missing; ISO payload/boot-image checks could not run (verification incomplete)"
    fi
elif [ "$ISO_REQUIRED" = 1 ]; then
    bad "OUT_ISO is set ($OUT_ISO) but no ISO found at $ISO_CAND (build.sh generates no ISO; the path may be wrong)"
else
    echo "   (no ISO present; normal case -- build.sh produces the raw image only, check skipped)"
fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
rm -rf "$TMPD"
[ "$FAIL" = 0 ]
