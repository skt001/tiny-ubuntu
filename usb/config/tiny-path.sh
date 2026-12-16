#!/bin/sh
# Tiny Ubuntu: keep /usr/local/sbin and /usr/local/bin on PATH.
# Installed as /etc/profile.d/00-tiny-path.sh (login shells) by
# customize-in-chroot.sh; the same guarded snippet is also added
# to /etc/bash.bashrc (interactive non-login shells, e.g. the
# Openbox console) and exported by the Openbox autostart, and the
# disk installer writes this same snippet into the installed
# system. Without it, a session whose PATH comes from the display
# manager / systemd user environment rather than pam_env and
# /etc/environment cannot find the tiny-* helpers in
# /usr/local/bin (tiny-install-to-disk, tiny-browser,
# tiny-install-browser) unless typed by full path.
case ":${PATH:-}:" in
    *:/usr/local/bin:*) ;;
    *) export PATH="/usr/local/bin${PATH:+:$PATH}" ;;
esac
case ":${PATH:-}:" in
    *:/usr/local/sbin:*) ;;
    *) export PATH="/usr/local/sbin${PATH:+:$PATH}" ;;
esac
