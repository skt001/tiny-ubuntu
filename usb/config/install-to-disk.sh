#!/bin/sh
# Tiny Ubuntu: opt-in network installation to an internal disk.
#
# Installed in the live system as /usr/local/bin/tiny-install-to-disk.
# This is NEVER run automatically: the live image boots without
# touching any disk. Run it from the console only when you really
# want to overwrite a disk with a network-installed Ubuntu:
#
#   sudo tiny-install-to-disk /dev/sda [user-name]
#
# The optional second argument names the unprivileged user created
# on the installed system (the TARGET_USER environment variable is
# honoured as a fallback). Without it the user is "live", exactly as
# before, so the documented one-argument call keeps working.
#
# DISTRO/MIRROR can be overridden with e.g.
#   sudo env DISTRO=resolute MIRROR=http://archive.ubuntu.com/ubuntu \
#       tiny-install-to-disk /dev/sda
# (plain `DISTRO=... sudo tiny-install-to-disk` loses them to
# sudo's env_reset). The install downloads the full package set
# from the network, linux-firmware included (~680 MiB), so allow
# for substantial download time on slow links.
#
# It partitions the given disk (GPT: 512 MiB ESP + ext4 root),
# debootstraps Ubuntu from the network, installs the kernel and
# the Secure Boot signed shim + GRUB-EFI, and creates the
# unprivileged target user (default "live") with passwordless sudo
# (same policy as the live image). ONLY the target user is created
# on the installed system: no extra "live" account is left behind
# when a different name is given, and autologin/sudo point at the
# target user alone. The installed system gets the same LightDM
# autologin -> Openbox desktop shell as the live image (a console
# window; Chromium and snapd are not installed on the target), so
# it is usable immediately after the first boot. The installed
# system also gets Tailscale (official apt repository, same method
# as the live image; installed but NOT logged in -- log in after
# the first boot, the resulting identity then persists) and
# key-only SSH with persistent host keys generated here. You are
# also prompted here for a password for the target user (recommended:
# console and SSH-keyboard login then work too; press Enter twice
# to keep the password locked and rely on autologin + sudo passwd).
# All data on the target disk is destroyed.
set -eu

DISTRO=${DISTRO:-resolute}
MIRROR=${MIRROR:-http://archive.ubuntu.com/ubuntu}

# --- helpers (kept self-contained so mechanical probes can extract
# and run them against scratch trees) ---
# Accept only login names useradd/adduser would accept for a normal
# user account, and refuse names a fresh debootstrap target already
# carries (system accounts) plus root: those would make useradd
# fail, or worse, silently grant sudo/autologin to a system account.
# This runs BEFORE any disk is touched, so a bad name stops the
# install while the target disk is still untouched. An in-target
# re-check before useradd (below) is the backstop.
validate_target_user() {
    case "$1" in
        ''|*[!a-z0-9_-]*)
            return 1 ;;
    esac
    case "$1" in
        [a-z_]*) ;;
        *) return 1 ;;
    esac
    [ "${#1}" -le 32 ] || return 1
    case "$1" in
        root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|\
        www-data|backup|list|irc|_apt|nobody|systemd-network|\
        systemd-resolve|systemd-timesync|systemd-journal|\
        systemd-coredump|systemd-oom|messagebus|sshd|_sshd|lightdm|\
        polkitd|rtkit|pulse|avahi|avahi-autoipd|usbmux|uuidd)
            return 1 ;;
    esac
    return 0
}

# Write the LightDM autologin drop-in for exactly this user. The
# live system's drop-in names the live user, so it must never be
# copied verbatim onto a target with a different user.
write_autologin_conf() {
    mkdir -p "$(dirname "$1")"
    printf '[Seat:*]\nautologin-user=%s\nautologin-session=openbox\nuser-session=openbox\nallow-guest=false\ngreeter-hide-users=true\n' \
        "$2" > "$1"
}

# Make every linux line of a generated grub.cfg boot the installed
# root filesystem: replace any root= token with the target root
# UUID, insert root=UUID=... after the kernel path when the token
# is absent (grub-mkconfig inside the installer chroot can emit a
# rootless line when its device probe loses the race with the bind
# mounts, which is exactly the unknown-block(0,0) panic), and add
# rootwait so a slow storage enumeration cannot outrun the initramfs.
fix_grub_root() {
    _cfg=$1
    _uuid=$2
    grep -Eq '^[[:space:]]*linux[[:space:]]' "$_cfg" || return 1
    sed -i -E "/^[[:space:]]*linux[[:space:]]/ s|root=[^[:space:]]*|root=UUID=$_uuid|g" "$_cfg"
    sed -i -E "/^[[:space:]]*linux[[:space:]]/{ /root=UUID=/! s|^([[:space:]]*linux[[:space:]]+[^[:space:]]+)|\\1 root=UUID=$_uuid|; }" "$_cfg"
    grep -q "root=UUID=$_uuid" "$_cfg" || return 1
    sed -i -E "/^[[:space:]]*linux[[:space:]]/{ /rootwait/! s|root=UUID=[^[:space:]]*|& rootwait|; }" "$_cfg"
    grep -Eq '^[[:space:]]*linux[[:space:]].*rootwait' "$_cfg"
}

# Unmount the installed tree at the end of a successful install.
# The tree carries bind/rbind submounts (/proc, /sys with efivars,
# /dev with devpts/shm, /run, plus the ESP at boot/efi), so a plain
# umount of any parent fails "target is busy" while a submount
# remains. umount -R "$1" removes the whole tree deepest-first in
# one operation. If that still reports busy (a lingering kernel
# reference right after the chroot exits, a process with a cwd in
# the tree, ...), retry once, then detach lazily -- but only
# after sync, and only as success when neither the target root
# itself nor the ESP remains mounted afterwards: by this point
# debootstrap, apt, GRUB and every config file are complete and
# synced, so a busy mountpoint must not retroactively fail an
# otherwise finished install ("ERROR: could not unmount" after
# GRUB was installed, on a disk that then boots fine). A leftover
# bind submount (proc/sys/dev/run) disappears on reboot; the
# caller prints "Done" and tells the operator to reboot. This
# helper therefore always returns success; it warns instead.
unmount_target_tree() {
    _mnt=$1
    sync
    if umount -R "$_mnt" 2>/dev/null; then
        sync
        return 0
    fi
    sleep 1
    umount -R "$_mnt" 2>/dev/null || true
    sync
    if ! mountpoint -q "$_mnt" 2>/dev/null \
        && ! mountpoint -q "$_mnt/boot/efi" 2>/dev/null; then
        echo "WARNING: recursive unmount of $_mnt reported busy, but neither $_mnt nor $_mnt/boot/efi remains mounted (at most bind submounts such as proc/sys/dev/run remain; they disappear on reboot). Installed files were already synced, so the install is treated as successful." >&2
        return 0
    fi
    sync
    umount -l -R "$_mnt" 2>/dev/null || umount -l "$_mnt" 2>/dev/null || true
    sync
    if ! mountpoint -q "$_mnt" 2>/dev/null \
        && ! mountpoint -q "$_mnt/boot/efi" 2>/dev/null; then
        echo "WARNING: could not cleanly unmount $_mnt (busy); detached lazily after sync. Reboot or power off before removing any disk." >&2
        return 0
    fi
    echo "WARNING: $_mnt is still mounted (busy) after a lazy detach attempt. Installed files were synced before this point, so the install itself completed; unmount it manually or reboot before removing the disk." >&2
    return 0
}

if [ "$(id -u)" != 0 ]; then
    echo "Run with sudo: sudo $0 <device> [user-name]" >&2
    exit 1
fi
dev=${1:?usage: tiny-install-to-disk <device> [user-name]  e.g. /dev/sda}
[ $# -le 2 ] || { echo "usage: $0 <device> [user-name]" >&2; exit 1; }
TARGET_USER=${2:-${TARGET_USER:-live}}
case "$TARGET_USER" in
    -*)
        echo "usage: $0 <device> [user-name]" >&2
        exit 1 ;;
esac
# Refuse unusable or already-existing-style names before prompting
# and long before the disk is rewritten.
if ! validate_target_user "$TARGET_USER"; then
    echo "Invalid target user name: $TARGET_USER" >&2
    echo "Use 1-32 chars: a lowercase letter or underscore, then" >&2
    echo "lowercase letters, digits, '-' or '_'. System account" >&2
    echo "names (root, nobody, systemd-*, ...) are not allowed." >&2
    exit 1
fi
[ -b "$dev" ] || { echo "Not a block device: $dev" >&2; exit 1; }

echo "WARNING: $dev will be completely erased and Ubuntu $DISTRO"
echo "installed from the network. This cannot be undone."
printf "Type the device path (%s) to continue: " "$dev"
read -r confirm
[ "$confirm" = "$dev" ] || { echo "Aborted."; exit 1; }

# Refuse to erase the disk this live system booted from (heuristic:
# the live squashfs/ESP label TINYUBUNTU is mounted from it).
if blkid -p -o value -s LABEL "${dev}"* 2>/dev/null | grep -qx TINYUBUNTU; then
    echo "$dev looks like the Tiny Ubuntu live USB. Refusing." >&2
    exit 1
fi

# Optional password for the target user. Read twice with echo off
# when a terminal is present; empty means "keep locked".
TARGET_PW=""
if [ -t 0 ]; then
    # Restore terminal echo even if reading is interrupted (Ctrl-C,
    # EOF, signal): with set -eu a failed read must not leave the
    # terminal with echo off. The EXIT trap covers normal and error
    # exits; the INT/TERM traps restore echo and exit 130/143.
    restore_echo() { stty echo 2>/dev/null || true; }
    trap restore_echo EXIT
    trap 'restore_echo; exit 130' INT
    trap 'restore_echo; exit 143' TERM
    printf "Password for user '%s' on the installed system (Enter to skip): " "$TARGET_USER"
    stty -echo
    read -r pw1 || pw1=""
    restore_echo
    printf "\nRepeat password (Enter to skip): "
    stty -echo
    read -r pw2 || pw2=""
    restore_echo
    trap - EXIT INT TERM
    echo
    if [ -n "$pw1" ] && [ "$pw1" = "$pw2" ]; then
        TARGET_PW=$pw1
    elif [ -n "$pw1" ]; then
        echo "Passwords do not match; keeping the '$TARGET_USER' password locked."
        echo "(Autologin still works; set it later with: sudo passwd $TARGET_USER)"
    else
        echo "No password set; '$TARGET_USER' stays locked (autologin + passwordless sudo still work)."
    fi
    unset pw1 pw2
fi
export TARGET_PW TARGET_USER

sgdisk --zap-all "$dev"
sgdisk -n 1:0:+512M -t 1:EF00 -c 1:"EFI System" \
       -n 2:0:0     -t 2:8300 -c 2:"Ubuntu root" "$dev"
# Ask the kernel to re-read the partition table. partprobe comes
# from parted, which is NOT installed in the live image, so calling
# it unconditionally only hid a "command not found" behind || true.
# Use partprobe only when present; otherwise fall back to partx
# (util-linux, shipped in the live image). If neither is available
# the sleep below is the reread grace period, and mkfs/mount will
# fail loudly under set -e if the partitions are not visible yet.
if command -v partprobe >/dev/null 2>&1; then
    partprobe "$dev" 2>/dev/null || true
elif command -v partx >/dev/null 2>&1; then
    partx -u "$dev" 2>/dev/null || true
fi
sleep 2

# Partition naming: nvme/mmcblk/loop/nbd use a "p" separator
# (nvme0n1p1, mmcblk0p1, loop0p1, nbd0p1); sd/vd/xvd/hd do not.
case "$dev" in
    *nvme*|*mmcblk*|*loop*|*nbd*) esp="${dev}p1"; root="${dev}p2" ;;
    *)                            esp="${dev}1";  root="${dev}2" ;;
esac

mkfs.vfat -F 32 -n EFI "$esp"
mkfs.ext4 -L ubuntu-root "$root"

target=/mnt/tiny-target
mkdir -p "$target"
# Best-effort cleanup on any early failure exit (debootstrap,
# chroot/apt or grub-install error under set -eu): unmount
# everything mounted below, deepest first, so no mounts are left
# behind for the operator to trip over. The success path below
# unmounts explicitly, checks each result, and clears this trap.
cleanup_mounts() {
    # -R: /dev and /sys were bind-mounted with --rbind, so they carry
    # submounts (devpts, shm, efivars, ...). A plain umount of the
    # parent then fails "target is busy" even though nothing is
    # using the target any more; -R removes submounts deepest-first.
    umount -R "$target" 2>/dev/null || true
}
trap cleanup_mounts EXIT
mount "$root" "$target"
mkdir -p "$target/boot/efi"
mount "$esp" "$target/boot/efi"

echo "Debootstrapping $DISTRO into $target (network)..."
# --components is required: debootstrap defaults to main only, and
# the target sources.list it writes inherits that. The desktop
# packages installed below (openbox, lightdm, xterm, the Xorg
# video/input drivers, ...) are in universe, so a main-only target
# cannot find them. Mirror build.sh's component set.
debootstrap --variant=minbase --arch=amd64 \
    --components=main,restricted,universe,multiverse \
    "$DISTRO" "$target" "$MIRROR"

mount --bind /proc "$target/proc"
# --rbind (not --bind) for /sys and /dev so submounts propagate
# into the chroot: efivars under /sys (needed by efibootmgr when
# grub-install creates the NVRAM boot entry) and devtmpfs parts.
mount --rbind /sys "$target/sys"
# efivars: the --rbind above only propagates efivars if the live
# host already has it mounted. Mount it explicitly in the target
# so grub-install's NVRAM entry creation does not depend on the
# live system's automount started it; best-effort (a non-EFI host
# simply has no efivars to mount).
mkdir -p "$target/sys/firmware/efi/efivars"
mount -t efivarfs efivarfs "$target/sys/firmware/efi/efivars" 2>/dev/null || true
mount --rbind /dev "$target/dev"
mount --bind /run "$target/run" 2>/dev/null || true
cp /etc/resolv.conf "$target/etc/resolv.conf"

# WARNING (learned the hard way): the in-chroot script below is a
# single-quoted -c argument, so it must not contain ANY single-quote
# character (not even in comments or printf formats). One stray
# quote ends the string early; dash then concatenates the pieces
# and word-splits the unquoted parts into extra chroot arguments,
# the inner shell runs only the head segment and exits 0, and
# everything after the quote silently never runs -- exactly how
# the Tailscale block (printf with a single-quoted format) was
# skipped while the install still printed Done. Use double quotes
# inside the string. verify.sh executes this command line with a
# stub chroot and asserts the tailscale lines reach the inner
# shell; keep that check passing when editing here.
DEV="$dev" DISTRO="$DISTRO" TARGET_USER="$TARGET_USER" TARGET_PW="$TARGET_PW" chroot "$target" /bin/sh -eu -c '
    # Explicit PATH inside the chroot: the reported failure
    # "/bin/sh: 62: update-initramfs: not found" came from this
    # inner script, and a PATH inherited from a minimal sudo
    # environment can lack /usr/sbin (where update-initramfs and
    # grub-install live). Never inherit it.
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    echo ubuntu-root > /etc/hostname
    apt-get update
    # initramfs-tools is listed EXPLICITLY: linux-image-<ver>
    # only Recommends linux-initramfs-tool (provided by
    # initramfs-tools) and does not Depend on it, so the
    # --no-install-recommends below otherwise skips it, the
    # kernel postinst generates no initrd at all, and the
    # update-initramfs fallback further down then dies with
    # "update-initramfs: not found" before grub-install ever
    # runs -- leaving a partitioned disk with no bootloader.
    # Network diagnostics (ping/ip/ss/dig/traceroute/tcpdump/
    # ethtool/ifconfig/curl/wget) are listed explicitly, as on
    # the live image: without iputils-ping a DOWN link or a
    # missing DHCP lease cannot even be probed from the console
    # of the installed system itself.
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        systemd-sysv udev dbus dbus-user-session sudo ca-certificates \
        linux-image-generic linux-firmware initramfs-tools \
        grub-efi-amd64-signed shim-signed openssh-server \
        network-manager wpasupplicant \
        iputils-ping iputils-tracepath iproute2 bind9-dnsutils \
        traceroute tcpdump net-tools ethtool curl wget \
        xserver-xorg-core xserver-xorg-video-all \
        xserver-xorg-input-libinput x11-xserver-utils \
        openbox lightdm lightdm-gtk-greeter xterm fonts-dejavu-core
    # Backstop for the pre-disk validation: if the debootstrapped
    # target already carries this name (a system account the
    # pre-check list did not know), refuse instead of adding sudo
    # and autologin to an account we did not create.
    if id "$TARGET_USER" >/dev/null 2>&1; then
        echo "ERROR: user $TARGET_USER already exists on the target" >&2
        exit 1
    fi
    useradd -m -s /bin/bash "$TARGET_USER"
    if [ -n "${TARGET_PW:-}" ]; then
        printf "%s:%s\n" "$TARGET_USER" "$TARGET_PW" | chpasswd
    else
        usermod -L "$TARGET_USER"
    fi
    usermod -aG sudo,netdev "$TARGET_USER" 2>/dev/null || usermod -aG sudo "$TARGET_USER"
    printf "%s ALL=(ALL) NOPASSWD: ALL\n" "$TARGET_USER" > "/etc/sudoers.d/$TARGET_USER"
    chmod 0440 "/etc/sudoers.d/$TARGET_USER"
    # Lock root: privilege escalation goes through the target user
    # + sudo only, so the installed system is not left with a
    # passwordless root console login from the debootstrap default.
    usermod -L root
    # Persistent install: SSH host keys are generated once by the
    # openssh-server package (and by ssh-keygen -A here if missing)
    # and kept, unlike the ephemeral live image.
    ssh-keygen -A
    mkdir -p /etc/lightdm/lightdm.conf.d /etc/xdg/openbox
    # Enable services against the target root itself (--root=/):
    # filesystem-only symlink creation, unaffected by whatever
    # systemd the live host runs (its /run is bind-mounted nearby
    # for apt). Unit names are exact and case-sensitive, and one
    # bad name aborts the whole enable batch before ANY symlink
    # is created -- the old "network-manager" (for
    # NetworkManager.service) did exactly that, the || true hid
    # it, and the ssh check below then stopped the install before
    # grub-install, leaving an unbootable disk.
    # SSH is enabled as ssh.socket (WantedBy=sockets.target,
    # RequiredBy=ssh.service): that is the Ubuntu model on a
    # fresh install. The openssh-server postinst enables
    # ssh.socket and enables ssh.service only for legacy
    # pre-socket installs, and its upgrade migration disables
    # ssh.service when the socket is enabled, so socket
    # activation (sshd started on first connection) is the
    # expected end state here.
    systemctl --root=/ enable ssh.socket NetworkManager lightdm \
        2>/dev/null || true
    # The kernel package postinst normally generates the initramfs,
    # but verify it here and generate it explicitly when missing:
    # a disk without a usable initrd cannot mount its root
    # filesystem at all. Fail loudly now rather than shipping it.
    # The explicit command -v check turns a missing
    # initramfs-tools (the reported "update-initramfs: not
    # found" abort, which skipped grub-install entirely) into
    # a clear error naming the missing package instead.
    if ! ls /boot/initrd.img-* >/dev/null 2>&1; then
        command -v update-initramfs >/dev/null 2>&1 \
            || { echo "ERROR: update-initramfs not found on the target (initramfs-tools missing); cannot generate an initrd" >&2; exit 1; }
        update-initramfs -c -k all
    fi
    for _initrd in /boot/initrd.img-*; do
        [ -s "$_initrd" ] || { echo "ERROR: initramfs $_initrd missing or empty" >&2; exit 1; }
    done
    # The bootloader is installed BEFORE the enable verification
    # below on purpose: a failed check must not again leave a
    # partitioned disk with no bootloader at all. The checks
    # still fail the install loudly when a link is missing.
    grub-mkconfig -o /boot/grub/grub.cfg
    # Secure Boot GRUB for the installed system, installed from
    # inside the chroot so the TARGET signed packages are used
    # (shim-signed / grub-efi-amd64-signed installed above), not
    # whatever binaries the live host happens to carry. Running
    # grub-install on the host without the signed packages there
    # silently produces an unsigned ESP that Secure Boot firmware
    # rejects; the live image therefore also ships those packages,
    # but this chroot path is the authoritative one.
    # Pass 1 (--removable) places the signed shim at the fallback
    # path EFI/BOOT/BOOTX64.EFI, which any UEFI firmware finds
    # without NVRAM help. It runs FIRST and is allowed to be the
    # only successful pass: this chroot runs under set -e, so if
    # the NVRAM pass ran first and failed (e.g. efivars not
    # mounted), the fallback would never be installed at all.
    grub-install --target=x86_64-efi --efi-directory=/boot/efi \
                 --boot-directory=/boot --bootloader-id=ubuntu \
                 --uefi-secure-boot --removable "$DEV"
    # Pass 2 creates the NVRAM boot entry (EFI/ubuntu/shimx64.efi).
    # Failure here (efivars unavailable in the chroot, firmware
    # refusing the entry, ...) is tolerated with a loud warning:
    # the removable fallback from pass 1 already boots.
    grub-install --target=x86_64-efi --efi-directory=/boot/efi \
                 --boot-directory=/boot --bootloader-id=ubuntu \
                 --uefi-secure-boot --recheck "$DEV" \
        || echo "WARNING: could not create the NVRAM boot entry (efivars unavailable?); the removable fallback at EFI/BOOT/BOOTX64.EFI was installed and will be found by UEFI firmware" >&2
    # --- Tailscale on the installed system: same official apt
    # repository as the live image customize step (see
    # usb/config/hooks/customize-in-chroot.sh): signed-by keyring,
    # suite probe with noble fallback, then install the package.
    # This runs AFTER grub-install on purpose (same ordering lesson
    # as the enable verification below): a failure fetching from
    # pkgs.tailscale.com must not leave a partitioned disk with no
    # bootloader at all. curl is available here because the main
    # apt install above includes it (the live image carries curl
    # in its debootstrap set for exactly this fetch). No login is
    # performed and no login state is shipped: any state files are
    # deleted below, so the operator logs in after the first boot
    # and that identity then persists in /var/lib/tailscale across
    # reboots -- the installed machine stays the same Tailscale
    # node, unlike the ephemeral live system.
    ts_suite=${DISTRO:-resolute}
    if ! curl -fsSI --max-time 20 \
            "https://pkgs.tailscale.com/stable/ubuntu/dists/$ts_suite/Release" \
            >/dev/null 2>&1; then
        echo "tailscale suite $ts_suite not published, falling back to noble"
        ts_suite=noble
    fi
    curl -fsSL --max-time 30 \
        "https://pkgs.tailscale.com/stable/ubuntu/$ts_suite.noarmor.gpg" \
        -o /usr/share/keyrings/tailscale-archive-keyring.gpg
    printf "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu %s main\n" \
        "$ts_suite" > /etc/apt/sources.list.d/tailscale.list
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tailscale
    command -v tailscale >/dev/null 2>&1 \
        || { echo "ERROR: tailscale command not found after installing the tailscale package" >&2; exit 1; }
    command -v tailscaled >/dev/null 2>&1 \
        || { echo "ERROR: tailscaled not found after installing the tailscale package" >&2; exit 1; }
    find /var/lib/tailscale -mindepth 1 -delete 2>/dev/null || true
    systemctl --root=/ enable tailscaled 2>/dev/null || true
    # Verify the enables now that the bootloader is in place. Do
    # not let the earlier || true hide a failed enable (same trap
    # as in the live image customize step): both the target user and root
    # are locked on the target, so the login paths depend on
    # these enables really being in effect. ssh is socket-enabled
    # (see above), so check the ssh.socket wants link, not a
    # ssh.service one.
    find /etc/systemd/system -name "ssh.socket" -path "*.wants/*" 2>/dev/null \
        | grep -q . \
        || { echo "ERROR: systemctl enable did not create a wants link for ssh.socket" >&2; exit 1; }
    find /etc/systemd/system -name "NetworkManager.service" -path "*.wants/*" 2>/dev/null \
        | grep -q . \
        || { echo "ERROR: systemctl enable did not create a wants link for NetworkManager" >&2; exit 1; }
    find /etc/systemd/system -name "tailscaled.service" -path "*.wants/*" 2>/dev/null \
        | grep -q . \
        || { echo "ERROR: systemctl enable did not create a wants link for tailscaled" >&2; exit 1; }
    # lightdm is enabled via the display-manager alias, not a wants link.
    [ -L /etc/systemd/system/display-manager.service ] \
        || { echo "ERROR: systemctl enable did not create display-manager.service (lightdm)" >&2; exit 1; }
    case "$(basename "$(readlink /etc/systemd/system/display-manager.service)")" in
        lightdm.service) ;;
        *) echo "ERROR: display-manager.service does not resolve to lightdm.service" >&2; exit 1 ;;
    esac
'
unset TARGET_PW

# /etc/fstab for the installed system (debootstrap writes none):
# root is found by GRUB's generated root= at boot, but the ESP
# must also be mountable at runtime (/boot/efi), otherwise later
# GRUB/shim updates cannot refresh the EFI binaries. Labels are
# the ones mkfs.vfat/mkfs.ext4 were given above (EFI, ubuntu-root).
printf 'LABEL=ubuntu-root / ext4 defaults 0 1\nLABEL=EFI /boot/efi vfat umask=0077 0 1\n' \
    > "$target/etc/fstab"
# The live host's resolv.conf was copied in for the installer's
# apt traffic; do not ship its (possibly stub/live-specific)
# content. NetworkManager regenerates it on first boot.
rm -f "$target/etc/resolv.conf"
touch "$target/etc/resolv.conf"

# --- SSH on the installed system: key-only, persistent host keys ---
# openssh-server and the ssh.socket enable (verified in the chroot
# above) plus the persistent host keys generated there
# (ssh-keygen -A) already make sshd start on the installed system;
# without a config drop-in it would fall back to the stock Ubuntu
# defaults. Ship the same key-only policy as the live image
# (usb/config/sshd-tiny.conf, written fresh here like the
# NetworkManager files below -- the live copy names the live
# account in its comment and must not be copied verbatim): even
# when a console password was set above, SSH accepts public keys
# only and never root. The operator adds a key on the console of
# the installed system after the first boot (autologin +
# passwordless sudo), e.g. ~/.ssh/authorized_keys mode 0600.
# Host keys stay persistent on the installed disk, so the SSH
# fingerprint is stable across reboots (unlike the live image,
# which regenerates them on every boot).
mkdir -p "$target/etc/ssh/sshd_config.d"
cat > "$target/etc/ssh/sshd_config.d/10-tiny.conf" <<'EOS'
# Tiny Ubuntu SSH hardening (/etc/ssh/sshd_config.d/10-tiny.conf).
# Key-only login, same policy as the live image
# (usb/config/sshd-tiny.conf) apart from this comment. Add your
# key with the console after the first boot:
#   mkdir -p ~/.ssh && chmod 700 ~/.ssh
#   nano ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
EOS
chmod 0644 "$target/etc/ssh/sshd_config.d/10-tiny.conf"
# Refuse to finish when sshd or its host keys did not land on the
# target: sshd -t fails with no host keys, so SSH would be dead
# no matter how the socket is enabled.
[ -x "$target/usr/sbin/sshd" ] \
    || { echo "ERROR: sshd not found on the target (openssh-server missing)" >&2; exit 1; }
_ssh_hostkey_found=0
for _k in "$target"/etc/ssh/ssh_host_*_key; do
    [ -s "$_k" ] && _ssh_hostkey_found=1
done
[ "$_ssh_hostkey_found" = 1 ] \
    || { echo "ERROR: no SSH host key was generated on the target (ssh-keygen -A)" >&2; exit 1; }
unset _k _ssh_hostkey_found

# --- Wired Ethernet on the installed system: same setting as live ---
# The live image shadows NetworkManager's stock
# 10-globally-managed-devices.conf (which leaves Ethernet strictly
# unmanaged: link DOWN, no DHCP, no address/route/DNS) and ships
# an autoconnect ethernet connection with DHCPv4/v6 and no
# interface-name pinning. The target must get exactly that too:
# copying only the live resolv.conf (cleared above) or enabling
# NetworkManager without these files reproduces the live trap on
# the installed disk -- the network-manager package's own snippet
# then leaves every wired NIC unmanaged forever. The
# nmconnection below is byte-identical to the live file
# (usb/config/tiny-wired-dhcp.nmconnection) and the conf.d
# effective line is identical to usb/config/10-globally-managed-
# devices.conf (its long explanatory comment is omitted here);
# modes are the
# keyfile-plugin requirements (0600 file in a 0700 directory,
# 0644 conf.d override). NetworkManager then activates the
# connection automatically on any Ethernet device and fills in
# address, route and DNS via DHCP (and regenerates resolv.conf).
mkdir -p "$target/etc/NetworkManager/conf.d" \
         "$target/etc/NetworkManager/system-connections"
cat > "$target/etc/NetworkManager/conf.d/10-globally-managed-devices.conf" <<'EOS'
[keyfile]
unmanaged-devices=*,except:type:ethernet,except:type:wifi,except:type:gsm,except:type:cdma
EOS
cat > "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection" <<'EOS'
# Tiny Ubuntu default wired connection: DHCPv4 + SLAAC/DHCPv6 on
# any Ethernet device. There is deliberately no connection.interface-name
# and no ethernet.mac-address below, so the profile matches whatever
# the terminal's wired NIC is called (predictable or legacy naming,
# VirtualBox or physical machine). NetworkManager activates
# it automatically (autoconnect) as soon as a matching device is
# managed; see /etc/NetworkManager/conf.d/10-globally-managed-devices.conf
# for the snippet override that makes Ethernet managed at all.
# This file must keep mode 0600 (NetworkManager keyfile plugin
# requirement for system connections).
[connection]
id=tiny-wired-dhcp
uuid=303feb9d-ed30-4c8a-beda-ccd7ddc09738
type=ethernet
autoconnect=true

[ethernet]

[ipv4]
method=auto

[ipv6]
method=auto
addr-gen-mode=default
EOS
chmod 0700 "$target/etc/NetworkManager/system-connections"
chmod 0600 "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection"
chmod 0644 "$target/etc/NetworkManager/conf.d/10-globally-managed-devices.conf"
grep -q '^autoconnect=true$' "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection" \
    && grep -q '^method=auto$' "$target/etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection" \
    || { echo "ERROR: target tiny-wired-dhcp.nmconnection was not written correctly" >&2; exit 1; }

# --- PATH on the installed system: /usr/local/bin by bare name ---
# Same files as the live image (see customize-in-chroot.sh):
# profile.d for login shells, a guarded bash.bashrc snippet for
# the interactive Openbox console, and an explicit
# /etc/environment for pam_env sessions. Without them a session
# that inherits the display manager's PATH (which need not
# contain /usr/local/bin) cannot find helpers there by bare name.
mkdir -p "$target/etc/profile.d"
cat > "$target/etc/profile.d/00-tiny-path.sh" <<'EOS'
#!/bin/sh
# Tiny Ubuntu: keep /usr/local/sbin and /usr/local/bin on PATH.
case ":${PATH:-}:" in
    *:/usr/local/bin:*) ;;
    *) export PATH="/usr/local/bin${PATH:+:$PATH}" ;;
esac
case ":${PATH:-}:" in
    *:/usr/local/sbin:*) ;;
    *) export PATH="/usr/local/sbin${PATH:+:$PATH}" ;;
esac
EOS
chmod 0644 "$target/etc/profile.d/00-tiny-path.sh"
printf 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin"\n' \
    > "$target/etc/environment"
chmod 0644 "$target/etc/environment"
if ! grep -q 'tiny-ubuntu-path' "$target/etc/bash.bashrc" 2>/dev/null; then
    cat >> "$target/etc/bash.bashrc" <<'EOS'
# tiny-ubuntu-path: keep /usr/local/bin (tiny-* helpers) on PATH
case ":${PATH:-}:" in
    *:/usr/local/bin:*) ;;
    *) export PATH="/usr/local/bin${PATH:+:$PATH}" ;;
esac
case ":${PATH:-}:" in
    *:/usr/local/sbin:*) ;;
    *) export PATH="/usr/local/sbin${PATH:+:$PATH}" ;;
esac
EOS
fi

# --- Boot-entry correctness for the installed disk (still mounted) ---
# grub-mkconfig ran inside the chroot, where its device probe sees
# the live host's bind-mounted /dev: on the reported VirtualBox run
# the generated grub.cfg evidently carried no usable root= for the
# target root filesystem, and the installed kernel panicked with
# "VFS: Unable to mount root fs on unknown-block(0,0)". Do not trust
# the probe: read the root UUID from the partition just created,
# force it into every linux line of the target grub.cfg, fail if
# that cannot be done, and make sure the ESP-side GRUB stubs (the
# files the signed shim's GRUB actually loads first, for both the
# NVRAM prefix /EFI/ubuntu and the removable fallback /EFI/BOOT)
# search for that same root filesystem before loading
# /boot/grub/grub.cfg from it. fstab above already names the root
# by label, so runtime mounts agree with the kernel command line.
root_uuid=$(blkid -p -s UUID -o value "$root" 2>/dev/null || true)
[ -n "$root_uuid" ] || { echo "ERROR: cannot read UUID of target root $root" >&2; exit 1; }
grub_cfg="$target/boot/grub/grub.cfg"
[ -f "$grub_cfg" ] || { echo "ERROR: target grub.cfg was not generated: $grub_cfg" >&2; exit 1; }
if ! fix_grub_root "$grub_cfg" "$root_uuid"; then
    echo "ERROR: could not set root=UUID=$root_uuid in $grub_cfg" >&2
    exit 1
fi
echo "Boot entry root: root=UUID=$root_uuid rootwait (in $grub_cfg)"
for stub in "$target/boot/efi/EFI/ubuntu/grub.cfg" "$target/boot/efi/EFI/BOOT/grub.cfg"; do
    mkdir -p "$(dirname "$stub")"
    if ! grep -q "$root_uuid" "$stub" 2>/dev/null; then
        { printf 'search --no-floppy --fs-uuid %s --set=root\n' "$root_uuid"
          printf '%s\n' 'set prefix=($root)/boot/grub' 'configfile $prefix/grub.cfg'
        } > "$stub"
    fi
done

# --- Live-media round-trip entries for the installed menu ---
# Boot media are a round trip: the live menu can chainload this
# installed disk (see usb/config/grub.cfg), so the installed
# menu must offer the way back to the live media -- a USB stick
# (ESP label TINYUBUNTU, chainload its shim fallback) and a CD
# (ISO9660 label TINYUBUNTUISO, load its kernel/initrd directly;
# the CD initramfs init scans devices itself, so no root= is
# passed there). These entries are appended AFTER fix_grub_root
# above on purpose: that rewrite forces root=UUID=<target> into
# every linux line of the generated config, which would corrupt
# the CD entry (whose init ignores the kernel command line).
# The same block is also installed as a grub.d script, so a
# later grub-mkconfig on the installed system (e.g. after a
# kernel update) regenerates these entries instead of dropping
# them with the generated file. Each media entry is offered
# only when GRUB finds its label at boot time (the if search
# probe); with the media absent the entry is not shown at all.
# The probes must use --label, not --fs-label: the signed GRUB
# core has no --fs-label option ("unspecified search type"),
# which silently hid every probed entry (QEMU-verified).
# No boot order is changed anywhere here: no NVRAM helper is
# invoked by this installer beyond grub-install's own entry
# creation above, the removable fallback pass still runs first,
# and firmware fallback (EFI/BOOT/BOOTX64.EFI on each medium)
# stays intact, so ISO/USB boot selection is never removed.
# A firmware-setup entry is included as well: the signed GRUB
# core ships the efifwsetup module builtin, so fwsetup needs
# no extra module file.
mkdir -p "$target/etc/grub.d"
cat > "$target/etc/grub.d/40_tiny-live-menu" <<'EOS'
#!/bin/sh
# Tiny Ubuntu: live-media entries for the installed system.
# Output only; grub-mkconfig embeds this text in grub.cfg.
cat <<'GRUBEOF'
### BEGIN Tiny Ubuntu live-media entries
tiny_live_saved_root=$root
if search --no-floppy --label TINYUBUNTU --set=tinyusb_root; then
menuentry "Tiny Ubuntu (live USB, UEFI fallback)" --class ubuntu {
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --label TINYUBUNTU --set=root
    chainloader /EFI/BOOT/BOOTX64.EFI
    boot
}
fi
if search --no-floppy --label TINYUBUNTUISO --set=tinycd_root; then
menuentry "Tiny Ubuntu (live CD)" --class ubuntu {
    insmod part_gpt
    insmod iso9660
    insmod linux
    search --no-floppy --label TINYUBUNTUISO --set=root
    linux /boot/vmlinuz ro quiet
    initrd /boot/initrd.img
}
fi
set root=$tiny_live_saved_root
menuentry "UEFI firmware settings" {
    insmod efifwsetup
    fwsetup
}
### END Tiny Ubuntu live-media entries
GRUBEOF
EOS
chmod 755 "$target/etc/grub.d/40_tiny-live-menu"
# Append the block to the just-generated config now (the file
# on the target ESP/root is still mounted). Running the
# grub.d script here keeps a single source for the block text.
sh "$target/etc/grub.d/40_tiny-live-menu" >> "$grub_cfg"

# Same autologin shell as the live image, so the first boot lands
# in Openbox as the TARGET user without needing a password first.
# The autologin config is generated for exactly that user: the
# live system's copy names the live user and is never copied
# verbatim, or a custom-named install would autologin (and fail
# to find) the wrong account. The openbox autostart and menu are
# likewise written fresh for the target (below), NOT copied from
# the live system: the live versions launch the live Chromium
# launcher and snap, neither of which is installed on the target,
# so copying them would leave dead references that error at every
# login. The installed desktop is console-only.
mkdir -p "$target/etc/lightdm/lightdm.conf.d" "$target/etc/xdg/openbox"
write_autologin_conf \
    "$target/etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf" \
    "$TARGET_USER"
# Console-only openbox autostart for the installed system (no
# browser launcher: snapd/Chromium are not installed there).
printf '%s\n' \
    '#!/bin/sh' \
    '# Tiny Ubuntu installed system: openbox autostart.' \
    '# Console only (Chromium/snapd are not installed on this system).' \
    'case ":${PATH:-}:" in' \
    '    *:/usr/local/bin:*) ;;' \
    '    *) export PATH="/usr/local/bin${PATH:+:$PATH}" ;;' \
    'esac' \
    'case ":${PATH:-}:" in' \
    '    *:/usr/local/sbin:*) ;;' \
    '    *) export PATH="/usr/local/sbin${PATH:+:$PATH}" ;;' \
    'esac' \
    'command -v xsetroot >/dev/null 2>&1 && xsetroot -solid "#20242a" 2>/dev/null' \
    'xterm -T Console -e /bin/bash >/dev/null 2>&1 &' \
    > "$target/etc/xdg/openbox/autostart"
chmod 755 "$target/etc/xdg/openbox/autostart"
# Console-only right-click menu for the installed system.
printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<openbox_menu xmlns="http://openbox.org/3.4/menu">' \
    '  <menu id="root-menu" label="Tiny Ubuntu">' \
    '    <item label="Console">' \
    '      <action name="Execute">' \
    '        <command>xterm -T Console -e /bin/bash</command>' \
    '      </action>' \
    '    </item>' \
    '    <separator />' \
    '    <item label="UEFI Firmware Settings">' \
    '      <action name="Execute">' \
    '        <command>sudo systemctl reboot --firmware-setup</command>' \
    '      </action>' \
    '    </item>' \
    '    <item label="Restart">' \
    '      <action name="Execute">' \
    '        <command>systemctl reboot</command>' \
    '      </action>' \
    '    </item>' \
    '    <item label="Power Off">' \
    '      <action name="Execute">' \
    '        <command>systemctl poweroff</command>' \
    '      </action>' \
    '    </item>' \
    '  </menu>' \
    '</openbox_menu>' \
    > "$target/etc/xdg/openbox/menu.xml"

# --- Tailscale on the target, verified from the host side ---
# The in-chroot block above is the primary install path, but
# re-verify its result here against the mounted target files
# before printing Done: if the chroot segment ever no-ops again
# (the reported case, where the final guidance claimed Tailscale
# was installed while the installed system had no tailscale
# command at all), fail loudly instead of lying. GRUB is already
# installed and every other target file above is already written,
# so the disk boots either way; only the false claim is refused.
[ -x "$target/usr/bin/tailscale" ] \
    || { echo "ERROR: tailscale command missing on the installed system ($target/usr/bin/tailscale)" >&2; exit 1; }
[ -x "$target/usr/sbin/tailscaled" ] \
    || { echo "ERROR: tailscaled missing on the installed system ($target/usr/sbin/tailscaled)" >&2; exit 1; }
find "$target/etc/systemd/system" -name 'tailscaled.service' -path '*.wants/*' 2>/dev/null \
    | grep -q . \
    || { echo "ERROR: tailscaled is not enabled on the installed system (no wants link)" >&2; exit 1; }

# Success path: unmount the whole target tree recursively in
# one operation (see unmount_target_tree above: it syncs first,
# retries, falls back to a lazy detach, verifies that neither
# the target root nor the ESP remains mounted, and warns
# instead of failing -- by now GRUB and every file are
# complete and synced, so a busy mountpoint alone must not
# turn a finished install into an error exit with no "Done").
# The EXIT trap above remains only as best-effort cleanup for
# the failure exits that happen before this point.
sync
unmount_target_tree "$target"
trap - EXIT
sync
echo "Done. Remove the USB stick and reboot."
echo "The installed system boots into the Openbox desktop autologged"
echo "in as user '$TARGET_USER' (passwordless sudo). If you skipped setting a"
echo "password above, set one with: sudo passwd $TARGET_USER"
echo "Tailscale is installed but not logged in: after the first boot run"
echo "'sudo tailscale up', open the URL shown, and log in there."
echo "SSH is key-only: put your public key in ~/.ssh/authorized_keys"
echo "(mode 0600) from the console, then 'ssh $TARGET_USER@<installed-host>'."
