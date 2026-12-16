#!/bin/sh
# Runs INSIDE the target rootfs (chroot, fed on stdin by build.sh).
# Config payloads are staged by build.sh under /opt/tiny-config/
# before this script runs. DISTRO is passed via the environment.
set -eu

export DEBIAN_FRONTEND=noninteractive
APT="apt-get -o APT::Sandbox::User=root -o Acquire::AllowInsecureRepositories=false"
DISTRO=${DISTRO:-resolute}
CFG=/opt/tiny-config

echo "==> tiny-customize: hostname, user, Tailscale, desktop, services"

echo tiny-ubuntu > /etc/hostname
printf '127.0.0.1 localhost\n127.0.1.1 tiny-ubuntu\n::1 localhost ip6-localhost\n' > /etc/hosts
printf '# Tiny Ubuntu live system: root filesystem is an overlay, no fstab entries.\n' > /etc/fstab

# --- Tailscale (official apt repository; login happens after boot) --
ts_suite=$DISTRO
if ! curl -fsSI --max-time 20 \
        "https://pkgs.tailscale.com/stable/ubuntu/dists/$ts_suite/Release" \
        >/dev/null 2>&1; then
    echo "tailscale suite $ts_suite not published, falling back to noble"
    ts_suite=noble
fi
curl -fsSL --max-time 30 \
    "https://pkgs.tailscale.com/stable/ubuntu/$ts_suite.noarmor.gpg" \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg
printf 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu %s main\n' \
    "$ts_suite" > /etc/apt/sources.list.d/tailscale.list
# If build.sh staged pre-downloaded .debs (offline/unreliable-network
# builds), install those local files; otherwise fetch from the repos.
if ls "$CFG"/tailscale-debs/*.deb >/dev/null 2>&1; then
    $APT update || true
    $APT install -y --no-install-recommends "$CFG"/tailscale-debs/*.deb
else
    $APT update
    $APT install -y --no-install-recommends tailscale
fi

# --- live user: autologin account, locked password, passwordless sudo
# No password or key material is shipped. The password field is locked
# ("!"), so neither console nor SSH password login is possible; the
# graphical session is entered via LightDM autologin and privilege
# escalation is via sudo (see README for the trade-off).
id live >/dev/null 2>&1 || useradd -m -s /bin/bash -c "Tiny Ubuntu live user" live
usermod -L live
usermod -aG sudo,netdev live 2>/dev/null || usermod -aG sudo live
# rm first: on a reused rootfs this file already exists with the
# stock 0440 mode (build.sh chmods it host-side after customise),
# and a truncating redirect then fails with Permission denied
# under fakechroot even though the directory is writable.
rm -f /etc/sudoers.d/live
printf 'live ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/live
chmod 0440 /etc/sudoers.d/live

# --- ssl-cert group for /etc/ssl/private ------------------------------
# The ssl-cert package is not installed, so the group that owns
# /etc/ssl/private on a stock Ubuntu system does not exist yet.
# Create it (system group) so build.sh's squashfs pseudo-file can
# restore the stock root:ssl-cert 0710 ownership instead of silently
# leaving the directory root:root.
getent group ssl-cert >/dev/null 2>&1 || groupadd --system ssl-cert
mkdir -p /etc/ssl/private
chmod 0710 /etc/ssl/private 2>/dev/null || true
chgrp ssl-cert /etc/ssl/private 2>/dev/null || true

# Permission bits must match stock even under fakechroot, whose
# virtual modes can diverge from the real file modes (build.sh
# records pseudo-file modes from the real files and re-checks
# these paths on the host side; these chmods keep the two in
# agreement for the sensitive single files and the journal dir).
chmod 0640 /etc/shadow /etc/gshadow 2>/dev/null || true
mkdir -p /var/log/journal
chmod 2755 /var/log/journal 2>/dev/null || true

# --- SSH: key-only, host keys generated per boot (none shipped) -----
install -m644 "$CFG/sshd-tiny.conf" /etc/ssh/sshd_config.d/10-tiny.conf
mkdir -p /etc/systemd/system/ssh.service.d
install -m644 "$CFG/ssh-hostkey-dropin.conf" \
    /etc/systemd/system/ssh.service.d/10-tiny-hostkey.conf
rm -f /etc/ssh/ssh_host_*

# --- Minimal desktop: LightDM autologin -> Openbox, Chromium+console
mkdir -p /etc/lightdm/lightdm.conf.d /etc/xdg/openbox
install -m644 "$CFG/lightdm-tiny-autologin.conf" \
    /etc/lightdm/lightdm.conf.d/60-tiny-autologin.conf
install -m755 "$CFG/openbox-autostart" /etc/xdg/openbox/autostart
install -m644 "$CFG/openbox-menu.xml" /etc/xdg/openbox/menu.xml

# --- Wired Ethernet: managed + DHCP on any interface name -------------
# Ubuntu's network-manager package ships a conf.d snippet that
# leaves Ethernet strictly unmanaged (unmanaged-devices=*,except
# wifi/gsm/cdma only); without a netplan file or an NM connection
# the wired link then stays DOWN forever and no DHCP/DNS ever
# happens. Shadow that snippet in /etc with except:type:ethernet
# added, and ship a default ethernet connection (DHCPv4/v6,
# autoconnect, no interface-name/mac pinning) so any wired NIC
# name works on any terminal. Modes are re-asserted host-side in
# build.sh (--pseudo-file entries), because fakechroot modes can
# diverge from the real files recorded into the squashfs.
mkdir -p /etc/NetworkManager/conf.d /etc/NetworkManager/system-connections
install -m0644 "$CFG/10-globally-managed-devices.conf" \
    /etc/NetworkManager/conf.d/10-globally-managed-devices.conf
install -m0600 "$CFG/tiny-wired-dhcp.nmconnection" \
    /etc/NetworkManager/system-connections/tiny-wired-dhcp.nmconnection
chmod 0700 /etc/NetworkManager/system-connections

# --- PATH: tiny-* helpers in /usr/local/bin by bare name ----------
# /etc/environment and sudo's secure_path already list
# /usr/local/bin, but they only take effect on some session types
# (pam_env login sessions, sudo). A graphical Openbox console is
# a non-login interactive bash inheriting the display manager's
# environment, which need not contain /usr/local/bin at all --
# that is why "tiny-install-to-disk" reported as not found unless
# typed by full path. Cover every shell entry point with the
# same guarded snippet (add /usr/local/sbin:/usr/local/bin only
# when missing): profile.d for login shells, bash.bashrc for
# interactive non-login shells, an explicit /etc/environment,
# and the export at the top of the Openbox autostart (the file
# installed above from $CFG/openbox-autostart) for the desktop
# console. The disk installer writes the same files to the
# target; keep the snippet text in sync (verify.sh checks it).
install -m0644 "$CFG/tiny-path.sh" /etc/profile.d/00-tiny-path.sh
printf 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin"\n' \
    > /etc/environment
chmod 0644 /etc/environment
if ! grep -q 'tiny-ubuntu-path' /etc/bash.bashrc 2>/dev/null; then
    cat >> /etc/bash.bashrc <<'EOS'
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

# --- Tiny Ubuntu helper scripts and first-boot service --------------
install -m755 "$CFG/tiny-browser" /usr/local/bin/tiny-browser
install -m755 "$CFG/tiny-install-browser" /usr/local/bin/tiny-install-browser
install -m755 "$CFG/install-to-disk.sh" /usr/local/bin/tiny-install-to-disk
install -m644 "$CFG/tiny-firstboot.service" /etc/systemd/system/tiny-firstboot.service

# --- Enable services (offline symlink creation inside chroot) -------
systemctl enable ssh tailscaled NetworkManager lightdm tiny-firstboot \
    snapd.socket 2>/dev/null || true
# Do not let the || true above hide a failed enable: verify the
# wants links really exist and fail the build if they do not
# (a service silently not enabled would only show at boot).
for u in ssh tailscaled NetworkManager tiny-firstboot; do
    find /etc/systemd/system -name "$u.service" -path '*.wants/*' 2>/dev/null \
        | grep -q . \
        || { echo "ERROR: systemctl enable did not create a wants link for $u" >&2; exit 1; }
done
# lightdm is enabled via the display-manager alias, not a wants link.
[ -L /etc/systemd/system/display-manager.service ] \
    || { echo "ERROR: systemctl enable did not create display-manager.service (lightdm)" >&2; exit 1; }
find /etc/systemd/system -name 'snapd.socket' -path '*.wants/*' 2>/dev/null \
    | grep -q . \
    || { echo "ERROR: systemctl enable did not create a wants link for snapd.socket" >&2; exit 1; }

# --- Clean state: nothing machine- or account-specific ships --------
# find -delete covers dotfiles too without matching "." and ".."
# (the old /var/lib/tailscale/.* glob made GNU rm print a refusal
# message and exit 1, masked by || true).
find /var/lib/tailscale -mindepth 1 -delete 2>/dev/null || true
# /etc/machine-id is mode 0444; remove first (a truncating redirect
# fails for the unprivileged fake-root builder, and is fine as root).
rm -f /etc/machine-id
touch /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
# Drop the apt package-cache indexes (~100 MiB combined): apt
# regenerates them on first use in the live system, so shipping
# them is pure waste.
rm -f /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin
rm -rf "$CFG"
rm -f /etc/resolv.conf
touch /etc/resolv.conf

echo "==> tiny-customize: done"
