#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tiny Ubuntu USB live-image builder.
#
# Builds a bootable USB raw image (tiny-ubuntu.img): GPT + FAT32 ESP
# holding the Secure-Boot-signed shim + GRUB EFI binaries, kernel, a
# custom busybox initramfs and the live squashfs (Ubuntu minimal +
# Tailscale + OpenSSH + Openbox desktop showing only Chromium and a
# console). The Chromium snap is fetched from the network on first
# boot; the image itself contains no credentials or host keys.
# linux-firmware always ships in the image: linux-image-generic
# depends on it, so it cannot be excluded by a build knob.
#
# Host requirements (see README.md for the full list):
#   sudo apt-get install debootstrap squashfs-tools gdisk dosfstools
#     mtools cpio xz-utils zstd python3 wget gnupg \
#     shim-signed grub-efi-amd64-signed
# (cc + fakechroot + fakeroot only for the unprivileged build
# path. No xorriso is needed: ISO generation was removed, see
# PRODUCE_ISO below.)
# Root is not required: without root/sudo the build falls back to
# fakechroot(1) for debootstrap and for the in-chroot customisation.
# With ordinary password-based sudo, build.sh runs "sudo -v" once
# at startup to cache credentials (about 15 minutes), so the later
# sudo calls run without re-prompting; run from a terminal, or run
# "sudo -v" yourself first in non-interactive shells.
#
# Environment knobs:
#   DISTRO=resolute ARCH=amd64 MIRROR=http://archive.ubuntu.com/ubuntu
#   PRODUCE_ISO=1            no longer supported (fails immediately):
#                            the former ISO output could not boot
#                            (the initramfs init had no CD-ROM /
#                            ISO9660 path to the live media), so the
#                            ISO generation path was removed instead
#                            of shipping a generated-but-unbootable
#                            ISO. The raw GPT image is the only
#                            output; write it to USB with dd.
#   WORK=.work               scratch directory (rootfs, ESP image)
#   OUT_IMG=tiny-ubuntu.img  output raw USB image path
#   SHIM_EFI=<path>          signed shimx64.efi (default: first found of
#                            /usr/lib/shim/shimx64.efi.signed[.latest],
#                            .../shimx64.efi.dualsigned)
#   GRUB_SIGNED_EFI=<path>   signed grubx64.efi (default:
#                            /usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed)
#   CACHE_DIR=<dir>          debootstrap package cache (pre-downloaded
#                            .debs; makes rebuilds/resumes fast, see README)
#   (signer anchors are pinned constants in config/pe-verify.py;
#   MS_UEFI_CA2011_SHA256 / CANONICAL_LEAF_SHA256 in the environment
#   are ignored with a warning -- a rotation edits the constants)
set -euo pipefail

# Relative path knobs (WORK, OUT_IMG, CACHE_DIR, SHIM_EFI,
# GRUB_SIGNED_EFI) are resolved against the caller's cwd, like
# verify.sh resolves its image argument; the cd below only locates
# config/ and the other deliverable files.
CALLER_PWD=$(pwd)
cd "$(dirname "$0")"
DISTRO=${DISTRO:-resolute}
ARCH=${ARCH:-amd64}
MIRROR=${MIRROR:-http://archive.ubuntu.com/ubuntu}
PRODUCE_ISO=${PRODUCE_ISO:-0}
WORK=${WORK:-.work}
OUT_IMG=${OUT_IMG:-tiny-ubuntu.img}
LABEL=TINYUBUNTU
ROOTFS="$WORK/rootfs"
ESP_TREE="$WORK/esp"
ESP_IMG="$WORK/esp.img"
# Secure Boot chain: firmware -> shim (BOOTX64.EFI) -> signed GRUB.
# Both binaries must carry a Microsoft-trusted Authenticode
# signature, which only the Ubuntu shim-signed /
# grub-efi-amd64-signed packages provide. There is deliberately no
# unsigned grub-mkimage fallback: an unsigned BOOTX64.EFI is
# rejected by firmware with Secure Boot enabled.
SHIM_EFI=${SHIM_EFI:-}
GRUB_SIGNED_EFI=${GRUB_SIGNED_EFI:-}
if [ -z "$SHIM_EFI" ]; then
    for _cand in /usr/lib/shim/shimx64.efi.signed \
                 /usr/lib/shim/shimx64.efi.signed.latest \
                 /usr/lib/shim/shimx64.efi.dualsigned; do
        [ -f "$_cand" ] && { SHIM_EFI=$_cand; break; }
    done
fi
if [ -z "$GRUB_SIGNED_EFI" ] && [ -f /usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed ]; then
    GRUB_SIGNED_EFI=/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed
fi
# Resolve relative path knobs against the caller's cwd (captured
# above, before cd), symmetric with verify.sh: invoking
# /path/to/build.sh from another directory with relative values
# puts outputs under that directory, not under the script's.
abs_from_caller() {
    case "$1" in
        /*|"") printf '%s' "$1" ;;
        *)
            # Normalise "."/".." segments (e.g. the documented
            # WORK=../workdata from this directory): the
            # symlink-repair step below matches in-rootfs symlink
            # targets against the $ROOTFS string, and a target
            # realpath()d through fakechroot is canonical, so a
            # ROOTFS still containing "usb/../" never matches and
            # build-host-prefixed links leak into the image.
            if command -v realpath >/dev/null 2>&1; then
                realpath -m "$CALLER_PWD/$1"
            else
                printf '%s/%s' "$CALLER_PWD" "$1"
            fi
            ;;
    esac
}
WORK=$(abs_from_caller "$WORK")
OUT_IMG=$(abs_from_caller "$OUT_IMG")
CACHE_DIR=$(abs_from_caller "${CACHE_DIR:-}")
[ -z "$SHIM_EFI" ] || SHIM_EFI=$(abs_from_caller "$SHIM_EFI")
[ -z "$GRUB_SIGNED_EFI" ] || GRUB_SIGNED_EFI=$(abs_from_caller "$GRUB_SIGNED_EFI")
ROOTFS="$WORK/rootfs"; ESP_TREE="$WORK/esp"; ESP_IMG="$WORK/esp.img"
DB_CACHE_OPT=""
if [ -n "$CACHE_DIR" ]; then
    [ -d "$CACHE_DIR" ] || { printf '[build] ERROR: CACHE_DIR not found: %s\n' "$CACHE_DIR" >&2; exit 1; }
    DB_CACHE_OPT="--cache-dir=$CACHE_DIR"
fi

log() { printf '[build] %s\n' "$*"; }
die() { printf '[build] ERROR: %s\n' "$*" >&2; exit 1; }

# Only amd64 (UEFI x86_64) is supported: the signed EFI binary
# search paths and the installer's --arch/--target are amd64-only.
# Fail here instead of deep inside debootstrap.
[ "$ARCH" = amd64 ] \
    || die "ARCH=$ARCH is not supported (only ARCH=amd64, UEFI x86_64, is handled by this builder)"

# ISO generation was removed (see the header): the former
# PRODUCE_ISO=1 output embedded esp.img as a UEFI El Torito image,
# but the initramfs init only scans GPT partition devices for a
# FAT filesystem containing /live/filesystem.squashfs -- it has no
# CD-ROM (/dev/sr*) or ISO9660 path, so the kernel booted from the
# ISO and then failed to find the live media. Rather than ship a
# generated-but-unbootable ISO, fail loudly here; the raw GPT
# image (the default) is the only output. PRODUCE_ISO=0 (or unset)
# remains the normal, accepted value.
if [ "$PRODUCE_ISO" != 0 ]; then
    die "PRODUCE_ISO=$PRODUCE_ISO is no longer supported: ISO generation was removed because that ISO could not boot (no ISO/CD-ROM media path in the initramfs init). Build the raw GPT image instead (default) and write it to USB with dd; see README.md"
fi

# Signer-anchor fingerprint overrides via the environment are no
# longer honored (config/pe-verify.py pins its anchors as source
# constants, so a stale CI variable cannot turn a forgery into a
# pass). Warn instead of silently ignoring a set variable.
for _anchor_var in MS_UEFI_CA2011_SHA256 CANONICAL_LEAF_SHA256; do
    if [ -n "${!_anchor_var:-}" ]; then
        log "WARNING: ${_anchor_var} is set in the environment but IGNORED: signer anchors are pinned constants in config/pe-verify.py (edit them there for a rotation)"
    fi
done
unset _anchor_var

# Sudo capable? Root, passwordless sudo (sudo -n), or interactive
# password sudo whose credentials were cached by ensure_sudo.
# Testing only "sudo -n true" misclassifies ordinary password-based
# sudo as "no sudo" and sends the documented standard build down
# the fakechroot path (which then dies asking for
# fakechroot/fakeroot that a sudo host does not need).
have_sudo() {
    [ "$(id -u)" = 0 ] && return 0
    command -v sudo >/dev/null 2>&1 || return 1
    sudo -n true 2>/dev/null
}
ensure_sudo() {
    [ "$(id -u)" = 0 ] && return 0
    have_sudo && return 0
    command -v sudo >/dev/null 2>&1 || return 0
    if [ -t 0 ]; then
        log "sudo: caching credentials once (sudo -v); you may be asked for your password"
        sudo -v || true
    fi
    have_sudo
}
ensure_sudo || true
if [ "$(id -u)" != 0 ] && command -v sudo >/dev/null 2>&1 && ! have_sudo; then
    log "WARNING: sudo is present but not usable without a password prompt (non-interactive session?); falling back to the unprivileged build path (run 'sudo -v' first, or from a terminal, to use sudo)"
fi

# --- host tool check ---------------------------------------------------
missing=""
for c in debootstrap mksquashfs sgdisk mkfs.vfat mformat mcopy \
         cpio python3 dpkg-deb xz zstd wget gpgv openssl; do
    command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
[ -z "$missing" ] || die "missing host tools:$missing
install with: sudo apt-get install debootstrap squashfs-tools gdisk dosfstools mtools cpio xz-utils zstd python3 wget gnupg shim-signed grub-efi-amd64-signed"
[ -n "$SHIM_EFI" ] && [ -f "$SHIM_EFI" ] || die "signed shim EFI binary not found (install shim-signed, or set SHIM_EFI=/path/to/shimx64.efi.signed.latest)"
[ -n "$GRUB_SIGNED_EFI" ] && [ -f "$GRUB_SIGNED_EFI" ] || die "signed GRUB EFI binary not found (install grub-efi-amd64-signed, or set GRUB_SIGNED_EFI=/path/to/grubx64.efi.signed)"

# Verify the EFI binaries' Authenticode signatures for real, via
# config/pe-verify.py: it recomputes the PE Authenticode digest
# and requires it to match the signed digest (a signature
# transplanted from another binary fails), verifies the signed
# attributes and messageDigest, and checks the signer chain
# against pinned anchors (Microsoft UEFI CA 2011 for shim,
# Canonical Secure Boot Signing leaf). A self-signed binary merely
# named like a Microsoft signer, an unsigned binary, or a
# transplanted signature all fail the build here instead of
# shipping an ESP that Secure Boot firmware would reject.
# Every WIN_CERTIFICATE entry is tried, so the dualsigned shim
# (Canonical entry first, Microsoft second) verifies correctly.
check_pe_signer() { # file microsoft|canonical label
    local _out _tmp
    [ -f config/pe-verify.py ] \
        || die "config/pe-verify.py missing (needed for Authenticode verification of $3)"
    _tmp=$(mktemp) || die "mktemp failed during signature check for $3"
    if ! python3 config/pe-verify.py "$2" "$1" > "$_tmp" 2>&1; then
        _out=$(cat "$_tmp"); rm -f "$_tmp"
        die "$3 ($1) failed Authenticode verification: $_out"
    fi
    _out=$(grep '^OK' "$_tmp" | head -n1); rm -f "$_tmp"
    log "signature OK: $3: $_out"
}
check_pe_signer "$SHIM_EFI" microsoft "shim"
check_pe_signer "$GRUB_SIGNED_EFI" canonical "signed GRUB"

# --- package list for the live rootfs ----------------------------------
PKGS="systemd-sysv udev dbus dbus-user-session sudo ca-certificates gnupg curl wget util-linux passwd"
PKGS="$PKGS openssh-server"
PKGS="$PKGS network-manager wpasupplicant wireless-regdb"
# Network diagnostics: a wired link that stays DOWN (or a DHCP
# lease that never arrives) must be diagnosable from the console
# of the tiny image itself. iputils-ping was missing entirely, so
# even "ping the gateway" was impossible; iproute2 (ip/ss) came
# only as a NetworkManager dependency. List the diagnostic set
# explicitly so it cannot silently drop out: ICMP (ping,
# tracepath), address/route/socket state (iproute2), DNS
# (bind9-dnsutils: dig/host/nslookup), path (traceroute), packet
# capture (tcpdump), link state (ethtool) and the classic
# ifconfig/netstat view (net-tools). curl/wget are already in
# PKGS above for HTTP checks. The disk installer installs the
# same set on the target (keep the two lists in sync; verify.sh
# checks both).
PKGS="$PKGS iputils-ping iputils-tracepath iproute2 bind9-dnsutils traceroute tcpdump net-tools ethtool"
PKGS="$PKGS linux-image-generic"
# linux-firmware is a hard dependency of linux-image-generic, so it
# always ships in the image (listed explicitly for clarity; there is
# no WITH_FIRMWARE knob anymore because it never actually excluded
# the firmware).
PKGS="$PKGS linux-firmware"
PKGS="$PKGS xserver-xorg-core xserver-xorg-video-all xserver-xorg-input-libinput x11-xserver-utils"
PKGS="$PKGS openbox lightdm lightdm-gtk-greeter xterm fonts-dejavu-core"
PKGS="$PKGS snapd busybox-static"
# shim-signed + grub-efi-amd64-signed ship in the live image so the
# disk installer host also carries the Secure Boot signed binaries
# (and grub-install there can use them). The installer itself runs
# grub-install inside the target chroot (see
# config/install-to-disk.sh), which is the authoritative path; the
# live copies are defence in depth and let verify.sh check them.
PKGS="$PKGS debootstrap grub-efi-amd64-bin shim-signed grub-efi-amd64-signed dosfstools e2fsprogs gdisk fdisk"
export DISTRO

# Unprivileged (fakechroot) builds: make libfakeroot fake every chown
# instead of trying the real syscall first. On filesystems where the
# real chown to a foreign uid fails with EINVAL (not EPERM), libfakeroot
# would otherwise propagate the error and tar/dpkg extraction aborts.
# --no-same-owner is belt-and-braces for tar extraction in debootstrap.
if [ "$(id -u)" != 0 ] && ! have_sudo; then
    export FAKEROOTDONTTRYCHOWN=1
    export TAR_OPTIONS="--no-same-owner${TAR_OPTIONS:+ $TAR_OPTIONS}"
fi

# Create the fakechroot ldconfig routing wrapper in the rootfs
# (idempotent): a hard copy of the real ldconfig plus a wrapper
# script that rewrites -r/--root arguments to the host rootfs path.
# Stage 1 creates it for the fakechroot second stage; run_in_rootfs
# recreates it when reusing a rootfs (the wrapper is removed after
# each customise run, so a reused rootfs has none and customise
# would otherwise fall back to plain "fakechroot chroot" without
# ldconfig routing -- the host /etc contamination / EROFS failure
# then returns as soon as customise installs anything new).
ensure_ldconfig_wrapper() {
    [ -f "$ROOTFS/usr/sbin/ldconfig" ] || return 0
    if [ -x "$ROOTFS/usr/sbin/ldconfig.fakewrap" ] && [ -f "$ROOTFS/usr/sbin/ldconfig.realbin" ]; then
        return 0
    fi
    cp "$ROOTFS/usr/sbin/ldconfig" "$ROOTFS/usr/sbin/ldconfig.realbin"
    cat > "$ROOTFS/usr/sbin/ldconfig.fakewrap" <<'EOS'
#!/bin/sh
# Rewrite any -r/--root argument (dpkg maintainer scripts call
# "ldconfig -r /") to the host rootfs path; add one if absent.
self=$0
rootdir=${self%/usr/sbin/ldconfig.fakewrap}
result=""
prev=""
foundroot=0
for a in "$@"; do
    orig=$a
    case "$prev" in
        -r|--root)
            foundroot=1
            case "$a" in
                /) a="$rootdir" ;;
                /*) a="$rootdir$a" ;;
            esac
            ;;
        *)
            case "$a" in
                -r/*) foundroot=1; a="-r$rootdir${a#-r}" ;;
                --root=/*) foundroot=1; a="--root=$rootdir${a#--root=}" ;;
            esac
            ;;
    esac
    esc=$(printf "%s" "$a" | sed "s/'/'\\\\''/g")
    result="$result '$esc'"
    prev="$orig"
done
if [ "$foundroot" = 0 ]; then
    result=" -r '$rootdir'$result"
fi
eval "exec \"\$rootdir/usr/sbin/ldconfig.realbin\"$result"
EOS
    chmod 755 "$ROOTFS/usr/sbin/ldconfig.fakewrap"
}

# --- run a shell script inside the rootfs chroot ------------------------
run_in_rootfs() {
    local script=$1
    cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf" 2>/dev/null || true
    log "customising rootfs in chroot (may take a few minutes)..."
    if [ "$(id -u)" = 0 ]; then
        mount --bind /proc "$ROOTFS/proc" 2>/dev/null || true
        mount --bind /sys "$ROOTFS/sys" 2>/dev/null || true
        mount --bind /dev "$ROOTFS/dev" 2>/dev/null || true
        # Capture the chroot exit code without set -e aborting before
        # the umounts below (a failed chroot must not leave bind
        # mounts behind on the build host).
        local rc=0
        DISTRO=$DISTRO chroot "$ROOTFS" /bin/sh < "$script" || rc=$?
        umount "$ROOTFS/dev" "$ROOTFS/sys" "$ROOTFS/proc" 2>/dev/null || true
        return $rc
    elif have_sudo; then
        # Mirror the root branch: bind-mount /proc, /sys, /dev so the
        # in-chroot apt/dpkg scripts see the same environment as in
        # the root and fakechroot builds, and always unmount again
        # (even when the chroot fails).
        sudo mount --bind /proc "$ROOTFS/proc" 2>/dev/null || true
        sudo mount --bind /sys "$ROOTFS/sys" 2>/dev/null || true
        sudo mount --bind /dev "$ROOTFS/dev" 2>/dev/null || true
        local rc=0
        sudo env DISTRO="$DISTRO" chroot "$ROOTFS" /bin/sh < "$script" || rc=$?
        sudo umount "$ROOTFS/dev" "$ROOTFS/sys" "$ROOTFS/proc" 2>/dev/null || true
        return $rc
    elif command -v fakechroot >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1; then
        # Audit shim preload (see stage 1): ensure it is set when the
        # rootfs is being reused and stage 1 did not run in this process.
        if [ -f "$WORK/audit-shim/fakeaudit-shim.so" ]; then
            case ":${LD_PRELOAD:-}:" in
                *":$WORK/audit-shim/fakeaudit-shim.so:"*) ;;
                *) export LD_PRELOAD="$WORK/audit-shim/fakeaudit-shim.so${LD_PRELOAD:+:$LD_PRELOAD}" ;;
            esac
        fi
        # FAKECHROOT_* exports set by the unprivileged stage-1 branch
        # (ldconfig routing) are inherited here when stage 1 ran in
        # this process; set them again if the wrapper is present but
        # the exports are not (reused rootfs). On a reused rootfs the
        # wrapper itself is absent (removed after the previous
        # customise run), so recreate it first: without it customise
        # falls back to plain fakechroot and any package install /
        # ldconfig inside customise hits the host /etc failure.
        ensure_ldconfig_wrapper
        if [ -x "$ROOTFS/usr/sbin/ldconfig.fakewrap" ] && [ -z "${FAKECHROOT_CMD_SUBST:-}" ]; then
            FAKECHROOT_EXCLUDE_PATH=/dev:/proc:/sys \
            FAKECHROOT_CMD_SUBST="/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap:/usr/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap" \
                DISTRO=$DISTRO fakeroot fakechroot chroot "$ROOTFS" /bin/sh < "$script"
        else
            DISTRO=$DISTRO fakeroot fakechroot chroot "$ROOTFS" /bin/sh < "$script"
        fi
    elif command -v fakechroot >/dev/null 2>&1; then
        ensure_ldconfig_wrapper
        if [ -x "$ROOTFS/usr/sbin/ldconfig.fakewrap" ] && [ -z "${FAKECHROOT_CMD_SUBST:-}" ]; then
            FAKECHROOT_EXCLUDE_PATH=/dev:/proc:/sys \
            FAKECHROOT_CMD_SUBST="/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap:/usr/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap" \
                DISTRO=$DISTRO fakechroot chroot "$ROOTFS" /bin/sh < "$script"
        else
            DISTRO=$DISTRO fakechroot chroot "$ROOTFS" /bin/sh < "$script"
        fi
    elif command -v proot >/dev/null 2>&1; then
        # Unprivileged fallback (e.g. WSL2 without newuidmap): proot
        # fakes the chroot and root id. File ownership made inside is
        # repaired for the squashfs by the pseudo-file step below.
        DISTRO=$DISTRO proot -R "$ROOTFS" -0 /bin/sh < "$script"
    else
        unshare --user --map-root-user --mount --pid --fork \
            /bin/sh -c 'mount -t proc proc "$1/proc" 2>/dev/null; \
                        mount --bind /sys "$1/sys" 2>/dev/null; \
                        mount --bind /dev "$1/dev" 2>/dev/null; \
                        exec chroot "$1" /bin/sh' _ "$ROOTFS" \
            < "$script"
    fi
}

# --- stage 1: base rootfs with debootstrap -------------------------------
mkdir -p "$WORK"
# Fingerprint of everything that determines the base package set.
# Reusing a rootfs built with different PKGS/DISTRO/ARCH/MIRROR (or
# with different staged Tailscale .debs in $WORK/tailscale-debs,
# which customise installs from) would silently bake a stale
# package set into the image, so a mismatch forces a fresh
# debootstrap instead of only logging "reusing".
ROOTFS_FP_FILE="$WORK/rootfs.fingerprint"
TS_FP="none"
if [ -d "$WORK/tailscale-debs" ] && ls "$WORK"/tailscale-debs/*.deb >/dev/null 2>&1; then
    # Hash by basename (name + content), not by absolute path, so
    # merely moving $WORK does not invalidate the fingerprint.
    TS_FP=$(cd "$WORK/tailscale-debs" && sha256sum -- *.deb | sha256sum | awk '{print $1}')
fi
# The audit shim is compiled from config/audit-shim.c and reused
# from $WORK/audit-shim on rootfs-reuse builds, so its content is
# part of what the fingerprint must cover (otherwise an audit-shim
# fix would silently not reach a reused-rootfs rebuild).
AUDIT_FP=$(sha256sum config/audit-shim.c | awk '{print $1}')
ROOTFS_FP=$(printf 'DISTRO=%s\nARCH=%s\nMIRROR=%s\nPKGS=%s\nTAILSCALE_DEBS=%s\nAUDIT_SHIM=%s\n' "$DISTRO" "$ARCH" "$MIRROR" "$PKGS" "$TS_FP" "$AUDIT_FP" | sha256sum | awk '{print $1}')
if [ -x "$ROOTFS/sbin/init" ] && [ ! -f "$ROOTFS_FP_FILE" ]; then
    # A pre-fingerprint rootfs cannot be trusted to match the
    # current package set (adopting it would silently skip PKGS
    # additions), so discard it and rebuild from the cache.
    log "existing rootfs has no fingerprint file (built before fingerprinting); discarding unverified rootfs"
    rm -rf "$ROOTFS"
elif [ -x "$ROOTFS/sbin/init" ] \
        && [ "$(cat "$ROOTFS_FP_FILE")" != "$ROOTFS_FP" ]; then
    log "rootfs fingerprint mismatch (PKGS/DISTRO/ARCH/MIRROR/audit-shim/Tailscale changed); discarding reused rootfs"
    rm -rf "$ROOTFS"
fi
if [ ! -x "$ROOTFS/sbin/init" ]; then
    log "debootstrap $DISTRO $ARCH (this downloads the base system)..."
    rm -rf "$ROOTFS"
    DB_INCLUDE=$(printf '%s' "$PKGS" | tr ' ' ',')
    if [ "$(id -u)" = 0 ]; then
        # shellcheck disable=SC2086 -- $DB_CACHE_OPT is empty or one --cache-dir=PATH word
        debootstrap $DB_CACHE_OPT --variant=minbase --arch="$ARCH" \
            --components=main,restricted,universe,multiverse \
            --include="$DB_INCLUDE" "$DISTRO" "$ROOTFS" "$MIRROR"
    elif have_sudo; then
        # shellcheck disable=SC2086
        sudo debootstrap $DB_CACHE_OPT --variant=minbase --arch="$ARCH" \
            --components=main,restricted,universe,multiverse \
            --include="$DB_INCLUDE" "$DISTRO" "$ROOTFS" "$MIRROR"
    else
        command -v fakechroot >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1 \
            || die "unprivileged build needs fakechroot + fakeroot (sudo apt-get install fakechroot fakeroot) or root/sudo (with password sudo, run from a terminal so credentials can be cached by 'sudo -v', or run 'sudo -v' first)"
        # shellcheck disable=SC2086
        fakeroot fakechroot debootstrap --foreign $DB_CACHE_OPT --variant=minbase --arch="$ARCH" \
            --components=main,restricted,universe,multiverse \
            --include="$DB_INCLUDE" "$DISTRO" "$ROOTFS" "$MIRROR"
        # ldconfig routing for the fakechroot second stage + customise:
        # real ldconfig uses glibc-internal opens that bypass
        # libfakechroot path translation, so unrouted it reads/writes
        # the HOST /etc (and fails). FAKECHROOT_CMD_SUBST routes every
        # ldconfig exec to a wrapper that runs a hard copy of the real
        # binary with -r <host rootfs path>. Substitution values must
        # be host paths. The wrapper files are removed after stage 2.
        # /etc is deliberately NOT excluded below, so in-chroot tools
        # (useradd, apt, ...) operate on the target /etc; /dev, /proc,
        # /sys stay host paths (working devices/fds inside the build).
        if [ -f "$ROOTFS/usr/sbin/ldconfig" ]; then
            ensure_ldconfig_wrapper
            export FAKECHROOT_EXCLUDE_PATH=/dev:/proc:/sys
            export FAKECHROOT_CMD_SUBST="/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap:/usr/sbin/ldconfig=$ROOTFS/usr/sbin/ldconfig.fakewrap"
        fi
        # Audit shim (config/audit-shim.c): shadow-utils tools abort
        # when AF_NETLINK/NETLINK_AUDIT socket creation is denied, as
        # in restricted sandboxes. The shim (host-side file, loaded
        # via LD_PRELOAD together with libfakeroot/libfakechroot —
        # never replace LD_PRELOAD inside the chroot, that would drop
        # fakechroot itself) returns a /dev/null fd for audit sockets.
        command -v cc >/dev/null 2>&1 \
            || die "unprivileged build needs cc for config/audit-shim.c (sudo apt-get install gcc) or root/sudo"
        mkdir -p "$WORK/audit-shim"
        cc -shared -fPIC -O2 -o "$WORK/audit-shim/fakeaudit-shim.so" config/audit-shim.c -ldl
        export LD_PRELOAD="$WORK/audit-shim/fakeaudit-shim.so${LD_PRELOAD:+:$LD_PRELOAD}"
        # DEBOOTSTRAP_DIR may point at a host-side extracted copy; inside
        # the chroot the in-target copy under /debootstrap must be used.
        fakeroot fakechroot chroot "$ROOTFS" /usr/bin/env -u DEBOOTSTRAP_DIR /debootstrap/debootstrap --second-stage
    fi
    printf '%s\n' "$ROOTFS_FP" > "$ROOTFS_FP_FILE"
else
    # Reaching this branch means sbin/init exists, which (after
    # the discard checks above) implies a matching fingerprint.
    log "reusing existing rootfs in $ROOTFS (fingerprint matches)"
fi

# --- stage 2: customise (Tailscale, user, desktop, services) ------------
mkdir -p "$ROOTFS/opt/tiny-config"
cp config/grub.cfg config/tiny-browser config/tiny-install-browser \
   config/tiny-firstboot.service config/lightdm-tiny-autologin.conf \
   config/openbox-autostart config/openbox-menu.xml config/sshd-tiny.conf \
   config/ssh-hostkey-dropin.conf config/install-to-disk.sh \
   config/tiny-path.sh \
   config/10-globally-managed-devices.conf config/tiny-wired-dhcp.nmconnection \
   "$ROOTFS/opt/tiny-config/"
# Optional: pre-downloaded Tailscale .debs in $WORK/tailscale-debs are
# staged for offline install inside the customise step (see README).
if [ -d "$WORK/tailscale-debs" ]; then
    mkdir -p "$ROOTFS/opt/tiny-config/tailscale-debs"
    cp "$WORK"/tailscale-debs/*.deb "$ROOTFS/opt/tiny-config/tailscale-debs/" 2>/dev/null || true
fi
run_in_rootfs config/hooks/customize-in-chroot.sh
rm -rf "$ROOTFS/opt/tiny-config"
# Remove unprivileged-build-only ldconfig routing helpers (see stage 1);
# the real /usr/sbin/ldconfig from the libc6 package remains untouched.
rm -f "$ROOTFS/usr/sbin/ldconfig.fakewrap" "$ROOTFS/usr/sbin/ldconfig.realbin"
rm -f "$ROOTFS/etc/resolv.conf"; touch "$ROOTFS/etc/resolv.conf"

# Repair symlinks that leak the build-host $ROOTFS prefix. Under
# fakechroot, systemctl/deb-systemd-helper resolve unit paths with
# realpath() through the fake root and create e.g.
# multi-user.target.wants/ssh.service ->
# /home/builder/.../.work/rootfs/usr/lib/systemd/system/ssh.service,
# which is dangling in the booted system. Rewrite any in-rootfs
# absolute symlink pointing under $ROOTFS to the in-root path.
# (No-op for privileged builds, where targets are already in-root.)
python3 - "$ROOTFS" <<'PYEOF'
import os, sys
root = sys.argv[1].rstrip("/")
fixed = 0
for dirpath, dirnames, filenames in os.walk(root):
    for name in dirnames + filenames:
        full = os.path.join(dirpath, name)
        if not os.path.islink(full):
            continue
        target = os.readlink(full)
        if target.startswith(root + "/"):
            os.unlink(full)
            os.symlink(target[len(root):], full)
            fixed += 1
print(f"[build] repaired {fixed} symlinks with build-host prefix")
PYEOF

# sanity: secrets must not ship
if ls "$ROOTFS"/etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    die "SSH host keys leaked into rootfs (customise step failed?)"
fi
[ -x "$ROOTFS/usr/sbin/tailscaled" ] || die "tailscaled missing in rootfs"

# --- package manifest -----------------------------------------------------
python3 - "$ROOTFS/var/lib/dpkg/status" PACKAGES.txt <<'PYEOF'
import sys
pkgs, cur = [], {}
def flush():
    # Only installed stanzas belong in the manifest: a removed /
    # config-files stanza carries Package+Version but must not be
    # listed as present in the image.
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
with open(sys.argv[2], "w") as f:
    f.write("# Tiny Ubuntu live rootfs packages (name version)\n")
    for p in sorted(pkgs, key=lambda p: p["Package"]):
        f.write(f"{p['Package']} {p.get('Version','?')}\n")
PYEOF
log "wrote PACKAGES.txt ($(grep -vc '^#' PACKAGES.txt) packages)"

# --- stage 3: kernel, custom initramfs, squashfs -------------------------
# Exactly one kernel config must be present; with several kernels in
# the rootfs the glob would expand to multiple lines and corrupt
# KVER, so fail loudly instead.
KCONFIG_LIST=$(printf '%s\n' "$ROOTFS"/boot/config-*)
[ "$(printf '%s\n' "$KCONFIG_LIST" | grep -c .)" = 1 ] \
    || die "expected exactly one $ROOTFS/boot/config-* file, found: $KCONFIG_LIST"
KVER=$(basename "$KCONFIG_LIST" | sed 's/^config-//')
[ -f "$ROOTFS/boot/vmlinuz-$KVER" ] || die "kernel image missing: $ROOTFS/boot/vmlinuz-$KVER"
log "kernel $KVER"
mkdir -p "$ESP_TREE/EFI/BOOT" "$ESP_TREE/boot" "$ESP_TREE/live"
cp "$ROOTFS/boot/vmlinuz-$KVER" "$ESP_TREE/boot/vmlinuz"
cp config/grub.cfg "$ESP_TREE/EFI/BOOT/grub.cfg"

log "building initramfs..."
INITRD_STAGE="$WORK/initrd"
rm -rf "$INITRD_STAGE"
mkdir -p "$INITRD_STAGE/bin" "$INITRD_STAGE/modules"
cp config/initramfs-init "$INITRD_STAGE/init"
chmod 755 "$INITRD_STAGE/init"
cp "$ROOTFS/bin/busybox" "$INITRD_STAGE/bin/busybox"
# Only link busybox applets that actually exist in this busybox
# build: a dangling symlink (e.g. blkid, which Ubuntu's busybox-static
# does not include) makes "command -v" succeed while execution fails
# with "applet not found". config/initramfs-init must not rely on
# blkid for this reason.
for app in sh mount umount insmod switch_root sleep ls cat mkdir; do
    if "$ROOTFS/bin/busybox" --list 2>/dev/null | grep -qx "$app"; then
        ln -sf busybox "$INITRD_STAGE/bin/$app"
    else
        die "busybox applet '$app' missing in $ROOTFS/bin/busybox (required by initramfs init)"
    fi
done
# Bundle exactly the initrd modules the kernel needs as =m, decided
# from the kernel config: =m means the file MUST be bundled together
# with its full modules.dep dependency closure (silent skipping
# here previously produced images that cannot mount the squashfs
# after a kernel update flipped a feature from =y to =m, and --
# for the storage drivers -- images whose initramfs cannot even
# see the boot media: USB storage, NVMe, eMMC/SDHCI and AHCI are
# all =m in the current kernel, so GRUB loads the kernel but the
# init finds no block device for the live ESP), =y means built-in
# (nothing to bundle), unset for a critical feature means the
# kernel cannot boot this image at all (die). The selection script
# also cross-checks config/initramfs-init's insmod list: every
# bundled module must appear there with all of its dependencies
# before it, otherwise the build dies here instead of shipping an
# initrd that loads modules in an order that cannot work.
MODBASE="$ROOTFS/lib/modules/$KVER"
KCONFIG="$ROOTFS/boot/config-$KVER"
INITRD_MODULE_LIST="$WORK/initrd-modules.txt"
python3 - "$KCONFIG" "$MODBASE/modules.dep" config/initramfs-init "$INITRD_MODULE_LIST" <<'PYEOF' \
    || die "initrd module selection failed (see above)"
import os, re, sys
kconfig_path, dep_path, init_path, out_path = sys.argv[1:5]
# (CONFIG symbol, module basename, critical?) -- storage seeds are
# the boot-media paths the init scans for (sd/nvme/mmcblk/hd).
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
def log(msg):
    print(f"[build] initrd module selection: {msg}")
cfg = {}
for line in open(kconfig_path, encoding="utf-8", errors="replace"):
    m = re.match(r"^(CONFIG_[A-Z0-9_]+)=([ym])\s*$", line.strip())
    if m:
        cfg[m.group(1)] = m.group(2)
seeds = []
for sym, mod, crit in SEEDS:
    v = cfg.get(sym)
    if v == "y":
        log(f"{mod}: {sym}=y (built-in, not bundled)")
    elif v == "m":
        log(f"{mod}: {sym}=m (bundling with dependency closure)")
        seeds.append(mod)
    elif crit:
        errors.append(f"{mod}: {sym} is neither =y nor =m (critical: kernel cannot boot the live image without it)")
    else:
        log(f"{mod}: {sym} not set (skipped, not critical)")
def base(p):
    b = p.rsplit("/", 1)[-1]
    return re.sub(r"\.ko(\.(xz|zst))?$", "", b)
deps = {}
try:
    dep_lines = open(dep_path, encoding="utf-8", errors="replace").readlines()
except OSError:
    dep_lines = []
    errors.append(f"modules.dep unreadable: {dep_path}")
for line in dep_lines:
    line = line.strip()
    if not line or ":" not in line:
        continue
    head, rest = line.split(":", 1)
    deps[base(head.strip())] = [base(p) for p in rest.split()]
ordered, seen = [], set()
def visit(mod, stack):
    if mod in seen:
        return
    if mod in stack:
        errors.append(f"dependency cycle involving {mod}")
        return
    if mod not in deps:
        # No modules.dep entry: built-in dependency (nothing to
        # bundle). A seed itself landing here is a hard error
        # (checked by the caller), a dependency is expected =y.
        return
    for d in deps[mod]:
        visit(d, stack + [mod])
    seen.add(mod)
    ordered.append(mod)
for s in seeds:
    if s not in deps:
        errors.append(f"seed module {s} has no modules.dep entry (file missing under lib/modules?)")
    visit(s, [])
# The init script must load every bundled module, dependencies
# first. Parse only non-comment lines and only the for-loop list,
# so comment text mentioning module names cannot fake the order.
init_lines = [l for l in open(init_path, encoding="utf-8", errors="replace")
              if not l.strip().startswith("#")]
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
    errors.append("could not parse the insmod module list from initramfs init")
pos = {m: i for i, m in enumerate(init_mods)}
for m in ordered:
    if m not in pos:
        errors.append(f"init does not load bundled module {m}.ko (add it to the init insmod list in dependency order)")
        continue
    for d in deps.get(m, []):
        if d in ordered and pos.get(d, 1 << 30) > pos[m]:
            errors.append(f"init loads {m}.ko before its dependency {d}.ko")
if errors:
    for e in errors:
        print(f"[build] ERROR: initrd module selection: {e}", file=sys.stderr)
    sys.exit(1)
with open(out_path, "w") as f:
    f.write("\n".join(ordered) + "\n")
log(f"bundling {len(ordered)} modules in dependency order: {' '.join(ordered)}")
PYEOF
while IFS= read -r m; do
    [ -n "$m" ] || continue
    ko=$(find "$MODBASE" \( -name "$m.ko" -o -name "$m.ko.xz" -o -name "$m.ko.zst" \) 2>/dev/null | head -n1)
    [ -n "$ko" ] || die "initrd module $m required but not found under $MODBASE"
    log "initrd module $m: bundling $ko"
    case "$ko" in
        *.xz)  xz -dc "$ko" > "$INITRD_STAGE/modules/$m.ko" ;;
        *.zst) zstd -dc "$ko" > "$INITRD_STAGE/modules/$m.ko" ;;
        *)     cp "$ko" "$INITRD_STAGE/modules/$m.ko" ;;
    esac
done < "$INITRD_MODULE_LIST"
case "$ESP_TREE" in
    /*) INITRD_OUT="$ESP_TREE/boot/initrd.img" ;;
    *)  INITRD_OUT="$(pwd)/$ESP_TREE/boot/initrd.img" ;;
esac
(cd "$INITRD_STAGE" && find . -print0 | cpio --null -o -H newc 2>/dev/null \
    | gzip -9 > "$INITRD_OUT")
log "initramfs: $(stat -c %s "$ESP_TREE/boot/initrd.img") bytes"

# Repair permission bits on the sensitive paths before the
# pseudo-file generator records modes from the real files.
# fakechroot virtual modes can diverge from real file modes (the
# sudoers.d/live mismatch was seen earlier; the journal dir
# setgid bit is another casualty), so set the stock modes here on
# the host side where chmod applies to the real files. The
# generator below also carries explicit mode overrides for these
# paths as a second line of defence.
chmod 0640 "$ROOTFS/etc/shadow" "$ROOTFS/etc/gshadow" \
    || die "failed to set rootfs /etc/shadow,/etc/gshadow mode 0640"
chmod 0710 "$ROOTFS/etc/ssl/private" \
    || die "failed to set rootfs /etc/ssl/private mode 0710"
chmod 0440 "$ROOTFS/etc/sudoers.d/live" \
    || die "failed to set rootfs /etc/sudoers.d/live mode 0440"
# Wired-DHCP defaults: the .nmconnection must be 0600 in a 0700
# directory or the NetworkManager keyfile plugin rejects it; the
# conf.d snippet that re-enables Ethernet management is 0644.
chmod 0700 "$ROOTFS/etc/NetworkManager/system-connections" \
    || die "failed to set rootfs NetworkManager system-connections mode 0700"
chmod 0600 "$ROOTFS/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection" \
    || die "failed to set rootfs tiny-wired-dhcp.nmconnection mode 0600"
chmod 0644 "$ROOTFS/etc/NetworkManager/conf.d/10-globally-managed-devices.conf" \
    || die "failed to set rootfs NM globally-managed-devices override mode 0644"
# PATH snippet for login shells (see customize-in-chroot.sh):
# 0644 like the other profile.d fragments.
chmod 0644 "$ROOTFS/etc/profile.d/00-tiny-path.sh" \
    || die "failed to set rootfs tiny PATH profile.d mode 0644"
# The diagnostic tools must really be in the rootfs (a PKGS entry
# that fails to resolve would already fail debootstrap, but a
# reused rootfs or a package split shipping ping elsewhere must
# not silently ship an image without them).
for _diag in usr/bin/ping usr/bin/dig usr/bin/tcpdump usr/bin/traceroute.db; do
    [ -e "$ROOTFS/$_diag" ] || die "network diagnostic tool missing in rootfs: /$_diag"
done
unset _diag
if [ -d "$ROOTFS/var/log/journal" ]; then
    chmod 2755 "$ROOTFS/var/log/journal" \
        || die "failed to set rootfs /var/log/journal mode 2755"
fi

log "generating squashfs pseudo-file (ownership fixups)..."
# When the rootfs was built unprivileged (fakechroot/proot), files on
# disk are owned by the builder. mksquashfs -all-root forces root:root
# everywhere and the pseudo-file (with -pseudo-override) restores the
# exceptions. The exception list is declared below and checked loudly:
# a required tree/single/statoverride entry whose user, group or path
# is missing now FAILS the build instead of being silently skipped.
# Entries come from three sources: declared service trees, declared
# single files (with mode overrides where fakechroot chmod is known
# to diverge, e.g. sudoers.d/live), and dpkg statoverride (the
# authoritative owner/group/mode record, e.g. the dbus launch helper).
# var/lib/sshd and var/lib/tailscale are deliberately absent: sshd
# uses RuntimeDirectory=sshd and tailscaled StateDirectory=tailscale,
# so both are created at boot and need no pseudo entry.
python3 - "$ROOTFS" "$WORK/pseudo.txt" <<'PYEOF'
import os, stat, sys
root, out = sys.argv[1], sys.argv[2]
errors = []
def parse_passwd():
    d = {}
    for line in open(os.path.join(root, "etc/passwd"), encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split(":")
        if len(f) >= 4 and f[0] and f[2].isdigit() and f[3].isdigit():
            d[f[0]] = (int(f[2]), int(f[3]))  # name -> (uid, primary gid)
    return d
def parse_groups():
    d = {}
    for line in open(os.path.join(root, "etc/group"), encoding="utf-8", errors="replace"):
        f = line.rstrip("\n").split(":")
        if len(f) >= 3 and f[0] and f[2].isdigit():
            d[f[0]] = int(f[2])
    return d
users = parse_passwd()
groups = parse_groups()
def resolve(uname, gname, what):
    """Return (uid, gid) or record an error and return None.
    uname None means uid 0; gname None means the user primary gid."""
    if uname is None:
        uid = 0
    elif uname in users:
        uid = users[uname][0]
    else:
        errors.append(f"{what}: user {uname!r} not in rootfs /etc/passwd")
        return None
    if gname is None:
        if uname is None:
            return (0, 0)
        return (uid, users[uname][1])
    if gname in groups:
        return (uid, groups[gname])
    errors.append(f"{what}: group {gname!r} not in rootfs /etc/group")
    return None
entries = {}  # path -> pseudo line
def add_entry(rel, ow, mode_override=None):
    base = os.path.join(root, rel)
    if not os.path.lexists(base):
        errors.append(f"{rel}: declared pseudo entry but path missing in rootfs")
        return
    st = os.lstat(base)
    mode = mode_override if mode_override is not None else f"{stat.S_IMODE(st.st_mode):04o}"
    line = f"{rel} m {mode} {ow[0]} {ow[1]}"
    if rel in entries and entries[rel] != line:
        errors.append(f"{rel}: conflicting pseudo entries {entries[rel]!r} vs {line!r}")
        return
    entries[rel] = line
def add_tree(rel, uname, gname, required=True, root_mode=None):
    what = f"tree {rel}"
    base = os.path.join(root, rel)
    if not required and not os.path.isdir(base) and uname not in users:
        # Optional tree whose owning package is not installed at all
        # (neither directory nor user): note it and move on. If the
        # directory exists without its user, that is an error below.
        print(f"pseudo-file: note: skipping optional {what}: no directory and no user {uname!r} in rootfs")
        return
    ow = resolve(uname, gname, what)
    if ow is None:
        return
    if not os.path.isdir(base):
        msg = f"{what}: directory missing in rootfs (user={uname} group={gname})"
        if required:
            errors.append(msg)
        else:
            print(f"pseudo-file: note: skipping optional {msg}")
        return
    add_entry(rel, ow, root_mode)
    for dirpath, dirnames, filenames in os.walk(base):
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            frel = os.path.relpath(full, root)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode)):
                continue
            add_entry(frel, ow)
# Service trees that must keep their stock owner in the squashfs.
add_tree("home/live", "live", "live")
add_tree("var/lib/lightdm", "lightdm", "lightdm")
add_tree("var/log/lightdm", "lightdm", "lightdm")
add_tree("var/cache/lightdm", "lightdm", "lightdm")
# Stock mode 2755 (setgid): recorded explicitly because the
# setgid bit is exactly what fakechroot mode divergence loses.
add_tree("var/log/journal", None, "systemd-journal", True, "2755")
add_tree("var/lib/apt/lists", "_apt", "nogroup")
add_tree("var/cache/apt/archives", "_apt", "nogroup")
add_tree("var/lib/dbus", "messagebus", "messagebus")
# Optional: polkit is not installed in this image (no polkitd user or
# directory); apply it if a future package set adds it.
add_tree("var/lib/polkit-1", "polkitd", "polkitd", required=False)
for rel in ("var/lib/sshd", "var/lib/tailscale"):
    if not os.path.isdir(os.path.join(root, rel)):
        print(f"pseudo-file: note: {rel} is created at runtime by systemd (RuntimeDirectory/StateDirectory), no pseudo entry needed")
# Single files/dirs: (path, user, group, mode override or None).
for rel, uname, gname, mover in [
        ("etc/shadow", None, "shadow", "0640"),
        ("etc/gshadow", None, "shadow", "0640"),
        ("etc/ssl/private", None, "ssl-cert", "0710"),
        ("etc/sudoers.d/live", None, None, "0440"),
        ("etc/NetworkManager/system-connections", None, None, "0700"),
        ("etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection", None, None, "0600"),
        ("etc/NetworkManager/conf.d/10-globally-managed-devices.conf", None, None, "0644")]:
    ow = resolve(uname, gname, f"single {rel}")
    if ow is not None:
        add_entry(rel, ow, mover)
# dpkg statoverride: authoritative owner/group/mode per path.
try:
    so_lines = open(os.path.join(root, "var/lib/dpkg/statoverride"), encoding="utf-8", errors="replace").readlines()
except OSError:
    so_lines = []
for line in so_lines:
    parts = line.split()
    if len(parts) != 4:
        continue
    suname, sgname, smode, spath = parts
    ow = resolve(suname, sgname, f"statoverride {spath}")
    if ow is not None:
        add_entry(spath.lstrip("/"), ow, smode)
if errors:
    for e in errors:
        print(f"pseudo-file: ERROR: {e}", file=sys.stderr)
    print(f"pseudo-file: {len(errors)} error(s); refusing to build an image with silently wrong ownership", file=sys.stderr)
    sys.exit(1)
with open(out, "w") as f:
    f.write("\n".join(entries.values()) + "\n")
print(f"pseudo-file: {len(entries)} exception entries")
PYEOF

log "squashing rootfs (this takes a few minutes)..."
mksquashfs "$ROOTFS" "$ESP_TREE/live/filesystem.squashfs" \
    -noappend -comp xz -b 1M -no-progress \
    -all-root -pseudo-override -pf "$WORK/pseudo.txt"

# --- stage 4: GRUB EFI binary + FAT ESP image -----------------------------
# Secure Boot chain (signed binaries only, see SHIM_EFI above):
#   firmware -> EFI/BOOT/BOOTX64.EFI (shim) -> EFI/BOOT/grubx64.efi
#   (signed GRUB, located by shim in its own directory) -> grub.cfg
# Ubuntu's signed GRUB has /EFI/ubuntu baked in as its prefix, so the
# same grub.cfg is placed at EFI/BOOT, EFI/ubuntu and boot/grub;
# whichever prefix the signed binary uses, it finds its config.
log "installing signed shim + GRUB EFI binaries..."
mkdir -p "$ESP_TREE/EFI/BOOT" "$ESP_TREE/EFI/ubuntu" "$ESP_TREE/boot/grub"
cp "$SHIM_EFI" "$ESP_TREE/EFI/BOOT/BOOTX64.EFI"
cp "$GRUB_SIGNED_EFI" "$ESP_TREE/EFI/BOOT/grubx64.efi"
# MOK manager / CSV helpers that belong next to shim. They are
# part of the Secure Boot chain (MOK enrollment, policy CSV), and
# Ubuntu shim-signed always ships them next to the signed shim,
# so a missing helper is a hard error instead of a silently
# incomplete ESP.
#
# fbx64.efi is deliberately NOT shipped next to the shim: when
# firmware loads the shim as BOOTX64.EFI, shim first tries the
# fallback loader fbx64.efi in the same directory. fbx is not a
# GRUB loader; it scans \EFI\<vendor>\BOOTX64.CSV for the
# CSV-named shimx64.efi (here \EFI\ubuntu\shimx64.efi, which this
# layout does not contain -- EFI/ubuntu holds only grub.cfg) and
# resets the system when it cannot find/boot it, looping
# firmware -> shim -> fbx -> reset before GRUB or the kernel ever
# run (observed in OVMF and VirtualBox, on both the ISO and this
# USB image booted as a hard disk). Without fbx64.efi shim loads
# grubx64.efi from its own directory directly, so the signed
# shim -> signed GRUB chain is preserved, just without the
# broken fallback hop.
SHIM_DIR=$(dirname "$SHIM_EFI")
# Resolve symlinks so a custom SHIM_EFI copy/symlink still finds
# its helpers next to the real shim; fall back to the stock
# /usr/lib/shim directory (which always ships them).
SHIM_REAL=$(readlink -f "$SHIM_EFI" 2>/dev/null || printf '%s' "$SHIM_EFI")
for aux in mmx64.efi BOOTX64.CSV; do
    found=""
    for d in "$(dirname "$SHIM_REAL")" "$SHIM_DIR" /usr/lib/shim; do
        [ -f "$d/$aux" ] && { found="$d/$aux"; break; }
    done
    [ -n "$found" ] \
        || die "shim helper $aux not found next to SHIM_EFI ($(dirname "$SHIM_REAL")/, $SHIM_DIR/) nor in /usr/lib/shim (install shim-signed; the helpers belong to the Secure Boot chain -- copy them next to your custom SHIM_EFI)"
    cp "$found" "$ESP_TREE/EFI/BOOT/$aux"
done
# A reused WORK/esp tree from a pre-fix build still holds the old
# fbx64.efi; remove it explicitly or mcopy -s below would ship it
# again even though the loop above no longer copies it.
rm -f "$ESP_TREE/EFI/BOOT/fbx64.efi"
cp config/grub.cfg "$ESP_TREE/EFI/BOOT/grub.cfg"
cp config/grub.cfg "$ESP_TREE/EFI/ubuntu/grub.cfg"
cp config/grub.cfg "$ESP_TREE/boot/grub/grub.cfg"

ESP_BYTES=$(du -sb "$ESP_TREE" | awk '{print $1}')
ESP_MB=$(( (ESP_BYTES / 1048576) + 256 ))
ESP_MB=$(( ((ESP_MB + 63) / 64) * 64 ))
log "ESP image: ${ESP_MB} MiB"
rm -f "$ESP_IMG"
mkfs.vfat -C -F 32 -n "$LABEL" -S 512 "$ESP_IMG" $((ESP_MB * 1024)) >/dev/null
mcopy -s -i "$ESP_IMG" "$ESP_TREE"/* ::/

# --- stage 5: raw GPT USB image -------------------------------------------
ESP_SECTORS=$((ESP_MB * 2048))
TOTAL_MB=$((ESP_MB + 2))
log "assembling $OUT_IMG (${TOTAL_MB} MiB)..."
rm -f "$OUT_IMG"
truncate -s "${TOTAL_MB}M" "$OUT_IMG"
sgdisk -o -n 1:2048:$((2048 + ESP_SECTORS - 1)) -t 1:EF00 -c 1:"$LABEL" "$OUT_IMG" >/dev/null
dd if="$ESP_IMG" of="$OUT_IMG" bs=1M seek=1 conv=notrunc status=none
# Sidecar records the bare filename (portable sha256sum -c), even
# though $OUT_IMG is absolute internally.
(cd "$(dirname "$OUT_IMG")" && sha256sum "$(basename "$OUT_IMG")") > "$OUT_IMG.sha256"
log "image: $OUT_IMG ($(stat -c %s "$OUT_IMG") bytes)"
log "sha256: $(cat "$OUT_IMG.sha256")"

# No ISO output: ISO generation was removed (see PRODUCE_ISO
# above). The raw GPT image assembled in stage 5 is the only
# deliverable; verify.sh still rejects a stale BIOS-only ISO if
# one is found, so an old ISO cannot be mistaken for a bootable
# product of this builder.

log "done. Verify with ./verify.sh and write with: dd if=$OUT_IMG of=/dev/sdX bs=4M status=progress"
